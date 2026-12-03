-- tmux provider wiring — run under real Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/tmux_wiring_check.lua
--
-- codriver.tmux_provider is unit-tested against a fake runner. This drives the
-- wiring around it through the real commands: setup() injecting it as the
-- vendored terminal provider, :CodriverStart reading its failure back into the
-- result line (c-6), :CodriverStop and Neovim exit killing its window
-- (window_lifetime), :CodriverAttachCmd (c-4), and — with `tmux` unset — not a
-- single tmux call and the user's own terminal settings intact (c-11).
--
-- tmux is reached through the harness's shim, which logs every argv and passes
-- through to the real tmux on the sandboxed socket. Each scenario puts its own
-- shim first on PATH (or a PATH with no tmux at all), so its log holds exactly
-- the calls that scenario made. Claude is the harness's fake: nothing here
-- launches a real `claude`.
--
-- Every scenario runs in this one process, set up afresh with its own options,
-- and stops its session before the next. The tmux-unset one runs first, while
-- no setup() has ever configured the tmux provider.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

-- Pass-through needs a real tmux; a missing one fails the check, never skips it.
harness.require_tmux()

local codriver = require("codriver")
local session = require("codriver.session")
local tmux = require("codriver.tmux")

local ORIGINAL_PATH = vim.env.PATH
local ROOT = harness.sandbox_root

-- Hooks are armed in the cwd, and the default tmux session is named after it:
-- both belong in the sandbox, never the repository the check was started from.
local PROJECT = ROOT .. "/wiring-project"
vim.fn.mkdir(PROJECT, "p")
vim.fn.chdir(PROJECT)

local ADDED = PROJECT .. "/added.txt"
harness.write(ADDED, "a file for :CodriverAdd")

---Everything vim.notify was handed, in order.
---
---ERROR-level messages are recorded and not passed on. The default vim.notify
---echoes them as error messages, and an error message emitted under vim.cmd
---(nvim_exec2) is rethrown as a "Vim:" exception — which would make every
---pcall(vim.cmd, ...) below report the provider's ERROR as a Lua error, and
---hide whether the command itself raised one.
---@type { msg: string, level: integer|nil }[]
local notified = {}
do
  local real_notify = vim.notify
  vim.notify = function(msg, level, opts)
    table.insert(notified, { msg = tostring(msg), level = level })
    if level ~= vim.log.levels.ERROR then
      return real_notify(msg, level, opts)
    end
  end
end

