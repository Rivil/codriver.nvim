-- The UserPromptSubmit hook through its real process boundary — run under real
-- Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/prompt_hook_check.lua
--
-- Drives scripts/codriver-prompt-hook.lua as a subprocess, the way Claude Code
-- runs it, against session records in the sandboxed state dir. The live
-- session is this check's own Neovim, answering on v:servername. The hook must
-- print exactly one UserPromptSubmit document inside a live session (c-4),
-- nothing at all outside one (c-7), and always exit 0: exit 2 would block the
-- user's prompt.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local decision = require("codriver.hook.decision")
local live = require("codriver.hook.live")
local prompt_context = require("codriver.hook.prompt_context")
local state = require("codriver.hook.state")

local ROOT = harness.sandbox_root
local TEST_COMMAND = "mise run test"
local ADDRESS = vim.v.servername
harness.expect(type(ADDRESS) == "string" and ADDRESS ~= "", "this headless check has no servername")

local P = ROOT .. "/work/app"
local OUTSIDE = ROOT .. "/elsewhere"
vim.fn.mkdir(P, "p")
vim.fn.mkdir(OUTSIDE, "p")

---@param cwd string
---@return table
local function payload(cwd)
  return {
    hook_event_name = "UserPromptSubmit",
    session_id = "s1",
    prompt = "what next?",
    cwd = cwd,
    transcript_path = ROOT .. "/claude/projects/app/s1.jsonl",
  }
end

---@param role string
local function publish(role)
  state.set_serving(P)
  state.publish({ role = role, test_command = TEST_COMMAND, address = ADDRESS })
end
publish("navigator")

local LINKED_ENV = { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P }

---A run that adds nothing: empty stdout, exit 0, and never a blocking shape.
---@param result { code: integer, stdout: string }
---@param what string
local function expect_silent(result, what)
  harness.expect_eq(result.code, 0, what .. ": exit code")
  harness.expect_eq(result.stdout, "", what .. ": stdout")
end

---@param result { code: integer, stdout: string }
---@param what string
---@return string additionalContext
local function expect_context(result, what)
  harness.expect_eq(result.code, 0, what .. ": exit code")
  local ok, doc = pcall(vim.json.decode, result.stdout)
  harness.expect(ok and type(doc) == "table", "%s: stdout is not one JSON document: %q", what, result.stdout)
  local out = doc.hookSpecificOutput
  harness.expect(type(out) == "table", "%s: no hookSpecificOutput in %q", what, result.stdout)
  harness.expect_eq(out.hookEventName, "UserPromptSubmit", what .. ": hookEventName")
  harness.expect(
    type(out.additionalContext) == "string" and out.additionalContext ~= "",
    "%s: no additionalContext",
    what
  )
  harness.expect_not_contains(result.stdout, '"decision"', what .. ": stdout")
  return out.additionalContext
end

---A pid with no process behind it, proven rather than assumed.
---@return integer
local function dead_pid()
  for candidate = 999999, 900000, -1 do
    if not pcall(vim.uv.kill, candidate, 0) or vim.uv.kill(candidate, 0) ~= 0 then
      return candidate
    end
  end
  harness.fail("could not find a dead pid")
  return 0
end

-- ---------------------------------------------------------------------------
-- 1. Linked: one document naming the role (c-4)
-- ---------------------------------------------------------------------------

local nav = expect_context(harness.run_prompt_hook(payload(P), LINKED_ENV), "linked navigator")
harness.expect_contains(nav, "navigator", "linked navigator context")
harness.expect_contains(nav, prompt_context.WRITES_HEADING, "linked navigator context")
harness.expect_not_contains(nav, ":CodriverStart", "linked navigator context")

publish("driver")
local drv = expect_context(harness.run_prompt_hook(payload(P), LINKED_ENV), "linked driver")
harness.expect_eq(drv, prompt_context.DRIVER_TEXT, "linked driver context")
publish("navigator")

-- ---------------------------------------------------------------------------
-- 2. c-7: nothing live governs this Claude — nothing is added
-- ---------------------------------------------------------------------------

local DEAD = dead_pid()
local missing_record = ROOT .. "/stale/" .. DEAD .. ".json"
expect_silent(
  harness.run_prompt_hook(payload(OUTSIDE), { CODRIVER_STATE_FILE = missing_record, CLAUDE_PROJECT_DIR = OUTSIDE }),
  "a state file that does not exist"
)

expect_silent(
  harness.run_prompt_hook(payload(OUTSIDE), { CLAUDE_PROJECT_DIR = OUTSIDE }),
  "no CODRIVER_STATE_FILE and no session containing the project"
)

local dead_record = ROOT .. "/stale/" .. DEAD .. ".json"
harness.write(
  dead_record,
  vim.json.encode({ schema = state.SCHEMA, pid = DEAD, role = "navigator", address = ADDRESS, project_dir = OUTSIDE })
)
expect_silent(
  harness.run_prompt_hook(payload(OUTSIDE), { CODRIVER_STATE_FILE = dead_record, CLAUDE_PROJECT_DIR = OUTSIDE }),
  "a dead-pid record"
)

expect_silent(harness.run_prompt_hook("{ not json", LINKED_ENV), "unparsable stdin inside a live session")
expect_silent(harness.run_prompt_hook("", LINKED_ENV), "empty stdin inside a live session")

