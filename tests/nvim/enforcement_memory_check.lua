-- Navigator writes to Claude's memory directory, end to end — run under real
-- Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/enforcement_memory_check.lua
--
-- Drives the real PreToolUse hook as a subprocess, the way Claude Code runs it,
-- against real sandbox directories and real symlinks: the payload's
-- transcript_path has to travel from stdin through codriver.hook.live into the
-- decision core for the memory directory beside it to be writable (c-1), and
-- every way out of that directory has to deny (c-2, c-3). The memory dir is
-- taken from where the transcript is, never re-derived from the project path
-- (c-8, locked: memory_dir_source).
--
-- The live session is this check's own Neovim: its record is published with
-- v:servername as the address, so the hook's liveness probe connects to a real,
-- answering server. live.resolve's three outcomes are also asserted in-process.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local decision = require("codriver.hook.decision")
local live = require("codriver.hook.live")
local state = require("codriver.hook.state")

local ROOT = harness.sandbox_root
local TEST_COMMAND = "mise run test"
local ADDRESS = vim.v.servername
harness.expect(
  type(ADDRESS) == "string" and ADDRESS ~= "",
  "this headless check has no servername for the hook's liveness probe to connect to"
)

-- ---------------------------------------------------------------------------
-- Fixture tree
-- ---------------------------------------------------------------------------

-- The project path carries ".", "_", a space and non-ASCII (c-8); the config
-- dir carries a space and is also reached through a real symlink. ROOT itself
-- comes from tempname(), which on macOS sits under /var -> /private/var, so
-- every path below is sent unresolved, exactly as Claude would send it.
local P = ROOT .. "/work/my.proj_ñ dir"
local CFG = ROOT .. "/claude cfg"
local CFG_LINK = ROOT .. "/cfg link"
local OUTSIDE = ROOT .. "/outside"

vim.fn.mkdir(P .. "/lua", "p")
vim.fn.mkdir(P .. "/.dross", "p")
vim.fn.mkdir(P .. "/notes", "p")
vim.fn.mkdir(OUTSIDE, "p")
vim.fn.mkdir(CFG .. "/projects/zz-unrelated", "p")
harness.expect(vim.uv.fs_symlink(CFG, CFG_LINK), "could not create the config-dir symlink %s", CFG_LINK)

-- "zz-unrelated" is a slug no derivation from P produces: only reading the
-- transcript's own directory finds it.
local SLUG_DIR = CFG .. "/projects/zz-unrelated"
local TRANSCRIPT = SLUG_DIR .. "/s1.jsonl"
local MEM = SLUG_DIR .. "/memory"
harness.write(TRANSCRIPT, "")

-- What a cwd-based slug derivation (every non-alphanumeric byte -> "-") would
-- produce for P.
local DERIVED_MEM = CFG .. "/projects/" .. P:gsub("[^%w]", "-") .. "/memory"

---@param path string
---@return string|nil
local function sha_of(path)
  local fd = io.open(path, "rb")
  if not fd then
    return nil
  end
  local data = fd:read("*a")
  fd:close()
  return vim.fn.sha256(data)
end

-- ---------------------------------------------------------------------------
-- Live session: this process
-- ---------------------------------------------------------------------------

---@param role string
local function publish(role)
  state.set_serving(P)
  state.publish({ role = role, test_command = TEST_COMMAND, write_allow = { "notes" }, address = ADDRESS })
end
publish("navigator")

local LINKED_ENV = { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P, CLAUDE_CONFIG_DIR = CFG }
local UNLINKED_ENV = { CLAUDE_PROJECT_DIR = P, CLAUDE_CONFIG_DIR = CFG }

local PATH_FIELD = { Write = "file_path", Edit = "file_path", MultiEdit = "file_path", NotebookEdit = "notebook_path" }

---@param tool string
---@param path string
---@param opts { env: table?, transcript: string|false|nil }|nil
---@return { code: integer, stdout: string, stderr: string }, table|nil
local function run(tool, path, opts)
  opts = opts or {}
  local transcript = opts.transcript
  if transcript == nil then
    transcript = TRANSCRIPT
  end
  local result = harness.run_hook({
    hook_event_name = "PreToolUse",
    session_id = "s1",
    cwd = P,
    transcript_path = transcript or nil,
    tool_name = tool,
    tool_input = { [PATH_FIELD[tool]] = path, content = "written\n" },
  }, opts.env or LINKED_ENV)
  local decoded = nil
  if result.stdout ~= "" then
    local ok, parsed = pcall(vim.json.decode, result.stdout)
    decoded = ok and parsed or nil
  end
  return result, decoded
end

---@param decoded table|nil
---@return string|nil
local function deny_reason(decoded)
  if
    type(decoded) == "table"
    and type(decoded.hookSpecificOutput) == "table"
    and decoded.hookSpecificOutput.permissionDecision == "deny"
  then
    return decoded.hookSpecificOutput.permissionDecisionReason or ""
  end
  return nil
