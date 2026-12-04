-- Wire the inbox poller, winbar, status and :CodriverReplies — run under real
-- Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/inbox_lifecycle_check.lua
--
-- A real session serves a real project folder, brought up by auto_start with no
-- :CodriverStart call, so the poller is proven to hang off the shared session
-- start rather than one command.
--
--   c-8:   pending messages show in the winbar and :CodriverStatus, and both go
--          back to the plain role render once Claude deletes them.
--   c-11:  a dot-temp or lock alone never counts.
--   c-16:  a reply is announced without moving focus, appended under its
--          message's header to a read-only buffer, and deleted; a reply still
--          being written is never read; :CodriverStop stops the poller, and
--          :CodriverAttachCmd starts it again; :CodriverStop also stops it when
--          the server already went down without codriver.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

---A terminal provider that puts nothing on screen: Claude is outside Neovim.
---@return table
local function stub_provider()
  local provider = {}
  for _, name in ipairs({ "setup", "open", "close", "simple_toggle", "focus_toggle" }) do
    provider[name] = function() end
  end
  provider.get_active_bufnr = function()
    return nil
  end
  provider.is_available = function()
    return true
  end
  return provider
end

local notified = {}
do
  local real_notify = vim.notify
  vim.notify = function(msg, level, opts)
    table.insert(notified, { msg = tostring(msg), level = level })
    return real_notify(msg, level, opts)
  end
end

-- Every message, from any source: a W10 from appending to the read-only
-- reply buffer would reach the user here.
local W10_seen = false
vim.api.nvim_create_autocmd("FileChangedRO", {
  callback = function()
    W10_seen = true
  end,
})

---@param path string
---@param data string
---@param mode string|nil
local function put(path, data, mode)
  local f = assert(io.open(path, mode or "wb"))
  f:write(data)
  f:close()
end

---@param ms integer
---@param cond fun(): boolean
---@return boolean
local function within(ms, cond)
  return vim.wait(ms, cond, 50) == true
end

-- ------------------------------------------- auto_start, no :CodriverStart ---

local PROJECT = harness.sandbox_root .. "/project"
vim.fn.mkdir(PROJECT, "p")
vim.fn.chdir(PROJECT)

local codriver = require("codriver")
local inbox = require("codriver.inbox")
local replies = require("codriver.replies")
local role = require("codriver.role")
local state = require("codriver.hook.state")
local statusline = require("codriver.statusline")

codriver.setup({ auto_start = true, claudecode = { terminal = { provider = stub_provider() } } })

local serving = state.serving()
harness.expect(type(serving) == "string" and serving ~= "", "auto_start is not serving a project")
harness.expect(replies.running(), "auto_start brought a session up with no reply poller")
local DIR = inbox.dir(serving)
local RDIR = inbox.replies_dir(DIR)

---The winbar exactly as it renders with no inbox count.
---@return string
local function role_only()
  local part = statusline.component(role.get())
  return ("%%#%s#%s"):format(part.highlight, part.text)
end