-- ---------------------------------------------------------------------------
-- 3. Internal failures exit 0 and never block the prompt
-- ---------------------------------------------------------------------------

local LOCKED_HOME = ROOT .. "/locked-state"
vim.fn.mkdir(LOCKED_HOME .. "/codriver", "p")
vim.uv.fs_chmod(LOCKED_HOME .. "/codriver", tonumber("000", 8))
local locked = harness.run_prompt_hook(payload(P), { CLAUDE_PROJECT_DIR = P, XDG_STATE_HOME = LOCKED_HOME })
vim.uv.fs_chmod(LOCKED_HOME .. "/codriver", tonumber("700", 8))
expect_silent(locked, "a mode-000 state dir")
harness.expect_not_contains(locked.stdout, "block", "a mode-000 state dir: stdout")

-- A record that makes build() raise: bash_allow must be a table, and the
-- shell allowlist indexes it. Proven to raise in-process first, so the silent
-- run below is the hook catching it, not a record that never reached build().
local corrupt = vim.json.encode({
  schema = state.SCHEMA,
  pid = vim.uv.os_getpid(),
  role = "navigator",
  bash_allow = 5,
  address = ADDRESS,
  project_dir = P,
})
vim.fn.writefile({ corrupt }, state.path())
local raised = not pcall(prompt_context.build, live.resolve(LINKED_ENV, payload(P)))
harness.expect(raised, "the corrupt record was meant to make build() raise, and did not")
local corrupt_result = harness.run_prompt_hook(payload(P), LINKED_ENV)
expect_silent(corrupt_result, "build() raising on a corrupt record")
harness.expect(corrupt_result.code ~= 2, "a raising build() must never exit 2 (that blocks the prompt)")
harness.expect_not_contains(corrupt_result.stdout, "block", "a raising build(): stdout")
publish("navigator")

-- ---------------------------------------------------------------------------
-- 4. Unlinked: held to the matched session's role, told how to link
-- ---------------------------------------------------------------------------

local unlinked = expect_context(harness.run_prompt_hook(payload(P), { CLAUDE_PROJECT_DIR = P }), "unlinked")
harness.expect_contains(unlinked, "navigator", "unlinked context")
harness.expect_contains(unlinked, ":CodriverStart", "unlinked context")
harness.expect_contains(unlinked, decision.UNLINKED_NOTE, "unlinked context")

-- ---------------------------------------------------------------------------
-- 5. c-7/c-11: a linked Claude hears about pending messages, and only those
-- ---------------------------------------------------------------------------

local inbox = require("codriver.inbox")
local INBOX = inbox.dir(P)

local empty_dir = expect_context(harness.run_prompt_hook(payload(P), LINKED_ENV), "linked, no inbox folder")
harness.expect_not_contains(empty_dir, "unanswered", "linked context with no inbox folder")

vim.fn.mkdir(INBOX .. "/replies", "p")
local empty = expect_context(harness.run_prompt_hook(payload(P), LINKED_ENV), "linked, empty inbox")
harness.expect_not_contains(empty, "unanswered", "linked context with an empty inbox")
harness.expect_eq(empty, empty_dir, "an empty inbox folder must change nothing")

local MESSAGE = "20261204T101500-0001.md"
harness.write(INBOX .. "/" .. MESSAGE, "a message")
harness.write(INBOX .. "/.20261204T101500-0002.md-1-1.tmp", "half written")
harness.write(INBOX .. "/.20261204T101500-0002.lock", "")
harness.write(INBOX .. "/replies/" .. inbox.reply_name("20261204T101400-0001.md"), "an answer")
local pending = expect_context(harness.run_prompt_hook(payload(P), LINKED_ENV), "linked, one pending")
harness.expect_contains(pending, "1 unanswered message in", "linked context with one pending message (c-7)")
harness.expect_contains(pending, "`" .. MESSAGE .. "`", "linked context with one pending message")
harness.expect_not_contains(pending, "0002", "a temp or lock counted as pending (c-11)")
harness.expect_not_contains(pending, "reply.md`", "a reply counted as pending (c-11)")

-- An inbox that cannot be listed is named, with the reason, never passed off
-- as an empty one — and the role context still arrives.
harness.expect(vim.uv.fs_chmod(INBOX, 0), "cannot chmod %s", INBOX)
local unreadable_result = harness.run_prompt_hook(payload(P), LINKED_ENV)
harness.expect(vim.uv.fs_chmod(INBOX, tonumber("755", 8)), "cannot restore the mode of %s", INBOX)
local unreadable = expect_context(unreadable_result, "linked, unreadable inbox")
harness.expect_contains(unreadable, "could not read codriver's inbox", "linked context with an unreadable inbox")
harness.expect_match(unreadable, "permission denied", "the unreadable inbox's reason")
harness.expect_contains(unreadable, "navigator", "linked context with an unreadable inbox keeps the role")
harness.expect_not_contains(unreadable, "unanswered", "an unreadable inbox listed as pending")

state.clear()

harness.ok(
  "the prompt hook prints one UserPromptSubmit document naming the role in a linked session (navigator and "
    .. "driver), nothing for a missing record, no env, a dead pid or unparsable stdin, exits 0 without blocking on "
    .. "an unlistable state dir and a raising build(), and gives an unlinked Claude the navigator context with the "
    .. ":CodriverStart note"
)