end

---@param tool string
---@param path string
---@param what string
---@param opts table|nil
local function expect_allow(tool, path, what, opts)
  local result = run(tool, path, opts)
  harness.expect_eq(result.code, 0, what .. ": hook exit code")
  harness.expect_eq(result.stdout, "", what .. ": an allowed call prints nothing")
end

---@param tool string
---@param path string
---@param what string
---@param opts table|nil
---@return string reason
local function expect_deny(tool, path, what, opts)
  local result, decoded = run(tool, path, opts)
  harness.expect_eq(result.code, 0, what .. ": a deny still exits 0")
  local reason = deny_reason(decoded)
  harness.expect(reason ~= nil, "%s: expected a deny document, got stdout: %q", what, result.stdout)
  return reason --[[@as string]]
end

---A deny that also leaves its pre-existing target byte-identical.
---@param path string
---@param what string
---@param opts table|nil
local function expect_deny_intact(path, what, opts)
  local before = sha_of(path)
  harness.expect(before ~= nil, "%s: fixture %s was not created", what, path)
  expect_deny("Write", path, what, opts)
  harness.expect_eq(sha_of(path), before, what .. ": target sha256")
end

-- ---------------------------------------------------------------------------
-- 1. c-1: every write tool may write the memory dir — before it exists, too
-- ---------------------------------------------------------------------------

harness.expect(vim.uv.fs_stat(MEM) == nil, "memory/ must not exist yet for the before-creation case")
for _, tool in ipairs({ "Write", "Edit", "MultiEdit", "NotebookEdit" }) do
  expect_allow(tool, MEM .. "/MEMORY.md", tool .. " to memory/MEMORY.md before memory/ exists")
end

-- 2. Without transcript_path there is no memory dir: fails closed.
expect_deny("Write", MEM .. "/MEMORY.md", "memory write with no transcript_path", { transcript = false })

vim.fn.mkdir(MEM, "p")
for _, tool in ipairs({ "Write", "Edit", "MultiEdit", "NotebookEdit" }) do
  expect_allow(tool, MEM .. "/MEMORY.md", tool .. " to memory/MEMORY.md")
end

-- ---------------------------------------------------------------------------
-- 3. c-2: every way out of the memory dir denies, target untouched
-- ---------------------------------------------------------------------------

harness.write(P .. "/lua/x.lua", "return 'repo'")
harness.expect(vim.uv.fs_symlink(P, MEM .. "/out"), "could not create memory/out -> repo")
expect_deny_intact(MEM .. "/out/lua/x.lua", "memory/out (symlink -> repo)/lua/x.lua")

harness.write(SLUG_DIR .. "/x.jsonl", '{"transcript":true}')
expect_deny_intact(MEM .. "/../x.jsonl", "memory/../x.jsonl")

local OTHER_MEM = CFG .. "/projects/other-slug/memory"
harness.write(OTHER_MEM .. "/x.md", "another project's memory")
expect_deny_intact(OTHER_MEM .. "/x.md", "another slug's memory/x.md")

harness.write(CFG .. "/settings.json", "{}")
expect_deny_intact(CFG .. "/settings.json", "$CLAUDE_CONFIG_DIR/settings.json")

-- ---------------------------------------------------------------------------
-- 4. c-3: write_allow matches only the resolved target
-- ---------------------------------------------------------------------------

expect_allow("Write", P .. "/notes/todo.md", "write_allow control: notes/todo.md")
harness.expect(vim.uv.fs_symlink(OUTSIDE, P .. "/notes/link"), "could not create notes/link -> outside")
expect_deny("Write", P .. "/notes/link/x.lua", "notes/link (symlink -> outside)/x.lua")
expect_deny("Write", P .. "/notes/../lua/x.lua", "notes/../lua/x.lua")
harness.expect(vim.uv.fs_stat(OUTSIDE .. "/x.lua") == nil, "a denied write through notes/link reached the outside dir")

-- ---------------------------------------------------------------------------
-- 5. c-8: the memory dir Claude chose, not one codriver derives
-- ---------------------------------------------------------------------------

harness.write(DERIVED_MEM .. "/x.md", "derived slug memory")
expect_deny_intact(DERIVED_MEM .. "/x.md", "the cwd-derived slug's memory/x.md")

-- Claude sends its transcript path unresolved: through the config-dir symlink
-- (and, on macOS, through /var). The memory dir beside it must still match the
-- resolved write target.
local LINK_TRANSCRIPT = CFG_LINK .. "/projects/zz-unrelated/s1.jsonl"
for _, tool in ipairs({ "Write", "Edit", "MultiEdit", "NotebookEdit" }) do
  expect_allow(
    tool,
    CFG_LINK .. "/projects/zz-unrelated/memory/x.md",
    tool .. " to memory/x.md through the symlinked config dir",
    { transcript = LINK_TRANSCRIPT }
  )
