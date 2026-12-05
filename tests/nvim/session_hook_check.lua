-- The SessionStart hook through its real process boundary — run under real
-- Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/session_hook_check.lua
--
-- Drives scripts/codriver-session-hook.lua as a subprocess, the way Claude
-- Code runs it, against a live session record serving a project. For each
-- session source Claude Code sends — startup, resume, clear — it must print
-- exactly one SessionStart document carrying the inbox instructions (c-6), and
-- nothing at all for garbage stdin or with no live session; always exit 0.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local inbox = require("codriver.inbox")
local session_context = require("codriver.hook.session_context")
local state = require("codriver.hook.state")

local ROOT = harness.sandbox_root
local ADDRESS = vim.v.servername
harness.expect(type(ADDRESS) == "string" and ADDRESS ~= "", "this headless check has no servername")

local P = ROOT .. "/work/app"
local OUTSIDE = ROOT .. "/elsewhere"
vim.fn.mkdir(P, "p")
vim.fn.mkdir(OUTSIDE, "p")

state.set_serving(P)
state.publish({ role = "navigator", address = ADDRESS })
local LINKED_ENV = { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P }

---@param input table|string the payload, or raw stdin bytes
---@param env table
---@return { code: integer, stdout: string, stderr: string }
local function run(input, env)
  return harness.run({ "nvim", "--clean", "-l", harness.repo_root .. "/scripts/codriver-session-hook.lua" }, {
    env = env,
    stdin = type(input) == "string" and input or vim.json.encode(input),
  })
end

---@param source string
---@param cwd string
---@return table
local function payload(source, cwd)
  return {
    hook_event_name = "SessionStart",
    session_id = "s1",
    source = source,
    cwd = cwd,
    transcript_path = ROOT .. "/claude/projects/app/s1.jsonl",
  }
end

---@param result { code: integer, stdout: string }
---@param what string
local function expect_silent(result, what)
  harness.expect_eq(result.code, 0, what .. ": exit code")
  harness.expect_eq(result.stdout, "", what .. ": stdout")
end

-- ------------------------------------- one document per source (c-6) ---

for _, source in ipairs({ "startup", "resume", "clear" }) do
  local result = run(payload(source, P), LINKED_ENV)
  harness.expect_eq(result.code, 0, source .. ": exit code")
  -- One document: it decodes whole, with nothing before or after it.
  local ok, doc = pcall(vim.json.decode, result.stdout)
  harness.expect(ok and type(doc) == "table", "%s: stdout is not one JSON document: %q", source, result.stdout)
  harness.expect_eq(vim.trim(result.stdout):sub(1, 1), "{", source .. ": stdout starts the document")
  harness.expect_eq(vim.trim(result.stdout):sub(-1), "}", source .. ": stdout ends the document")
  local out = doc.hookSpecificOutput
  harness.expect(type(out) == "table", "%s: no hookSpecificOutput in %q", source, result.stdout)
  harness.expect_eq(out.hookEventName, "SessionStart", source .. ": hookEventName")
  harness.expect_contains(out.additionalContext, inbox.watch_command(P), source .. ": the context")
  harness.expect_contains(out.additionalContext, session_context.BACKGROUND, source .. ": the context")
  harness.expect_contains(out.additionalContext, session_context.REPLY_PATH, source .. ": the context")
  harness.expect_contains(out.additionalContext, session_context.DRAFT_NEVER_ACT, source .. ": the context")
end

-- -------------------------------------------- nothing, and never a block ---

expect_silent(run("{ not json", LINKED_ENV), "garbage stdin inside a live session")
expect_silent(run("", LINKED_ENV), "empty stdin inside a live session")

local missing_record = ROOT .. "/stale/missing.json"
expect_silent(
  run(payload("startup", OUTSIDE), { CODRIVER_STATE_FILE = missing_record, CLAUDE_PROJECT_DIR = OUTSIDE }),
  "a state file that does not exist"
)
expect_silent(
  run(payload("startup", OUTSIDE), { CLAUDE_PROJECT_DIR = OUTSIDE }),
  "no CODRIVER_STATE_FILE and no session containing the project"
)

harness.ok(
  "the SessionStart hook prints one SessionStart document with the inbox instructions for startup, resume and "
    .. "clear, and nothing — exit 0 — for garbage stdin or with no live session"
)