---Run :CodriverStart and return its own result line — the status line it ends
---with — and nothing else. No result line fails the check: the provider's
---ERROR notify carries the same cause and :CodriverAttachCmd, so falling back
---to it would let a start that reported nothing pass every line assertion.
---A raise fails the check too: no tmux failure may surface as a Lua error.
---@return string
local function start()
  local from = #notified + 1
  local ok, err = pcall(vim.cmd, "CodriverStart")
  harness.expect(ok, ":CodriverStart raised: %s", tostring(err))
  local others = {}
  for i = from, #notified do
    if notified[i].msg:match("^codriver: listening") then
      return notified[i].msg
    end
    others[#others + 1] = notified[i].msg
  end
  harness.fail(":CodriverStart printed no result line; it notified only:\n%s", table.concat(others, "\n"))
  error("unreachable") -- harness.fail never returns
end

---@return boolean ok
---@return string|nil err
local function stop()
  return pcall(vim.cmd, "CodriverStop")
end

---How many buffers are terminals — an in-editor Claude pane would be one.
---@return integer
local function terminal_buffers()
  local count = 0
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == "terminal" then
      count = count + 1
    end
  end
  return count
end

---Every argv the shim in `dir` logged; none when it was never called.
---@param dir string
---@return string[][]
local function shim_calls(dir)
  if vim.fn.filereadable(dir .. "/tmux.log") ~= 1 then
    return {}
  end
  return harness.read_tmux_shim_log(dir)
end

---Whether `calls` holds exactly `argv`.
---@param calls string[][]
---@param argv string[]
---@return boolean
local function logged(calls, argv)
  local want = table.concat(argv, "\0")
  for _, call in ipairs(calls) do
    if table.concat(call, "\0") == want then
      return true
    end
  end
  return false
end

---Whether any call in `calls` is the tmux subcommand `sub`.
---@param calls string[][]
---@param sub string
---@return boolean
local function called(calls, sub)
  for _, call in ipairs(calls) do
    if call[1] == sub then
      return true
    end
  end
  return false
end

---The live window tagged with `token`, read from the sandboxed server.
---@param token string
---@return string|nil
local function window_owned_by(token)
  local listed = harness.tmux({ "list-windows", "-a", "-F", "#{window_id}\t#{" .. tmux.OWNER_OPTION .. "}" })
  for line in (listed.stdout or ""):gmatch("[^\n]+") do
    local id, tag = line:match("^(@%d+)\t(.*)$")
    if id and tag == token then
      return id
    end
  end
  return nil
end

---`:checkhealth codriver`, rendered.
---@return string
local function health()
  vim.cmd("checkhealth codriver")
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  vim.cmd("bwipeout!")
  return text
end

---@param text string
---@param needle string
---@return string|nil
local function line_with(text, needle)
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    if line:find(needle, 1, true) then
      return line
    end
  end
  return nil
end

---POSIX single-quoting for the fake Claude's path as terminal_cmd, which tmux
---runs under `sh -c`. Not vim.fn.shellescape: that follows 'shell'.
---@param word string
---@return string
local function sh_quote(word)
  return "'" .. word:gsub("'", "'\\''") .. "'"
end

---A shim directory under the sandbox, put first on PATH.
---@param name string
---@param opts table|nil harness.tmux_shim options
---@return string dir
local function use_shim(name, opts)
  local dir = ROOT .. "/" .. name
  harness.tmux_shim(dir, opts)
  vim.env.PATH = dir .. ":" .. ORIGINAL_PATH
  return dir
end

-- ------------------------------------------------- tmux unset (c-11) ---
-- The in-editor path exactly as before: the user's own provider and split side
-- reach the vendored terminal, and tmux is never so much as asked its version.

local recorded = {}
local user_provider = {
  setup = function() end,
  open = function(_, _, config)
    table.insert(recorded, { fn = "open", split_side = type(config) == "table" and config.split_side or nil })
  end,
  close = function() end,
  simple_toggle = function() end,
  focus_toggle = function() end,
  get_active_bufnr = function()
    return nil
  end,
  is_available = function()
    return true
  end,
}

local shim_unset = use_shim("shim-unset")
codriver.setup({ claudecode = { terminal = { provider = user_provider, split_side = "left" } } })
local unset_line = start()
local unset_opens = #recorded
local unset_split = recorded[1] and recorded[1].split_side
local unset_add_ok, unset_add_err = pcall(vim.cmd, "CodriverAdd " .. vim.fn.fnameescape(ADDED))
local unset_stop_ok, unset_stop_err = stop()
vim.env.PATH = ORIGINAL_PATH
local unset_calls = shim_calls(shim_unset)

harness.expect_match(unset_line, "^codriver: listening", "tmux unset: :CodriverStart")
harness.expect_eq(unset_opens, 1, "tmux unset: opens the user's provider received on :CodriverStart")
harness.expect_eq(unset_split, "left", "tmux unset: the split_side the user's provider was opened with")
harness.expect(unset_add_ok, "tmux unset: :CodriverAdd raised: %s", tostring(unset_add_err))
harness.expect(unset_stop_ok, "tmux unset: :CodriverStop raised: %s", tostring(unset_stop_err))
harness.expect_eq(#unset_calls, 0, "tmux unset: tmux calls across start/add/stop " .. vim.inspect(unset_calls))

-- ------------------------------------------------ :CodriverAttachCmd (c-4) ---
-- Registered by setup(), and a thin dispatch to attach.run — with no args: the
-- command's own args table must not arrive as run()'s deps.

local attach = require("codriver.attach")
local commands_now = vim.api.nvim_get_commands({})
local real_run = attach.run
local runs = {}
attach.run = function(...)
  table.insert(runs, { n = select("#", ...), first = (...) })
end
local attach_ok, attach_err = pcall(vim.cmd, "CodriverAttachCmd")
attach.run = real_run

harness.expect(commands_now.CodriverAttachCmd ~= nil, ":CodriverAttachCmd is not registered after setup()")
harness.expect(attach_ok, ":CodriverAttachCmd raised: %s", tostring(attach_err))
harness.expect_eq(#runs, 1, ":CodriverAttachCmd calls to attach.run")
harness.expect_eq(runs[1].n, 0, "arguments :CodriverAttachCmd passed to attach.run")

-- ------------------------------- tmux too old: start and health agree (c-6, c-7) ---
-- One version check for both surfaces: a start path with its own parse that
-- let 2.9a through would launch here while health reports an error.

local shim_old = use_shim("shim-old", { version = "tmux 2.9a" })
codriver.setup({ tmux = { session = "wiring-old" } })
local old_line = start()
local old_listening = session.snapshot().listening
local old_terminals = terminal_buffers()
local old_health = health()
local old_stop_ok, old_stop_err = stop()
vim.env.PATH = ORIGINAL_PATH
local old_calls = shim_calls(shim_old)

harness.expect_contains(old_line, "(no terminal: ", "tmux 2.9a: the :CodriverStart line")
harness.expect_contains(old_line, "2.9a", "tmux 2.9a: the :CodriverStart line")
harness.expect_contains(old_line, ":CodriverAttachCmd", "tmux 2.9a: the :CodriverStart line")
harness.expect_eq(old_listening, true, "tmux 2.9a: the server is still listening")
harness.expect_eq(old_terminals, 0, "tmux 2.9a: in-editor terminal buffers opened in tmux's place")
harness.expect(not called(old_calls, "new-window"), "tmux 2.9a: a window was launched anyway")
local old_health_line = line_with(old_health, "Claude opens in tmux")
harness.expect(old_health_line ~= nil, "tmux 2.9a: no tmux line in :checkhealth codriver:\n%s", old_health)
harness.expect_contains(old_health_line, "ERROR", "tmux 2.9a: the health line")
harness.expect_contains(old_health_line, "2.9a", "tmux 2.9a: the health line")
harness.expect(old_stop_ok, "tmux 2.9a: :CodriverStop raised: %s", tostring(old_stop_err))

-- --------------------------------------------- no tmux on PATH (c-6) ---
-- Then :CodriverAdd, unconnected: the vendored send_at_mention reaches for
-- terminal.open() on its own, which must neither raise nor open a pane.

local no_tmux = ROOT .. "/no-tmux"
vim.fn.mkdir(no_tmux, "p")
vim.env.PATH = no_tmux
codriver.setup({ tmux = true })
local missing_line = start()
local missing_listening = session.snapshot().listening
local missing_add_ok, missing_add_err = pcall(vim.cmd, "CodriverAdd " .. vim.fn.fnameescape(ADDED))
local missing_terminals = terminal_buffers()
local missing_stop_ok, missing_stop_err = stop()
vim.env.PATH = ORIGINAL_PATH

harness.expect_contains(missing_line, "(no terminal: ", "no tmux: the :CodriverStart line")
harness.expect_contains(missing_line, "tmux", "no tmux: the :CodriverStart line")
harness.expect_contains(missing_line, ":CodriverAttachCmd", "no tmux: the :CodriverStart line")
harness.expect_eq(missing_listening, true, "no tmux: the server is still listening")
harness.expect(missing_add_ok, "no tmux: :CodriverAdd raised: %s", tostring(missing_add_err))
harness.expect_eq(missing_terminals, 0, "no tmux: in-editor terminal buffers after :CodriverStart and :CodriverAdd")
harness.expect(missing_stop_ok, "no tmux: :CodriverStop raised: %s", tostring(missing_stop_err))

-- ------------------------------------------------- a failed launch (c-6) ---

use_shim("shim-boom", { fail = { cmd = "new-window", stderr = "boom" } })
codriver.setup({ tmux = { session = "wiring-boom" } })
local boom_line = start()
local boom_terminals = terminal_buffers()
local boom_stop_ok, boom_stop_err = stop()
vim.env.PATH = ORIGINAL_PATH

harness.expect_contains(boom_line, "(no terminal: ", "new-window failing: the :CodriverStart line")
harness.expect_contains(boom_line, "boom", "new-window failing: the :CodriverStart line")
harness.expect_contains(boom_line, ":CodriverAttachCmd", "new-window failing: the :CodriverStart line")
harness.expect_eq(boom_terminals, 0, "new-window failing: in-editor terminal buffers")
harness.expect(boom_stop_ok, "new-window failing: :CodriverStop raised: %s", tostring(boom_stop_err))

-- ------------------------------------- a launch, then :CodriverStop kills it ---

local fake = harness.fake_claude(ROOT .. "/fake-claude")
local shim_ok = use_shim("shim-ok")
codriver.setup({ tmux = { session = "wiring" }, claudecode = { terminal_cmd = sh_quote(fake) } })
local ok_line = start()
local ok_record, ok_record_err = harness.read_fake_claude(fake, 10000)
local token = tmux.owner_token(vim.v.servername, vim.fn.getpid())
local window = window_owned_by(token)
local ok_stop_ok, ok_stop_err = stop()
local ok_calls = shim_calls(shim_ok)
local window_after_stop = window_owned_by(token)
vim.env.PATH = ORIGINAL_PATH
harness.release_fake_claude(fake)

harness.expect_contains(ok_line, "wiring", "a launch: the :CodriverStart line")
harness.expect_contains(ok_line, "attach -t =wiring", "a launch: the :CodriverStart line")
harness.expect(ok_record ~= nil, "a launch: the fake Claude never started: %s", tostring(ok_record_err))
harness.expect(window ~= nil, "a launch: no live window tagged %s", token)
harness.expect(ok_stop_ok, "a launch: :CodriverStop raised: %s", tostring(ok_stop_err))
harness.expect(
  logged(ok_calls, { "kill-window", "-t", window }),
  "a launch: :CodriverStop never ran kill-window on %s:\n%s",
  tostring(window),
  vim.inspect(ok_calls)
)
harness.expect_eq(window_after_stop, nil, "a launch: the window tagged as this Neovim's after :CodriverStop")

-- -------------------------------------- Neovim exiting kills its window ---
-- A child Neovim shares this sandbox's tmux server (TMUX_TMPDIR is inherited;
-- a CLAUDE_CONFIG_DIR of its own keeps its lock dir empty), launches Claude,
-- reports its window and ends. Its VimLeavePre is the only thing left to kill
-- the window, so a kill-window in its shim log was run on the way out.

local shim_child = ROOT .. "/shim-child"
harness.tmux_shim(shim_child)
local child_fake = harness.fake_claude(ROOT .. "/fake-child")
local child_report = ROOT .. "/child.json"
local child_config = ROOT .. "/child-claude"
vim.fn.mkdir(child_config, "p")
local child_script = ROOT .. "/child.lua"
harness.write(
  child_script,
  ([[
local harness = dofile(%q).setup()
vim.fn.chdir(%q)
require("codriver").setup({ tmux = { session = "wiring-child" }, claudecode = { terminal_cmd = %q } })
vim.cmd("CodriverStart")
local record, err = harness.read_fake_claude(%q, 10000)
harness.expect(record ~= nil, "the child's Claude never started: %%s", tostring(err))
local token = require("codriver.tmux").owner_token(vim.v.servername, vim.fn.getpid())
local listed = harness.tmux({ "list-windows", "-a", "-F", "#{window_id}\t#{@codriver_owner}" }).stdout or ""
local window
for line in listed:gmatch("[^\n]+") do
  local id, tag = line:match("^(@%%d+)\t(.*)$")
  if tag == token then
    window = id
  end
end
harness.expect(window ~= nil, "the child has no window tagged %%s", token)
local f = assert(io.open(%q, "w"))
f:write(vim.json.encode({ token = token, window = window }))
f:close()
harness.ok("launched; exiting")
]]):format(here .. "/harness.lua", PROJECT, sh_quote(child_fake), child_fake, child_report)
)

local child = harness.run({ vim.v.progpath, "--clean", "--headless", "-l", child_script }, {
  env = { CLAUDE_CONFIG_DIR = child_config, PATH = shim_child .. ":" .. ORIGINAL_PATH },
})
harness.release_fake_claude(child_fake)
local reported = vim.fn.filereadable(child_report) == 1
    and vim.json.decode(table.concat(vim.fn.readfile(child_report), "\n"))
  or nil
local child_calls = shim_calls(shim_child)
local child_window_after = reported and window_owned_by(reported.token) or nil

harness.expect_eq(child.code, 0, "the child Neovim failed:\n" .. tostring(child.stderr))
harness.expect(reported ~= nil, "the child never reported its window:\n%s", tostring(child.stderr))
harness.expect(
  logged(child_calls, { "kill-window", "-t", reported.window }),
  "the child's exit never ran kill-window on %s:\n%s",
  reported.window,
  vim.inspect(child_calls)
)
harness.expect_eq(child_window_after, nil, "the window tagged as the exited child's")

harness.ok(
  "tmux unset makes no tmux call; :CodriverStart reports tmux failures with :CodriverAttachCmd and keeps the server; "
    .. ":CodriverStop and Neovim exit kill the owned window"
)
