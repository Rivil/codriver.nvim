-- Merge codriver's PreToolUse hook into a Claude settings file — the atomic
-- read-merge-write half of claude_settings.lua that needs real filesystem
-- primitives. The pure merge()/encode() transforms are covered by
-- tests/codriver/hook_claude_settings_spec.lua under busted; this check is
-- only about install()'s I/O contract.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local claude_settings = require("codriver.hook.claude_settings")

local COMMAND = "nvim --clean -l /plugin/root/scripts/codriver-hook.lua"

-- 1. install() creates the file, registering the wildcard matcher and command.
local settings_path = harness.sandbox_root .. "/project/.claude/settings.local.json"
claude_settings.install(settings_path, COMMAND)

harness.expect_eq(vim.fn.filereadable(settings_path), 1, "install() must create the settings file")
local doc = vim.json.decode(table.concat(vim.fn.readfile(settings_path), "\n"))
harness.expect_eq(doc.hooks.PreToolUse[1].matcher, "*", "the registered matcher must be the literal wildcard")
harness.expect_eq(
  doc.hooks.PreToolUse[1].hooks[1].command,
  COMMAND,
  "the registered command must be the one install() was given"
)

-- 2. install() is atomic: a rename that cannot land must leave the original
-- truncated or gone neither — the file before and after must be byte-identical.
local before = table.concat(vim.fn.readfile(settings_path), "\n")
local real_rename = vim.uv.fs_rename
vim.uv.fs_rename = function()
  return nil, "EACCES: permission denied"
end
local rename_ok = pcall(claude_settings.install, settings_path, "a completely different command")
vim.uv.fs_rename = real_rename

harness.expect(rename_ok == false, "install() must raise when the rename cannot land, not continue silently")
local after = table.concat(vim.fn.readfile(settings_path), "\n")
harness.expect_eq(after, before, "a failed rename must leave the original settings file untouched")

-- 3. Malformed existing JSON is refused, not silently overwritten — the user's
-- hand-written allow list would otherwise be destroyed.
local malformed_path = harness.sandbox_root .. "/malformed/settings.local.json"
harness.write(malformed_path, "{ not actually json")

local install_ok, install_err = pcall(claude_settings.install, malformed_path, COMMAND)
harness.expect(install_ok == false, "install() must refuse a malformed existing settings file rather than overwrite it")
harness.expect(
  type(install_err) == "string" and install_err:find(malformed_path, 1, true) ~= nil,
  "the refusal must name the offending path — got %s",
  vim.inspect(install_err)
)
local untouched = table.concat(vim.fn.readfile(malformed_path), "\n")
harness.expect_eq(untouched, "{ not actually json", "a refused install() must leave the malformed file byte-identical")

-- 4. install() never drifts outside the path it was given. Every headless check
-- runs with cwd at the repo root, so a drifting path would arm enforcement
-- against the developer's own session.
local real_settings = harness.repo_root .. "/.claude/settings.local.json"
local function snapshot()
  if vim.fn.filereadable(real_settings) == 1 then
    return table.concat(vim.fn.readfile(real_settings), "\n")
  end
  return nil
end

local real_before = snapshot()
claude_settings.install(harness.sandbox_root .. "/another-project/.claude/settings.local.json", COMMAND)
local real_after = snapshot()

harness.expect_eq(
  real_after,
  real_before,
  "install() must never write under this repository's own .claude/ regardless of the target path it was given"
)

-- 5. A separate install() call for the Stop hook registers hooks.Stop
-- without clobbering the hooks.PreToolUse entry a prior install() wrote.
local stop_path = harness.sandbox_root .. "/stop-project/.claude/settings.local.json"
local STOP_COMMAND = "nvim --clean -l /plugin/root/scripts/codriver-review-hook.lua"

claude_settings.install(stop_path, COMMAND)
claude_settings.install(stop_path, STOP_COMMAND, "Stop")

local stop_doc = vim.json.decode(table.concat(vim.fn.readfile(stop_path), "\n"))
harness.expect_eq(
  stop_doc.hooks.PreToolUse[1].hooks[1].command,
  COMMAND,
  "the PreToolUse entry from the first install() must survive a later Stop install()"
)
harness.expect_eq(
  stop_doc.hooks.Stop[1].hooks[1].command,
  STOP_COMMAND,
  "the Stop entry must register the command the second install() was given"
)

-- 6. The SessionStart hook, armed by the real session (c-5, c-6, c-15): arm()
-- twice registers it once, the script it names exists, its matcher admits
-- startup, resume and clear — and every instruction its emitted text gives a
-- navigator is one the PreToolUse decision allows.
local decision = require("codriver.hook.decision")
local live = require("codriver.hook.live")
local session = require("codriver.session")
local state = require("codriver.hook.state")

---A terminal provider that puts nothing on screen.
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

