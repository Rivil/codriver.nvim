-- Two Neovims, one tmux session — run under real Neovim by `mise run test-nvim`,
-- or alone:
--
--   nvim --clean --headless -l tests/nvim/tmux_multi_instance_check.lua
--
-- This process is Neovim A; B is a child Neovim it spawns and drives over RPC.
-- Both are configured with `tmux = { session = "shared" }`, both share the
-- sandbox's tmux server (B inherits TMUX_TMPDIR, and its own CLAUDE_CONFIG_DIR
-- keeps its lock directory apart), and Claude is a fake that never connects.
--
-- Ownership is keyed on each Neovim's owner tag, never the session or a window
-- name, so the two never mistake each other's window for their own: each keeps
-- exactly one, focusing or stopping touches only its own, and B's exit kills
-- only B's (c-3, c-12). Ownership keyed on the shared session would give one
-- window between them.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

harness.require_tmux()

local codriver = require("codriver")
local tmux = require("codriver.tmux")

local ROOT = harness.sandbox_root
local SESSION = "shared"
local PROJECT = ROOT .. "/multi-project"
vim.fn.mkdir(PROJECT, "p")
vim.fn.chdir(PROJECT)

-- ERROR notifies are recorded and asserted empty at the end, not echoed: under
-- vim.cmd an echoed error message is rethrown as a "Vim:" exception, which
-- would hide whether the command itself raised (see tmux_wiring_check.lua).
-- The tmux provider reports every failure at ERROR, so none may appear here.
local a_errors = {}
do
  local real_notify = vim.notify
  vim.notify = function(msg, level, opts)
    if level == vim.log.levels.ERROR then
      table.insert(a_errors, tostring(msg))
      return
    end
    return real_notify(msg, level, opts)
  end
end

local function sh_quote(word)
  return "'" .. word:gsub("'", "'\\''") .. "'"
end

---@param argv string[]
---@return string
local function tmux_out(argv)
  local res = harness.tmux(argv)
  harness.expect_eq(res.code, 0, "tmux " .. table.concat(argv, " ") .. ": " .. tostring(res.stderr))
  return vim.trim(res.stdout or "")
end

---Every live tagged window in SESSION, as `{ [token] = { @id, ... } }`.
---@return table<string, string[]>
local function tagged_in_session()
  local by_owner = {}
  local listed = tmux_out({
    "list-windows",
    "-t",
    "=" .. SESSION .. ":",
    "-F",
    "#{window_id}\t#{" .. tmux.OWNER_OPTION .. "}",
  })
  for line in (listed .. "\n"):gmatch("([^\n]*)\n") do
    local id, tag = line:match("^(@%d+)\t(.*)$")
    if id and tag ~= "" then
      by_owner[tag] = by_owner[tag] or {}
      table.insert(by_owner[tag], id)
    end
  end
  return by_owner
end

---@param by_owner table<string, string[]>
---@return integer
local function total(by_owner)
  local n = 0
  for _, ids in pairs(by_owner) do
    n = n + #ids
  end
  return n
end

---@param window string
---@return string
local function active(window)
  return tmux_out({ "display-message", "-p", "-t", window, "#{window_active}" })
end

---@param window string
---@return boolean
local function alive(window)
  return harness.tmux({ "display-message", "-p", "-t", window, "#{window_id}" }).stdout:match("^@%d+") ~= nil
end

---@param cmd string
local function run(cmd)
  local ok, err = pcall(vim.cmd, cmd)
  harness.expect(ok, "A :%s raised: %s", cmd, tostring(err))
end

-- ------------------------------------------------------------- Neovim B ---

local B_ADDRESS = ROOT .. "/b.sock"
local B_CONFIG = ROOT .. "/b-claude"
vim.fn.mkdir(B_CONFIG, "p")
local fake_b = harness.fake_claude(ROOT .. "/fake-b")

-- B quits on its own after two minutes, whatever happens here.
local BACKSTOP = "lua vim.defer_fn(function() vim.cmd('qa!') end, 120000)"
local b_proc = vim.system({
  vim.v.progpath,
  "--clean",
  "--headless",
  "--listen",
  B_ADDRESS,
  "-c",
  BACKSTOP,
}, { env = { CLAUDE_CONFIG_DIR = B_CONFIG }, cwd = PROJECT })

local b_chan
harness.expect(
  vim.wait(10000, function()
    local ok, chan = pcall(vim.fn.sockconnect, "pipe", B_ADDRESS, { rpc = true })
    if ok and chan and chan > 0 then
      b_chan = chan
      return true
    end
    return false
  end, 50),
  "Neovim B never started answering on %s",
  B_ADDRESS
)

---Run Lua in B and return its result.
---@param code string
---@param ... any
---@return any
local function in_b(code, ...)
  local ok, res = pcall(vim.rpcrequest, b_chan, "nvim_exec_lua", code, { ... })
  harness.expect(ok, "Neovim B raised: %s", tostring(res))
  return res
end

