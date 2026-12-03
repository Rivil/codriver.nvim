-- One Claude window per Neovim — run under real Neovim by `mise run test-nvim`,
-- or alone:
--
--   nvim --clean --headless -l tests/nvim/tmux_reuse_check.lua
--
-- Real tmux on the sandboxed socket, and a fake Claude that never connects, so
-- every command below lands while "Claude is still starting" — the moment the
-- vendored layer reaches for terminal.open() again and again. However often it
-- does, this Neovim keeps exactly one window, the same @id, found each time by
-- its owner tag (c-3, c-12). Once that window is gone, a start opens one more.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

harness.require_tmux()

local codriver = require("codriver")
local tmux = require("codriver.tmux")

local ROOT = harness.sandbox_root
local PROJECT = ROOT .. "/reuse-project"
vim.fn.mkdir(PROJECT, "p")
vim.fn.chdir(PROJECT)
local ADDED = PROJECT .. "/added.txt"
harness.write(ADDED, "a file for :CodriverAdd")

local SESSION = "reuse"
local TOKEN = tmux.owner_token(vim.v.servername, vim.fn.getpid())

-- ERROR notifies are recorded, not echoed: under vim.cmd an echoed error
-- message is rethrown as a "Vim:" exception, which would hide whether the
-- command itself raised. The tmux provider reports every failure at ERROR,
-- so they are shown with any window-count failure and asserted empty at the end.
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

---Every live window tagged with this Neovim's token, across all sessions.
---@return string[]
local function own_windows()
  local ids = {}
  local listed = tmux_out({ "list-windows", "-a", "-F", "#{window_id}\t#{" .. tmux.OWNER_OPTION .. "}" })
  for line in (listed .. "\n"):gmatch("([^\n]*)\n") do
    local id, tag = line:match("^(@%d+)\t(.*)$")
    if id and tag == TOKEN then
      ids[#ids + 1] = id
    end
  end
  return ids
end

---@param window string
---@return string
local function active(window)
  return tmux_out({ "display-message", "-p", "-t", window, "#{window_active}" })
end

---Run an Ex command; fail the check if it raises.
---@param cmd string
local function run(cmd)
  local ok, err = pcall(vim.cmd, cmd)
  harness.expect(ok, ":%s raised: %s", cmd, tostring(err))
end

---The ERRORs recorded so far, for a failure message.
---@return string
local function errors()
  local out = {}
  for _, n in ipairs(notified) do
    if n.level == vim.log.levels.ERROR then
      out[#out + 1] = n.msg
    end
  end
  return #out == 0 and "" or ("; ERRORs: " .. vim.inspect(out))
end

---@param label string
---@param want string
local function expect_one(label, want)
  local ids = own_windows()
  harness.expect_eq(#ids, 1, label .. ": windows tagged as this Neovim's " .. vim.inspect(ids) .. errors())
  harness.expect_eq(ids[1], want, label .. ": this Neovim's window id")
end

local fake = harness.fake_claude(ROOT .. "/fake-reuse")
codriver.setup({ tmux = { session = SESSION }, claudecode = { terminal_cmd = sh_quote(fake) } })

-- A buffer with text in it, for :CodriverSend's range.
vim.cmd("enew")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "local x = 1" })

run("CodriverStart")
local record, record_err = harness.read_fake_claude(fake, 10000)
harness.expect(record ~= nil, "the fake Claude never started: %s", tostring(record_err))
local first = own_windows()
harness.expect_eq(#first, 1, ":CodriverStart: windows tagged as this Neovim's " .. vim.inspect(first))
local W = first[1]

run("1CodriverSend")
expect_one(":CodriverSend before Claude connects", W)

run("CodriverAdd " .. vim.fn.fnameescape(ADDED))
expect_one(":CodriverAdd before Claude connects", W)

-- Another window in the same session takes the focus, so :CodriverFocus has
-- something to do — new-window would make Claude's window active anyway.
tmux_out({ "new-window", "-t", "=" .. SESSION .. ":" })
harness.expect_eq(active(W), "0", "Claude's window is still active after another window opened")
run("CodriverFocus")
expect_one(":CodriverFocus", W)
harness.expect_eq(active(W), "1", ":CodriverFocus: Claude's window #{window_active}")

run("CodriverStart")
expect_one("a second :CodriverStart", W)

run("Codriver")
expect_one(":Codriver", W)

-- Claude exits; tmux closes its window. The next start opens exactly one.
harness.release_fake_claude(fake)
local gone = vim.wait(10000, function()
  return #own_windows() == 0
end, 100)
harness.expect(gone, "Claude's window %s outlived its process", W)

local fake_again = harness.fake_claude(ROOT .. "/fake-reuse-again")
codriver.setup({ tmux = { session = SESSION }, claudecode = { terminal_cmd = sh_quote(fake_again) } })
run("CodriverStart")
local again = own_windows()
harness.expect_eq(
  #again,
  1,
  "a start after the window was gone: windows tagged as this Neovim's " .. vim.inspect(again)
)
harness.expect(again[1] ~= W, "a start after the window was gone reused the dead id %s", W)

run("CodriverStop")
harness.release_fake_claude(fake_again)
harness.expect_eq(#own_windows(), 0, ":CodriverStop: windows still tagged as this Neovim's")
harness.expect_eq(errors(), "", "ERRORs the tmux provider reported")

harness.ok(
  ":CodriverStart, :CodriverSend, :CodriverAdd, :CodriverFocus, a second :CodriverStart and :Codriver before Claude "
    .. "connects leave exactly one window, the same @id, and :CodriverFocus makes it active; once it is gone, "
    .. ":CodriverStart opens exactly one new one"
)
