-- The inbox watch command through its real process boundary — run under real
-- Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/inbox_watch_check.lua
--
-- Every case spawns exactly inbox.watch_command(<project>) under `sh -c` —
-- the string Claude is handed, never the script path — and times it against
-- real files: it exits within 2 s of a message appearing, at once when one is
-- already pending, and never while the folder holds no message (c-5, c-11).

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local inbox = require("codriver.inbox")

local ROOT = harness.sandbox_root
local case_n = 0

---A fresh project dir for one case.
---@return string project, string folder
local function project()
  case_n = case_n + 1
  local p = ROOT .. "/work/p" .. case_n
  vim.fn.mkdir(p, "p")
  return p, inbox.dir(p)
end

---Spawn the watch command for `p` the way Claude's Bash tool runs it.
---@param p string
---@return table watch { proc, started, done, result }
local function watch(p)
  local w = { started = vim.uv.hrtime() }
  w.cmd = inbox.watch_command(p)
  w.proc = vim.system({ "sh", "-c", w.cmd }, { text = true }, function(result)
    w.result = result
    w.ended = vim.uv.hrtime()
  end)
  return w
end

---Stop a watch that is still running, and anything it spawned.
---@param w table
local function stop(w)
  if not w.result then
    pcall(w.proc.kill, w.proc, 15)
    vim.wait(2000, function()
      return w.result ~= nil
    end, 20)
  end
  -- sh may have forked rather than exec'd: take the nvim child down by its
  -- unique folder argument too, with the SIGTERM Claude's task stop sends.
  local pattern = inbox.dir(w.project)
  vim.system({ "pkill", "-TERM", "-f", pattern }):wait()
  local gone = vim.wait(3000, function()
    return vim.system({ "pgrep", "-f", pattern }):wait().code ~= 0
  end, 100)
  if not gone then
    vim.system({ "pkill", "-KILL", "-f", pattern }):wait()
    harness.fail("the watch for %s survived SIGTERM", pattern)
  end
end

---@param ms integer
---@param w table
---@return boolean exited
local function wait_exit(w, ms)
  return vim.wait(ms, function()
    return w.result ~= nil
  end, 20)
end

---Write a message the way codriver does: temp, then rename into place.
---@param folder string
---@param name string
local function drop(folder, name)
  vim.fn.mkdir(folder, "p")
  local tmp = folder .. "/.drop.tmp"
  harness.write(tmp, "hello")
  assert(os.rename(tmp, folder .. "/" .. name))
end

-- The command is the builder's string and nothing else.
do
  local p = project()
  local cmd = inbox.watch_command(p)
  harness.expect_contains(cmd, inbox.WATCH_SCRIPT, "watch command")
  harness.expect(
    vim.uv.fs_stat(inbox.plugin_root() .. "/" .. inbox.WATCH_SCRIPT) ~= nil,
    "the watch script %s is not on disk",
    inbox.WATCH_SCRIPT
  )
end

-- Empty folder: still running after 3 s.
do
  local p, folder = project()
  vim.fn.mkdir(folder, "p")
  local w = watch(p)
  w.project = p
  local exited = wait_exit(w, 3000)
  stop(w)
  harness.expect(not exited, "watch exited on an empty folder: %s", vim.inspect(w.result))
  harness.ok("an empty folder keeps the watch running")
end

-- A message renamed in at T: exits 0 by T + 2 s and names it.
do
  local p, folder = project()
  vim.fn.mkdir(folder, "p")
  local w = watch(p)
  w.project = p
  vim.wait(1200) -- let it settle into polling
  local name = inbox.name(os.time(), 1, false)
  local t = vim.uv.hrtime()
  drop(folder, name)
  local exited = wait_exit(w, 2000)
  stop(w)
  harness.expect(exited, "watch did not exit within 2 s of %s appearing", name)
  harness.expect((w.ended - t) / 1e6 <= 2000, "watch took %d ms", (w.ended - t) / 1e6)
  harness.expect_eq(w.result.code, 0, "watch exit code")
  harness.expect_contains(w.result.stdout, name, "watch stdout")
  harness.ok("a new message ends the watch within 2 s")
end

-- Already pending at start: exits within 0.5 s.
do
  local p, folder = project()
  local name = inbox.name(os.time(), 1, true)
  drop(folder, name)
  local w = watch(p)
  w.project = p
  local exited = wait_exit(w, 500)
  stop(w)
  harness.expect(exited, "watch did not exit within 0.5 s with %s already pending", name)
  harness.expect_eq(w.result.code, 0, "watch exit code")
  harness.expect_contains(w.result.stdout, name, "watch stdout")
  harness.ok("a pending message ends the watch at once")
end

-- Only non-messages present: still running after 3 s (c-11).
do
  local p, folder = project()
  harness.write(folder .. "/.20261204T101010-0001-42-1.tmp", "half")
  harness.write(folder .. "/.x.md.lock", "")
  harness.write(folder .. "/replies/x.md.reply.md", "an answer")
  harness.write(folder .. "/notes.txt", "notes")
  local w = watch(p)
  w.project = p
  local exited = wait_exit(w, 3000)
  stop(w)
  harness.expect(not exited, "watch woke on a temp, lock, reply or non-md file: %s", vim.inspect(w.result))
  harness.ok("temps, locks, replies and other files never wake the watch")
end

-- Folder missing at start: keeps polling, then exits once a message appears.
do
  local p, folder = project()
  harness.expect(vim.uv.fs_stat(folder) == nil, "folder should not exist yet")
  local w = watch(p)
  w.project = p
  local early = wait_exit(w, 1500)
  local name = inbox.name(os.time(), 1, false)
  if not early then
    drop(folder, name)
  end
  local exited = early or wait_exit(w, 2500)
  stop(w)
  harness.expect(not early, "watch exited on a missing folder: %s", vim.inspect(w.result))
  harness.expect(exited, "watch did not exit once the folder and a message appeared")
  harness.expect_eq(w.result.code, 0, "watch exit code")
  harness.expect_contains(w.result.stdout, name, "watch stdout")
  harness.ok("a missing folder is polled until a message appears")
end

harness.ok("all inbox watch checks passed")