-- B sets up as a check would: the shared sandbox, its own fake Claude.
in_b(
  [[
local harness_path, cmd = ...
dofile(harness_path).setup()
-- ERRORs recorded for A to read (b_errors below); the rest dropped, as B has
-- no screen to echo them on.
_G.codriver_b_errors = {}
vim.notify = function(msg, level)
  if level == vim.log.levels.ERROR then
    table.insert(_G.codriver_b_errors, tostring(msg))
  end
end
require("codriver").setup({ tmux = { session = "shared" }, claudecode = { terminal_cmd = cmd } })
]],
  here .. "/harness.lua",
  sh_quote(fake_b)
)
local B_TOKEN = in_b("return require('codriver.tmux').owner_token(vim.v.servername, vim.fn.getpid())")

local function b_run(cmd)
  local err = in_b("local ok, err = pcall(vim.cmd, ...) return ok and vim.NIL or tostring(err)", cmd)
  harness.expect(err == vim.NIL or err == nil, "B :%s raised: %s", cmd, tostring(err))
end

-- ------------------------------------------------------------- Neovim A ---

local fake_a = harness.fake_claude(ROOT .. "/fake-a")
codriver.setup({ tmux = { session = SESSION }, claudecode = { terminal_cmd = sh_quote(fake_a) } })
local A_TOKEN = tmux.owner_token(vim.v.servername, vim.fn.getpid())
harness.expect(A_TOKEN ~= B_TOKEN, "A and B have the same owner token %s", A_TOKEN)

-- -------------------------------------------- one window each, distinct ---

run("CodriverStart")
b_run("CodriverStart")
local both = tagged_in_session()
harness.expect_eq(total(both), 2, "after A and B start: tagged windows in " .. SESSION .. " " .. vim.inspect(both))
harness.expect_eq(#(both[A_TOKEN] or {}), 1, "after A and B start: A's windows")
harness.expect_eq(#(both[B_TOKEN] or {}), 1, "after A and B start: B's windows")
local A_WIN, B_WIN = both[A_TOKEN][1], both[B_TOKEN][1]

b_run("CodriverStart")
local again = tagged_in_session()
harness.expect_eq(total(again), 2, "after B starts again: tagged windows " .. vim.inspect(again))
harness.expect_eq((again[B_TOKEN] or {})[1], B_WIN, "after B starts again: B's window id")

-- ------------------------------------------------------ focus is A's own ---

b_run("CodriverFocus")
harness.expect_eq(active(B_WIN), "1", "B :CodriverFocus: B's window #{window_active}")
run("CodriverFocus")
harness.expect_eq(active(A_WIN), "1", "A :CodriverFocus: A's window #{window_active}")
harness.expect(alive(B_WIN), "A :CodriverFocus: B's window %s is gone", B_WIN)

-- ------------------------------------------------- stop is A's own too ---

run("CodriverStop")
harness.expect(not alive(A_WIN), "A :CodriverStop: A's window %s survived", A_WIN)
harness.expect(alive(B_WIN), "A :CodriverStop: B's window %s is gone", B_WIN)

harness.release_fake_claude(fake_a)
local fake_a2 = harness.fake_claude(ROOT .. "/fake-a2")
codriver.setup({ tmux = { session = SESSION }, claudecode = { terminal_cmd = sh_quote(fake_a2) } })
run("CodriverStart")
local restarted = tagged_in_session()
harness.expect_eq(#(restarted[A_TOKEN] or {}), 1, "A started again: A's windows " .. vim.inspect(restarted))
local A_WIN2 = restarted[A_TOKEN][1]

-- ---------------------------------------- B exits: only B's window goes ---

-- B's ERRORs, read while B can still answer.
local b_errors = in_b("return _G.codriver_b_errors")
harness.expect_eq(#b_errors, 0, "ERRORs Neovim B's tmux provider reported " .. vim.inspect(b_errors))

local notified_ok, notify_err = pcall(vim.rpcnotify, b_chan, "nvim_command", "qa!")
harness.expect(notified_ok, "could not ask Neovim B to quit: %s", tostring(notify_err))
local b_exit = b_proc:wait(10000)
harness.expect_eq(b_exit.code, 0, "Neovim B's exit code")
-- B's fake Claude is still lingering here, so only B's VimLeavePre can have
-- closed its window; it is released afterwards.
harness.expect(not alive(B_WIN), "B exited: B's window %s survived its Neovim", B_WIN)
harness.expect(alive(A_WIN2), "B exited: A's window %s went with it", A_WIN2)
harness.release_fake_claude(fake_b)

run("CodriverStop")
harness.release_fake_claude(fake_a2)
harness.expect_eq(#a_errors, 0, "ERRORs Neovim A's tmux provider reported " .. vim.inspect(a_errors))

harness.ok(
  "two Neovims on one tmux session keep one window each under distinct owner tags, a repeated start adds none, "
    .. "focus and stop touch only their own, and a Neovim's exit kills only its own window"
)
