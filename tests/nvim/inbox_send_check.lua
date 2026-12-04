-- Route outside-Neovim sends into the inbox — run under real Neovim by
-- `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/inbox_send_check.lua
--
-- A real session serves a real git repository, with no Claude terminal in
-- Neovim and no tmux: exactly the setup of a Claude attached from outside.
--
--   c-1/c-9:  :CodriverSendText queues one message file holding the exact
--             bytes, adds the .gitignore entry once, and git never sees a
--             message file.
--   c-14:     :CodriverSendText! queues exactly one draft.
--   c-2:      review-on-save into an unwritable inbox leaves the snapshot
--             where it was, so the next save's queued prompt still carries
--             the first change; and a queued review, answered by a transcript
--             whose inbox chores come before the final REVIEW text, renders
--             through the real Stop hook.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

---A terminal provider that puts nothing on screen: there is no Claude
---terminal in this Neovim, which is the case under test.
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

---@param needle string
---@param level integer|nil
---@return boolean
local function was_notified(needle, level)
  for _, n in ipairs(notified) do
    if n.msg:find(needle, 1, true) and (level == nil or n.level == level) then
      return true
    end
  end
  return false
end

---@param path string
---@return string|nil
local function read_bytes(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

-- ------------------------------------------------------- a real git repo ---

local PROJECT = harness.sandbox_root .. "/project"
vim.fn.mkdir(PROJECT, "p")
local init = harness.run({ "git", "init", "-q", PROJECT })
harness.expect_eq(init.code, 0, "git init failed: " .. tostring(init.stderr))
vim.fn.chdir(PROJECT)

local codriver = require("codriver")
local inbox = require("codriver.inbox")
local state = require("codriver.hook.state")
local snapshot = require("codriver.review.snapshot")

codriver.setup({ review_on_save = true, claudecode = { terminal = { provider = stub_provider() } } })
vim.cmd("CodriverStart")

local serving = state.serving()
harness.expect(type(serving) == "string" and serving ~= "", "CodriverStart is not serving a project")
local DIR = inbox.dir(serving)
local GITIGNORE = serving .. "/.gitignore"

-- ------------------------------------------- c-1: the exact bytes, queued ---

local TEXT = "first line — ünïcode ✓\nsecond line\n\nlast, no trailing newline"
vim.api.nvim_cmd({ cmd = "CodriverSendText", args = { TEXT } }, {})

local pending = inbox.pending(DIR)
harness.expect_eq(#pending, 1, "one :CodriverSendText must queue exactly one message file")
harness.expect(not inbox.is_draft(pending[1]), "a plain send queued a draft: %s", pending[1])
harness.expect_eq(read_bytes(DIR .. "/" .. pending[1]), TEXT, "the queued message's bytes")
harness.expect(was_notified("queued", vim.log.levels.INFO), "no INFO notification said the message was queued")
harness.expect(
  was_notified("no Claude connected yet", vim.log.levels.INFO),
  "with no Claude connected the notification must say so (no_claude_send)"
)
harness.expect(not was_notified("cannot type into its prompt"), "the retired outside-Neovim warning still fired")

-- ---------------------------------- c-9: git sees .gitignore, not the inbox ---

---@return string[]
local function git_status()
  local result = harness.run({ "git", "-C", serving, "status", "--porcelain", "--untracked-files=all" })
  harness.expect_eq(result.code, 0, "git status failed: " .. tostring(result.stderr))
  return vim.split(result.stdout, "\n", { trimempty = true })
end

local status_lines = git_status()
local lists_gitignore = false
for _, line in ipairs(status_lines) do
  harness.expect(
    not line:find(inbox.DIR, 1, true),
    "git status lists an inbox path: %s\n(all: %s)",
    line,
    table.concat(status_lines, " | ")
  )
  if line:match("%.gitignore$") then
    lists_gitignore = true
  end
end
harness.expect(lists_gitignore, "git status does not list the new .gitignore: %s", table.concat(status_lines, " | "))

-- A second send: one more message, still exactly one entry line.
vim.api.nvim_cmd({ cmd = "CodriverSendText", args = { "second message" } }, {})
harness.expect_eq(#inbox.pending(DIR), 2, "the second send must queue a second message")

local entries = 0
for _, line in ipairs(vim.split(read_bytes(GITIGNORE) or "", "\n", { plain = true })) do
  if line == ".codriver_messages/" then
    entries = entries + 1
  end
end
harness.expect_eq(entries, 1, "lines ignoring the inbox in .gitignore after two sends")
for _, line in ipairs(git_status()) do
  harness.expect(not line:find(inbox.DIR, 1, true), "after a second send git status lists an inbox path: %s", line)
end

-- -------------------- c-9: appending to an existing .gitignore, on disk ---
-- The create path above never reads, temp-writes, chmods or renames; this
-- runs that path through the real vim.uv fs. CRLF with no trailing newline:
-- the entry must keep the file's own line ending and leave every byte before
-- it alone. 0666: the temp is created through the umask (0644 under 022), so
-- only the explicit chmod carries the file's own mode across the rename.

---@param path string
---@return integer
local function perm_bits(path)
  local st = vim.uv.fs_stat(path)
  harness.expect(st ~= nil, "cannot stat %s", path)
  return bit.band(st.mode, 511)
end

local EXISTING = "node_modules/\r\n*.log"
do
  -- Raw bytes: harness.write goes through writefile(), which would add the
  -- trailing newline this case is about.
  local f = assert(io.open(GITIGNORE, "wb"))
  f:write(EXISTING)
  f:close()
end
harness.expect_eq(read_bytes(GITIGNORE), EXISTING, "the seeded .gitignore's bytes")
harness.expect(vim.uv.fs_chmod(GITIGNORE, tonumber("666", 8)), "cannot chmod %s", GITIGNORE)

local before_append = #inbox.pending(DIR)
vim.api.nvim_cmd({ cmd = "CodriverSendText", args = { "after an existing .gitignore" } }, {})
harness.expect_eq(#inbox.pending(DIR), before_append + 1, "a send with an existing .gitignore must still queue")
harness.expect_eq(
  read_bytes(GITIGNORE),
  EXISTING .. "\r\n.codriver_messages/\r\n",
  "the existing .gitignore after the entry is appended"
)
harness.expect_eq(perm_bits(GITIGNORE), tonumber("666", 8), "the appended .gitignore's mode")
for _, line in ipairs(git_status()) do
  harness.expect(not line:find(inbox.DIR, 1, true), "after an append git status lists an inbox path: %s", line)
end

vim.api.nvim_cmd({ cmd = "CodriverSendText", args = { "and once more" } }, {})
harness.expect_eq(
  read_bytes(GITIGNORE),
  EXISTING .. "\r\n.codriver_messages/\r\n",
  "a later send must leave the appended .gitignore unchanged"
)

-- ------------------------------------------------- c-14: `!` is a draft ---

vim.api.nvim_cmd({ cmd = "CodriverSendText", args = { "just a draft" }, bang = true }, {})
local drafts = {}
for _, name in ipairs(inbox.pending(DIR)) do
  if name:match("%.draft%.md$") then
    table.insert(drafts, name)
  end
end
harness.expect_eq(#drafts, 1, ":CodriverSendText! must queue exactly one *.draft.md")
harness.expect_eq(read_bytes(DIR .. "/" .. drafts[1]), "just a draft", "the draft's bytes")

-- Start the review scenarios from an empty inbox.
vim.fn.delete(DIR, "rf")

-- -------------------------------- c-2: an unwritable inbox loses no change ---

local target = serving .. "/review_target.lua"
vim.cmd("edit " .. vim.fn.fnameescape(target))
local bufnr = vim.api.nvim_get_current_buf()

---@param what string
---@param pred fun(): boolean
local function wait_for(what, pred)
  harness.expect(vim.wait(5000, pred, 20), "timed out waiting for %s", what)
end

-- The first save only sets the baseline.
vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "one", "two", "three" })
vim.cmd("write")
wait_for("the baseline snapshot", function()
  return snapshot.get(bufnr) ~= nil
end)
local baseline = vim.deepcopy(snapshot.get(bufnr))

-- A regular file squats the inbox's name: no message can be written.
harness.write(DIR, "not a folder")
local failures_before = #notified
vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "TWO FIRST CHANGE" })
vim.cmd("write")
wait_for("the failed queue's error", function()
  for i = failures_before + 1, #notified do
    if notified[i].level == vim.log.levels.ERROR and notified[i].msg:find("could not queue", 1, true) then
      return true
    end
  end
  return false
end)
harness.expect(vim.deep_equal(snapshot.get(bufnr), baseline), "a failed queue advanced the review snapshot (c-2)")

-- Fixed: the next save's queued prompt carries both changes.
vim.fn.delete(DIR)
vim.api.nvim_buf_set_lines(bufnr, 2, 3, false, { "THREE SECOND CHANGE" })
vim.cmd("write")
wait_for("the review prompt to be queued", function()
  return #inbox.pending(DIR) == 1
end)
local queued = inbox.pending(DIR)[1]
local prompt = read_bytes(DIR .. "/" .. queued) or ""
-- The prompt names the changed range. Line 2 is the change the failed queue
-- dropped; had the snapshot advanced, the range would be line 3 alone.
harness.expect_match(prompt, "at line 2%-3%.", "the queued review prompt after the fix must still cover line 2 (c-2)")
harness.expect_contains(prompt, "REVIEW ", "the queued review prompt")
harness.expect(
  vim.deep_equal(snapshot.get(bufnr), vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)),
  "a queued review must advance the snapshot to what it reviewed"
)

-- ------------------------ c-2 end to end: the answer renders via Stop hook ---

local record = state.read(state.path())
harness.expect(record ~= nil, "no live state record at %s", state.path())
harness.expect_eq(record.role, "navigator", "the live record's role")
harness.expect_eq(record.review_on_save, true, "the live record's review_on_save")

local reply_path = DIR .. "/" .. inbox.REPLIES .. "/" .. inbox.reply_name(queued)
local watch = inbox.watch_command(serving)

---@param blocks table[]
---@return string
local function assistant(blocks)
  return vim.json.encode({ type = "assistant", message = { role = "assistant", content = blocks } })
end

local transcript = vim.fn.tempname() .. "-inbox-transcript.jsonl"
vim.fn.writefile({
  vim.json.encode({ type = "user", message = { role = "user", content = "watch output: " .. queued } }),
  assistant({
    { type = "tool_use", id = "t1", name = "Read", input = { file_path = DIR .. "/" .. queued } },
  }),
  assistant({
    { type = "tool_use", id = "t2", name = "Write", input = { file_path = reply_path, content = "renamed it" } },
  }),
  assistant({
    { type = "tool_use", id = "t3", name = "Bash", input = { command = "rm " .. DIR .. "/" .. queued } },
  }),
  assistant({
    { type = "tool_use", id = "t4", name = "Bash", input = { command = watch, run_in_background = true } },
  }),
  assistant({
    { type = "text", text = ("Reviewed.\nREVIEW %s:2: consider renaming\n"):format(vim.api.nvim_buf_get_name(bufnr)) },
  }),
}, transcript)

-- Spawned async, not with :wait(): the hook RPCs back into this process,
-- which never accepts that connection while blocked (review_hook_check.lua).
local done = false
vim.system({ "nvim", "--clean", "-l", harness.repo_root .. "/scripts/codriver-review-hook.lua" }, {
  text = true,
  env = { CODRIVER_STATE_FILE = state.path(), CODRIVER_NVIM_ADDRESS = vim.v.servername },
  stdin = vim.json.encode({ transcript_path = transcript }),
}, function()
  done = true
end)

local ns = vim.api.nvim_create_namespace("codriver.review")
wait_for("the review hook to render the inbox-queued review", function()
  return done and #vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}) >= 1
end)
local marks = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})
harness.expect_eq(#marks, 1, "extmarks rendered from the inbox-queued review")
harness.expect_eq(marks[1][2], 1, "the rendered comment's row (line 2)")

local stopped, stop_err = pcall(vim.cmd, "CodriverStop")
harness.expect(stopped, "CodriverStop threw: %s", tostring(stop_err))

harness.ok(
  "an outside-Neovim send queues the exact bytes (drafts with `!`), git never sees the inbox, a failed queue "
    .. "keeps the change for the next review, and an inbox-queued review renders through the Stop hook"
)
