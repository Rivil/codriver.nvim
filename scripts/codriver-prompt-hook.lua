-- codriver's Claude Code UserPromptSubmit hook. Registered by
-- codriver.hook.claude_settings.install() as:
--
--   nvim --clean -l scripts/codriver-prompt-hook.lua
--
-- Adds the current role — and, while navigator, what may be written and run —
-- to every prompt submitted in a live codriver session (c-4, c-5, c-10). The
-- role is read from the session record at the moment the prompt is submitted,
-- never cached, so the first prompt after :CodriverHandover or
-- :CodriverTakeback names the new role (c-6).
--
-- Contract with Claude Code: on exit 0, a JSON document's
-- hookSpecificOutput.additionalContext is added to the prompt's context; empty
-- stdout adds nothing. Exit 2 would BLOCK the prompt, so this script always
-- exits 0 and fails open: no live session, unparsable stdin or any internal
-- error prints nothing and the prompt passes through unchanged (c-7).
-- Enforcement is the PreToolUse hook's job, not this one's.
--
-- It never notifies the editor about an unlinked Claude: that detection
-- belongs to the PreToolUse hook, on the Claude's actual tool calls.

local ok, document = pcall(function()
  local script = vim.fn.resolve(debug.getinfo(1, "S").source:sub(2))
  local plugin_root = vim.fn.fnamemodify(script, ":p:h:h")
  package.path = plugin_root .. "/lua/?.lua;" .. plugin_root .. "/lua/?/init.lua;" .. package.path

  local payload = vim.json.decode(io.read("*a") or "")
  if type(payload) ~= "table" then
    return nil
  end

  local resolution = require("codriver.hook.live").resolve({
    CODRIVER_STATE_FILE = os.getenv("CODRIVER_STATE_FILE"),
    CLAUDE_PROJECT_DIR = os.getenv("CLAUDE_PROJECT_DIR"),
  }, payload)
  -- A linked Claude also hears which inbox messages are still unanswered
  -- (c-7). Listed lazily and inside build()'s own guard: an inbox that cannot
  -- be read never costs Claude its role context. pending()'s reason is passed
  -- on, not dropped, so an unreadable inbox is named rather than silent.
  local function pending()
    local session = resolution.kind == "linked" and resolution.sessions[1] or nil
    local project_dir = type(session) == "table" and session.project_dir or nil
    if type(project_dir) ~= "string" or project_dir:sub(1, 1) ~= "/" then
      return {}
    end
    local inbox = require("codriver.inbox")
    return inbox.pending(inbox.dir(project_dir))
  end
  local text = require("codriver.hook.prompt_context").build(resolution, nil, { pending = pending })
  if type(text) ~= "string" or text == "" then
    return nil
  end

  return vim.json.encode({
    hookSpecificOutput = {
      hookEventName = "UserPromptSubmit",
      additionalContext = text,
    },
  })
end)

-- Exactly one JSON document or nothing: the document is fully built before a
-- single byte is written.
if ok and type(document) == "string" then
  io.write(document)
end

os.exit(0, true)
