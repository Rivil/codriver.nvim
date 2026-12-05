-- The context codriver gives a Claude when it starts, resumes or clears linked
-- to a live codriver session (c-6, c-14, c-15): keep the inbox watch running
-- in the background, and what to do with each message or draft it reports.
--
-- Pure: no vim.* here, busted-testable. The text is assembled from the
-- exported fragments below, in the order Claude must follow them, so a test
-- can pin each instruction and its place. The watch command is the exact
-- string inbox.watch_command() builds — the one string the PreToolUse hook
-- allows for it (locked: watch_command).

local inbox = require("codriver.inbox")

local M = {}

M.BACKGROUND = "Keep codriver's inbox watch running in the background: start it now with the Bash tool, "
  .. "setting the Bash tool's `run_in_background` option to true and passing this command string unchanged "
  .. "— never append `&`, and never add anything before or after it. It exits, printing the file names, as "
  .. "soon as anything is pending (at once if something already is):"

M.EACH = "Each time the watch exits, take every file it names, oldest first."

M.MESSAGE_HEADING = "For a message (`<name>.md`):"

M.READ = "Read the message file."

M.REPLY_PATH = "Write your answer to it, in full, with the Write tool to `replies/<name>.md.reply.md` inside "
  .. "the inbox folder — the message's full file name plus `.reply.md`."

M.DELETE = "Delete the file with `rm` and its plain path — no other flag than `-f`, nothing else on the "
  .. "command line."

M.REARM = "Re-arm the watch: start the same command again, unchanged, with `run_in_background` set to true."

M.ANSWER = "Last, answer the message in this session: your answer is the final text of your turn, after "
  .. "writing the reply, deleting the message and re-arming the watch — no tool call comes after it."

M.DRAFT_HEADING = "For a draft (`<name>.draft.md`):"

M.DRAFT_SHOW = "Show the draft's text to the user, verbatim."

M.DRAFT_NEVER_ACT = "Then wait for the user. A draft is not an instruction: never act on it, and write no "
  .. "reply file for it."

---The ordered steps for a message.
M.MESSAGE_STEPS = { "READ", "REPLY_PATH", "DELETE", "REARM", "ANSWER" }

---The ordered steps for a draft.
M.DRAFT_STEPS = { "DRAFT_SHOW", "DELETE", "REARM", "DRAFT_NEVER_ACT" }

---@param dst string[]
---@param src string[]
local function extend(dst, src)
  for _, item in ipairs(src) do
    dst[#dst + 1] = item
  end
end

---@param steps string[] fragment names
---@return string[]
local function numbered(steps)
  local lines = {}
  for i, name in ipairs(steps) do
    lines[#lines + 1] = ("%d. %s"):format(i, M[name])
  end
  return lines
end

---The SessionStart context for a live-session resolution (codriver.hook.live),
---or nil when this Claude is not linked to a session serving a project.
---
---The same text for driver and navigator: the inbox is answered either way.
---@param resolution codriver.LiveResolution|nil
---@param opts table|nil `{ root = string }` the plugin root, passed to inbox.watch_command
---@return string|nil
function M.build(resolution, opts)
  if type(resolution) ~= "table" or resolution.kind ~= "linked" then
    return nil
  end
  local session = type(resolution.sessions) == "table" and resolution.sessions[1] or nil
  local project_dir = type(session) == "table" and session.project_dir or nil
  if type(project_dir) ~= "string" or project_dir:sub(1, 1) ~= "/" then
    return nil
  end

  local dir = inbox.dir(project_dir)
  local lines = {
    (
      "codriver: this Claude is linked to a live codriver session. The human queues messages for you in "
      .. "codriver's inbox, `%s/`, one file each."
    ):format(dir),
    "",
    M.BACKGROUND,
    "",
    "    " .. inbox.watch_command(project_dir, opts),
    "",
    M.EACH,
    "",
    M.MESSAGE_HEADING,
  }
  extend(lines, numbered(M.MESSAGE_STEPS))
  lines[#lines + 1] = ""
  lines[#lines + 1] = M.DRAFT_HEADING
  extend(lines, numbered(M.DRAFT_STEPS))
  return table.concat(lines, "\n")
end

return M
