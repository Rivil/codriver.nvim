-- codriver's Claude Code SessionStart hook. Registered by
-- codriver.hook.claude_settings.install() as:
--
--   nvim --clean -l scripts/codriver-session-hook.lua
--
-- Tells a Claude that starts, resumes or clears linked to a live codriver
-- session to keep the inbox watch running in the background and how to answer
-- each message and draft it reports (c-6, c-14, c-15). The text is built by
-- codriver.hook.session_context.
--
-- Mirrors scripts/codriver-prompt-hook.lua: on exit 0, a JSON document's
-- hookSpecificOutput.additionalContext is added to the session's context, and
-- empty stdout adds nothing. This script always exits 0 and fails open: no
-- live session, unparsable stdin or any internal error prints nothing.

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
  local text = require("codriver.hook.session_context").build(resolution)
  if type(text) ~= "string" or text == "" then
    return nil
  end

  return vim.json.encode({
    hookSpecificOutput = {
      hookEventName = "SessionStart",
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