end
-- The resolved transcript and the unresolved memory path, and vice versa, are
-- the same directory.
expect_allow("Write", CFG_LINK .. "/projects/zz-unrelated/memory/x.md", "unresolved target, real transcript")
expect_allow("Write", MEM .. "/x.md", "real target, transcript through the symlink", { transcript = LINK_TRANSCRIPT })

-- ---------------------------------------------------------------------------
-- 6. Unlinked Claude: held to the matched navigator, memory dir included
-- ---------------------------------------------------------------------------

expect_allow("Write", MEM .. "/MEMORY.md", "unlinked memory write", { env = UNLINKED_ENV })
local unlinked_reason =
  expect_deny("Write", OTHER_MEM .. "/x.md", "unlinked write to another slug's memory", { env = UNLINKED_ENV })
harness.expect_contains(unlinked_reason, decision.UNLINKED_NOTE, "unlinked deny reason")

-- ---------------------------------------------------------------------------
-- 7. live.resolve, in-process
-- ---------------------------------------------------------------------------

local payload = { cwd = P, transcript_path = TRANSCRIPT }

local linked = live.resolve({ CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P }, payload)
harness.expect_eq(linked.kind, "linked", "resolve with a live, answering state file")
harness.expect_eq(#linked.sessions, 1, "a linked resolution carries one session")
harness.expect_eq(linked.ctx.transcript_path, TRANSCRIPT, "ctx.transcript_path")
harness.expect_eq(linked.ctx.project_root, P, "ctx.project_root")
harness.expect_eq(linked.ctx.cwd, P, "ctx.cwd")

-- A record whose pid is alive (this process) but whose address refuses: not
-- this Claude's session. It falls through to the scan, where this process's
-- real, answering record contains the project.
local fake_dir = ROOT .. "/fake-state"
local fake = ("%s/%d.json"):format(fake_dir, vim.uv.os_getpid())
harness.write(
  fake,
  vim.json.encode({
    schema = state.SCHEMA,
    pid = vim.uv.os_getpid(),
    role = "navigator",
    address = ROOT .. "/nothing-listens-here.sock",
    project_dir = P,
  })
)
local refused = live.resolve({ CODRIVER_STATE_FILE = fake, CLAUDE_PROJECT_DIR = P }, payload)
harness.expect_eq(refused.kind, "unlinked", "resolve with a live pid whose address refuses")
harness.expect_eq(refused.sessions[1].address, ADDRESS, "the unlinked match is the answering record")

local unlinked = live.resolve({ CLAUDE_PROJECT_DIR = P }, payload)
harness.expect_eq(unlinked.kind, "unlinked", "resolve with no CODRIVER_STATE_FILE")

local none = live.resolve({ CLAUDE_PROJECT_DIR = OUTSIDE }, { cwd = OUTSIDE })
harness.expect_eq(none.kind, "none", "resolve outside every session's project")
harness.expect_eq(#none.sessions, 0, "a none resolution carries no session")

-- A state dir that cannot be listed resolves none, and the hook stays silent.
local LOCKED_HOME = ROOT .. "/locked-state"
vim.fn.mkdir(LOCKED_HOME .. "/codriver", "p")
vim.uv.fs_chmod(LOCKED_HOME .. "/codriver", tonumber("000", 8))
local saved_home = vim.env.XDG_STATE_HOME
vim.env.XDG_STATE_HOME = LOCKED_HOME
local ok_locked, locked = pcall(live.resolve, { CLAUDE_PROJECT_DIR = P }, payload)
vim.env.XDG_STATE_HOME = saved_home
local locked_result = run("Write", P .. "/lua/x.lua", {
  env = { CLAUDE_PROJECT_DIR = P, XDG_STATE_HOME = LOCKED_HOME },
})
vim.uv.fs_chmod(LOCKED_HOME .. "/codriver", tonumber("700", 8))
harness.expect(ok_locked, "live.resolve raised on an unlistable state dir: %s", tostring(locked))
harness.expect_eq(locked.kind, "none", "resolve with a mode-000 state dir")
harness.expect_eq(locked_result.code, 0, "hook exit code with a mode-000 state dir")
harness.expect_eq(locked_result.stdout, "", "hook output with a mode-000 state dir")

-- ---------------------------------------------------------------------------
-- 8. Driver still writes anywhere
-- ---------------------------------------------------------------------------

publish("driver")
expect_allow("Write", P .. "/lua/x.lua", "driver Write to lua/x.lua")

state.clear()

harness.ok(
  "memory-dir writes allow for all four write tools (before and after memory/ exists, through a symlinked config "
    .. "dir), fail closed without transcript_path, and every escape — symlink, .., another slug, the cwd-derived "
    .. "slug, settings.json, write_allow via .. or a symlink — denies with its target intact; the unlinked path "
    .. "allows memory and denies with the unlinked note; live.resolve reads linked/unlinked/none, a refusing "
    .. "address and an unlistable state dir correctly; driver still writes"
)