local ARMED = harness.sandbox_root .. "/armed-project"
vim.fn.mkdir(ARMED, "p")
vim.fn.chdir(ARMED)
require("codriver").setup({ claudecode = { terminal = { provider = provider } } })
local first = session.ensure_server()
harness.expect(first.error == nil, "ensure_server failed: %s", tostring(first.error))
session.ensure_server() -- arm() again, on an already-running session
local P = vim.fn.getcwd()

local armed = vim.json.decode(table.concat(vim.fn.readfile(P .. "/.claude/settings.local.json"), "\n"))
local session_entries = {}
for _, entry in ipairs(armed.hooks.SessionStart or {}) do
  if entry.hooks[1].command:find("codriver%-session%-hook%.lua") then
    table.insert(session_entries, entry)
  end
end
harness.expect_eq(#session_entries, 1, "codriver SessionStart entries after arming twice")
local registered = session_entries[1].hooks[1].command
local script = registered:match("^nvim %-%-clean %-l (.+)$")
harness.expect(script ~= nil, "the SessionStart command is not the `nvim --clean -l` shape: %s", registered)
harness.expect_eq(vim.fn.filereadable(script), 1, "the registered SessionStart script exists on disk: " .. script)
for _, source in ipairs({ "startup", "resume", "clear" }) do
  harness.expect(
    vim.list_contains(vim.split(session_entries[1].matcher, "|", { plain = true }), source),
    "the SessionStart matcher %q does not admit %s",
    session_entries[1].matcher,
    source
  )
end
for _, event in ipairs({ "PreToolUse", "Stop", "UserPromptSubmit" }) do
  harness.expect_eq(#(armed.hooks[event] or {}), 1, "codriver entries under " .. event)
end

-- Run exactly the registered command, as Claude Code would.
local ENV = { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P }
local start_payload = {
  hook_event_name = "SessionStart",
  session_id = "s1",
  source = "startup",
  cwd = P,
  transcript_path = harness.sandbox_root .. "/claude/projects/armed/s1.jsonl",
}
local done, ran = false, nil
vim.system({ "sh", "-c", registered }, { text = true, env = ENV, stdin = vim.json.encode(start_payload) }, function(r)
  ran = r
  done = true
end)
vim.wait(15000, function()
  return done
end, 20)
harness.expect(done, "the registered SessionStart command did not finish")
harness.expect_eq(ran.code, 0, "the registered SessionStart command's exit code")
local ok_doc, doc_out = pcall(vim.json.decode, ran.stdout)
harness.expect(ok_doc and type(doc_out) == "table", "the SessionStart hook printed no document: %q", ran.stdout)
local text = doc_out.hookSpecificOutput.additionalContext

-- What the text tells Claude to run and write, read back out of the text.
local watch
for line in (text .. "\n"):gmatch("(.-)\n") do
  if line:match("^    nvim ") then
    watch = vim.trim(line)
  end
end
local folder = text:match("inbox, `(.-)/`")
local reply_form = text:match("`(replies/<name>%.md%.reply%.md)`")
harness.expect(watch ~= nil and folder ~= nil and reply_form ~= nil, "could not read the instructions back: %s", text)
local NAME = "20261204T101500-0001"
local reply_path = folder .. "/" .. reply_form:gsub("<name>", NAME)
local rm_command = "rm " .. folder .. "/" .. NAME .. ".md"

local resolution = live.resolve(ENV, start_payload)
harness.expect_eq(resolution.kind, "linked", "the cross-check's resolution")
harness.expect_eq(resolution.sessions[1].role, "navigator", "the cross-check's role")
---@param payload table
---@return string
local function verdict(payload)
  return decision.decide(payload, resolution.sessions[1], resolution.ctx).permission
end
harness.expect_eq(verdict({ tool = "Bash", tool_input = { command = watch } }), "allow", "the watch command, as named")
harness.expect_eq(
  verdict({ tool = "Write", tool_input = { file_path = reply_path, content = "x" } }),
  "allow",
  "the reply Write, as named: " .. reply_path
)
harness.expect_eq(
  verdict({ tool = "Bash", tool_input = { command = rm_command } }),
  "allow",
  "the message rm: " .. rm_command
)
harness.expect_eq(
  verdict({ tool = "Bash", tool_input = { command = watch .. " &" } }),
  "deny",
  "the watch command followed by ` &` must be refused"
)

session.stop()
vim.fn.chdir(harness.repo_root)

harness.ok(
  "install() atomically read-merge-writes the settings file, refuses a malformed existing file by name without "
    .. "touching it, never drifts outside the path it was given, and a later Stop-hook install() does not clobber "
    .. "an existing PreToolUse entry; arming twice registers one SessionStart hook whose matcher admits startup, "
    .. "resume and clear, and whose instructions the PreToolUse decision allows — and refuses `watch &`"
)