---What :CodriverStatus says right now.
---@return string
local function status_line()
  local before = #notified
  vim.cmd("CodriverStatus")
  harness.expect_eq(#notified, before + 1, ":CodriverStatus notifications")
  return notified[#notified].msg
end

harness.expect_eq(vim.o.winbar, role_only(), "the winbar with an empty inbox")

-- A pending message shows in the winbar of an auto-started session.
local ok1, first = inbox.write(DIR, "should I rename it?")
harness.expect(ok1, "inbox.write failed: %s", tostring(first))
harness.expect(
  within(2000, function()
    return vim.o.winbar:find("1 unanswered", 1, true) ~= nil
  end),
  "auto_start: a pending message did not reach the winbar within 2 s (winbar: %q)",
  vim.o.winbar
)

-- ------------------------------------------- c-16: a reply, focus untouched ---

vim.fn.mkdir(RDIR, "p")
local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
local reply1 = RDIR .. "/" .. inbox.reply_name(first)
put(reply1, "Yes — call it `serve_inbox`.\n")
local before_reply = #notified
harness.expect(
  within(2000, function()
    return vim.fn.filereadable(reply1) == 0
  end),
  "the reply file was not taken in within 2 s"
)
local replied = false
for i = before_reply + 1, #notified do
  if notified[i].msg:find(first, 1, true) and notified[i].level == vim.log.levels.INFO then
    replied = true
  end
end
harness.expect(replied, "no INFO notification named the message Claude replied to")
harness.expect_eq(vim.api.nvim_get_current_win(), win, "the current window after a reply")
harness.expect_eq(vim.api.nvim_get_current_buf(), buf, "the current buffer after a reply")
harness.expect(not W10_seen, "appending a reply changed a read-only buffer (W10 at the user)")

-- ----------------------------------------- c-8: counts in winbar and status ---

local ok2, second = inbox.write(DIR, "and the test?")
harness.expect(ok2, "inbox.write failed: %s", tostring(second))
harness.expect(
  within(2000, function()
    return vim.o.winbar:find("2 unanswered", 1, true) ~= nil
  end),
  "two pending messages did not reach the winbar within 2 s (winbar: %q)",
  vim.o.winbar
)
harness.expect_contains(status_line(), "2 unanswered messages", ":CodriverStatus with two pending")

-- Claude deletes both, not codriver: a count cached at send time fails here.
os.remove(DIR .. "/" .. first)
os.remove(DIR .. "/" .. second)
harness.expect(
  within(2000, function()
    return vim.o.winbar == role_only()
  end),
  "the winbar did not drop the count within 2 s of the inbox emptying (winbar: %q)",
  vim.o.winbar
)
harness.expect_not_contains(status_line(), "unanswered", ":CodriverStatus with an empty inbox")

-- c-11: a dot-temp and a lock alone never count.
put(DIR .. "/.20261204T101010-0001.md.tmp", "half a mess")
put(DIR .. "/.20261204T101010-0001.lock", "")
vim.wait(1500)
harness.expect_eq(vim.o.winbar, role_only(), "the winbar with only a dot-temp and a lock in the inbox")
harness.expect_not_contains(status_line(), "unanswered", ":CodriverStatus with only a dot-temp and a lock")
os.remove(DIR .. "/.20261204T101010-0001.md.tmp")
os.remove(DIR .. "/.20261204T101010-0001.lock")

-- --------------------------------------------- :CodriverReplies, read-only ---

vim.cmd("CodriverReplies")
local rbuf = vim.api.nvim_get_current_buf()
local text = table.concat(vim.api.nvim_buf_get_lines(rbuf, 0, -1, false), "\n")
harness.expect_contains(text, "## Reply to " .. first, "the reply buffer's header")
harness.expect_contains(text, "> should I rename it?", "the reply header's queued text")
harness.expect_contains(text, "Yes — call it `serve_inbox`.", "the reply body")
harness.expect_eq(vim.bo[rbuf].modifiable, false, "the reply buffer's 'modifiable'")
harness.expect_eq(vim.bo[rbuf].readonly, true, "the reply buffer's 'readonly'")
harness.expect_eq(vim.bo[rbuf].buftype, "nofile", "the reply buffer's 'buftype'")
harness.expect(not pcall(vim.cmd, "normal! ix"), "typing into the reply buffer did not error")
vim.cmd("close")

-- ------------------------------ c-16: a reply still being written is never read ---

local ok3, third = inbox.write(DIR, "slow one")
harness.expect(ok3, "inbox.write failed: %s", tostring(third))
local reply3 = RDIR .. "/" .. inbox.reply_name(third)
local CHUNKS = 6
local written = 0
put(reply3, "SLOW-0\n")
local writer = assert(vim.uv.new_timer())
writer:start(300, 300, function()
  written = written + 1
  if written >= CHUNKS then
    writer:stop()
    writer:close()
    return
  end
  put(reply3, ("SLOW-%d\n"):format(written), "ab")
end)

local partial_seen = false
vim.wait(300 * CHUNKS + 100, function()
  local body = table.concat(vim.api.nvim_buf_get_lines(rbuf, 0, -1, false), "\n")
  if written < CHUNKS and body:find("SLOW-0", 1, true) then
    partial_seen = true
  end
  return false
end, 20)
harness.expect(not partial_seen, "a reply was read while it was still being appended to")
harness.expect(
  within(2000, function()
    return vim.fn.filereadable(reply3) == 0
  end),
  "the slow reply was not taken in within 2 s of its last write"
)
local lines = vim.api.nvim_buf_get_lines(rbuf, 0, -1, false)
local body = table.concat(lines, "\n")
for i = 0, CHUNKS - 1 do
  harness.expect_contains(body, ("SLOW-%d"):format(i), "the slow reply in the buffer (truncated?)")
end
local first_at, third_at
for i, line in ipairs(lines) do
  if line == "## Reply to " .. first then
    first_at = i
  elseif line == "## Reply to " .. third then
    third_at = i
  end
end
harness.expect(first_at and third_at and first_at < third_at, "the second reply is not appended below the first")
os.remove(DIR .. "/" .. third)

-- ------------------------------------------------- :CodriverStop stops it ---

vim.cmd("CodriverStop")
harness.expect(not replies.running(), ":CodriverStop left the reply poller running")
harness.expect_eq(vim.o.winbar, "", "the winbar after :CodriverStop")
local ok4, fourth = inbox.write(DIR, "after stop")
harness.expect(ok4, "inbox.write failed: %s", tostring(fourth))
local reply4 = RDIR .. "/" .. inbox.reply_name(fourth)
put(reply4, "too late\n")
vim.wait(3000)
harness.expect(vim.fn.filereadable(reply4) == 1, "a reply was taken in 3 s after :CodriverStop")

-- ------------------------------------- :CodriverAttachCmd serves it again ---

-- No clipboard, so the attach command lands in the unnamed register rather
-- than the developer's system clipboard.
local real_has = vim.fn.has
vim.fn.has = function(feature)
  return feature == "clipboard" and 0 or real_has(feature)
end
vim.cmd("CodriverAttachCmd")
vim.fn.has = real_has
harness.expect(replies.running(), ":CodriverAttachCmd brought a session up with no reply poller")
harness.expect(
  within(2000, function()
    return vim.fn.filereadable(reply4) == 0 and vim.o.winbar:find("1 unanswered", 1, true) ~= nil
  end),
  ":CodriverAttachCmd: the waiting reply was not taken in, or the pending count not shown, within 2 s (winbar: %q)",
  vim.o.winbar
)

-- ----------------- a server that went down without codriver: stop clears ---

-- The vendored server stopped behind codriver's back: the poller it served is
-- still running, and :CodriverStop finds no session to stop.
local vendored_ok = require("codriver.vendor.claudecode").stop()
harness.expect(vendored_ok, "the vendored stop() failed")
harness.expect(replies.running(), "precondition: the poller should outlive a server stopped directly")
local before_stop = #notified
vim.cmd("CodriverStop")
local said_none = false
for i = before_stop + 1, #notified do
  said_none = said_none or notified[i].msg:find("no session to stop", 1, true) ~= nil
end
harness.expect(said_none, ":CodriverStop on a server already down did not say there was no session to stop")
harness.expect(not replies.running(), ":CodriverStop with the server already down left the reply poller running")
harness.expect_eq(vim.o.winbar, "", "the winbar after :CodriverStop with the server already down")

-- ---------------------------------------------------------------- teardown ---

harness.expect(pcall(vim.cmd, "CodriverStop"), "CodriverStop threw")
harness.expect_eq(#harness.lock_files(), 0, "lockfiles left behind")

harness.ok(
  "auto_start and :CodriverAttachCmd run the reply poller; pending counts track the disk in winbar and status; "
    .. "replies land read-only without moving focus, never half-written; :CodriverStop stops the poller"
)
