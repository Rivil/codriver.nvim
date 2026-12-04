-- The inbox's shell and write carve-out through the real PreToolUse hook —
-- run under real Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/enforcement_inbox_check.lua
--
-- c-3/c-4/c-5/c-15 end to end: scripts/codriver-hook.lua, resolving against
-- real on-disk symlinks, allows a plain message rm, a reply Write and the
-- exact watch command, and denies a Write or rm that goes through a symlink
-- inside the inbox. Every allowed command is then actually carried out, so
-- "the outside target is byte-identical afterwards" is measured, not assumed.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local inbox = require("codriver.inbox")
local state = require("codriver.hook.state")

local STATE_HOME = harness.sandbox_root .. "/state"
vim.fn.mkdir(STATE_HOME, "p", tonumber("700", 8))
vim.env.XDG_STATE_HOME = STATE_HOME

local PROJECT = harness.sandbox_root .. "/project"
local OUTSIDE = harness.sandbox_root .. "/outside"
local DIR = inbox.dir(PROJECT)
vim.fn.mkdir(DIR .. "/replies", "p")
vim.fn.mkdir(OUTSIDE, "p")

local SECRET = OUTSIDE .. "/secret.txt"
local SECRET_TEXT = "outside the inbox"
harness.write(SECRET, SECRET_TEXT)

---@param path string
---@return string|nil
local function bytes(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end
local SECRET_BYTES = bytes(SECRET)
local MESSAGE = DIR .. "/20261204T101500-0001.md"
harness.write(MESSAGE, "a message")

local uv = vim.uv
harness.expect(uv.fs_symlink(OUTSIDE, DIR .. "/link"), "could not create the directory symlink")
harness.expect(uv.fs_symlink(SECRET, DIR .. "/secret.md"), "could not create the file symlink")

-- A live navigator record serving PROJECT: project_dir is what keys the inbox.
vim.fn.delete(state.path())
state.publish({ role = "navigator" })
state.set_serving(PROJECT)
local ENV = { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = PROJECT }

---@param tool string
---@param tool_input table
---@return "allow"|"deny"
local function decide(tool, tool_input)
  local result = harness.run_hook({
    hook_event_name = "PreToolUse",
    cwd = PROJECT,
    tool_name = tool,
    tool_input = tool_input,
  }, ENV)
  harness.expect_eq(result.code, 0, ("the hook must exit 0 for %s %s"):format(tool, vim.inspect(tool_input)))
  if result.stdout == "" then
    return "allow"
  end
  local ok, decoded = pcall(vim.json.decode, result.stdout)
  harness.expect(ok and type(decoded) == "table", "unparsable hook output: %s", result.stdout)
  local verdict = (decoded.hookSpecificOutput or {}).permissionDecision
  harness.expect(verdict == "allow" or verdict == "deny", "no permission decision in: %s", result.stdout)
  return verdict
end

---Decide a Bash command and, when allowed, run it in PROJECT as Claude would.
---@param command string
---@return "allow"|"deny"
local function bash(command)
  local verdict = decide("Bash", { command = command })
  if verdict == "allow" then
    harness.run({ "sh", "-c", command }, { cwd = PROJECT })
  end
  return verdict
end

---Decide a Write and, when allowed, carry it out.
---@param path string
---@param content string
---@return "allow"|"deny"
local function write(path, content)
  local verdict = decide("Write", { file_path = path, content = content })
  if verdict == "allow" then
    local target = path:sub(1, 1) == "/" and path or (PROJECT .. "/" .. path)
    harness.write(target, content)
  end
  return verdict
end

local verdicts = {
  rm_through_dir_link = bash("rm .codriver_messages/link/secret.txt"),
  rm_file_link = bash("rm .codriver_messages/secret.md"),
  rm_dir_link_itself = bash("rm -f .codriver_messages/link"),
  write_through_dir_link = write(".codriver_messages/link/secret.txt", "overwritten"),
  write_file_link = write(DIR .. "/secret.md", "overwritten"),
  rm_message = bash("rm .codriver_messages/20261204T101500-0001.md"),
  write_reply = write(".codriver_messages/replies/20261204T101500-0001.md.reply.md", "the answer"),
  rm_folder = bash("rm -rf .codriver_messages"),
}
-- Decided only: running the watch would block until a message appears.
verdicts.watch = decide("Bash", { command = inbox.watch_command(PROJECT) })
verdicts.watch_bg = decide("Bash", { command = inbox.watch_command(PROJECT) .. " &" })

-- Gather the evidence first, then assert (harness rule: assertions exit).
local secret_after = bytes(SECRET)
local message_gone = vim.fn.filereadable(MESSAGE) == 0
local reply_there = vim.fn.filereadable(DIR .. "/replies/20261204T101500-0001.md.reply.md") == 1
local folder_there = vim.fn.isdirectory(DIR) == 1
local links_there = uv.fs_lstat(DIR .. "/link") ~= nil and uv.fs_lstat(DIR .. "/secret.md") ~= nil

for _, name in ipairs({
  "rm_through_dir_link",
  "rm_file_link",
  "rm_dir_link_itself",
  "write_through_dir_link",
  "write_file_link",
  "rm_folder",
  "watch_bg",
}) do
  harness.expect_eq(verdicts[name], "deny", name)
end
for _, name in ipairs({ "rm_message", "write_reply", "watch" }) do
  harness.expect_eq(verdicts[name], "allow", name)
end

harness.expect_eq(secret_after, SECRET_BYTES, "the file outside the inbox after every denied Write and rm (c-4)")
harness.expect(links_there, "a denied rm removed a symlink inside the inbox")
harness.expect(folder_there, "a denied rm -rf removed the inbox folder")
harness.expect(message_gone, "the allowed message rm did not remove the message")
harness.expect(reply_there, "the allowed reply Write did not land")

harness.ok(
  "through the real hook and real symlinks: a message rm, a reply Write and the exact watch command are allowed; "
    .. "a Write or rm through a symlink inside the inbox, rm -rf of the folder and a backgrounded watch are denied, "
    .. "and the outside target is byte-identical"
)
