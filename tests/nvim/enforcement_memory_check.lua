-- Navigator writes to Claude's memory directory, end to end — run under real
-- Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/enforcement_memory_check.lua
--
-- Drives the real PreToolUse hook as a subprocess, the way Claude Code runs it,
-- against real sandbox directories and real symlinks: the payload's
-- transcript_path has to travel from stdin through codriver.hook.live into the
-- decision core for the memory directory beside it to be writable (c-1), and
-- every way out of that directory has to deny (c-2, c-3). With no setting
-- and no enclosing repo, the memory dir is taken from where the transcript
-- is, never re-derived from the project path. c-8 then moves it, by
-- precedence: a user-settings autoMemoryDirectory wins (one in the project's
-- own .claude settings never does), and a Claude started in a repo's
-- subdirectory keeps memory under the repo root's slug.
--
-- The live session is this check's own Neovim: its record is published with
-- v:servername as the address, so the hook's liveness probe connects to a real,
-- answering server. live.resolve's three outcomes are also asserted in-process.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local decision = require("codriver.hook.decision")
local live = require("codriver.hook.live")
local memory_dir = require("codriver.hook.memory_dir")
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
---@param opts { env: table?, transcript: string|false|nil, cwd: string? }|nil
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
    cwd = opts.cwd or P,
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
-- 7. c-8: Claude's memory directory where it is not beside the transcript
-- ---------------------------------------------------------------------------

-- Managed policy outranks every source below; a real one on this machine would
-- make these cases assert against a directory this check does not control.
local MANAGED = memory_dir.MANAGED_SETTINGS[(vim.uv.os_uname().sysname or ""):lower()]
harness.expect(
  MANAGED == nil or vim.uv.fs_stat(MANAGED) == nil,
  "managed Claude settings exist at %s and outrank this check's fixtures — run it where they do not",
  tostring(MANAGED)
)

---Claude's project slug for an ASCII path: every non-alphanumeric byte -> "-".
---@param path string
---@return string
local function slug(path)
  return (path:gsub("[^%w]", "-"))
end

-- 7a. autoMemoryDirectory in the user settings ($CLAUDE_CONFIG_DIR/settings.json)
-- is the memory dir, and the one beside the transcript stops being it.
local AUTO_MEM = ROOT .. "/mem"
local CFG_AUTO = ROOT .. "/cfg auto"
vim.fn.mkdir(AUTO_MEM, "p")
harness.write(CFG_AUTO .. "/settings.json", vim.json.encode({ autoMemoryDirectory = AUTO_MEM }))
local AUTO_ENV = { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P, CLAUDE_CONFIG_DIR = CFG_AUTO }
for _, tool in ipairs({ "Write", "Edit", "MultiEdit", "NotebookEdit" }) do
  expect_allow(tool, AUTO_MEM .. "/note.md", tool .. " to the user settings' autoMemoryDirectory", { env = AUTO_ENV })
end
expect_allow("Write", AUTO_MEM .. "/note.md", "unlinked, user settings' autoMemoryDirectory", {
  env = { CLAUDE_PROJECT_DIR = P, CLAUDE_CONFIG_DIR = CFG_AUTO },
})
expect_deny(
  "Write",
  MEM .. "/x.md",
  "memory/ beside the transcript while autoMemoryDirectory is set",
  { env = AUTO_ENV }
)

-- 7b. The same value in the project's own Claude settings widens nothing
-- (locked: memory_dir_trust): the write is refused and nothing lands there.
harness.write(P .. "/.claude/settings.local.json", vim.json.encode({ autoMemoryDirectory = AUTO_MEM }))
harness.write(P .. "/.claude/settings.json", vim.json.encode({ autoMemoryDirectory = AUTO_MEM }))
harness.expect(vim.uv.fs_stat(AUTO_MEM .. "/note.md") == nil, "%s/note.md exists before the refused write", AUTO_MEM)
expect_deny("Write", AUTO_MEM .. "/note.md", "autoMemoryDirectory only in the project's .claude settings")
expect_deny("Write", AUTO_MEM .. "/note.md", "the same, unlinked", { env = UNLINKED_ENV })
harness.expect(
  vim.uv.fs_stat(AUTO_MEM .. "/note.md") == nil,
  "%s/note.md exists after a refused memory write",
  AUTO_MEM
)
-- The beside-transcript memory dir is still the one in force.
expect_allow("Write", MEM .. "/MEMORY.md", "memory/ beside the transcript with only a project-settings value")

-- 7c. Claude started in <repo>/sub keys memory on the repo root's slug — not
-- the subdirectory's, whose dir the transcript sits in, and no other slug's.
-- Paths are resolved, as Claude reports its own working directory.
local REAL_ROOT = vim.uv.fs_realpath(ROOT)
local REPO = REAL_ROOT .. "/repo"
local SUB = REPO .. "/sub"
vim.fn.mkdir(REPO .. "/.git", "p")
vim.fn.mkdir(SUB, "p")
local SUB_SLUG_DIR = CFG .. "/projects/" .. slug(SUB)
local SUB_TRANSCRIPT = SUB_SLUG_DIR .. "/s1.jsonl"
harness.write(SUB_TRANSCRIPT, "")
local REPO_MEM = CFG .. "/projects/" .. slug(REPO) .. "/memory"
local SUB_MEM = SUB_SLUG_DIR .. "/memory"
local OTHER_REPO_MEM = CFG .. "/projects/" .. slug(REAL_ROOT .. "/other") .. "/memory"
local SUB_ENV = { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = SUB, CLAUDE_CONFIG_DIR = CFG }
local SUB_OPTS = { env = SUB_ENV, cwd = SUB, transcript = SUB_TRANSCRIPT }

for _, tool in ipairs({ "Write", "Edit", "MultiEdit", "NotebookEdit" }) do
  expect_allow(tool, REPO_MEM .. "/x.md", tool .. " to the git root's memory/x.md from <repo>/sub", SUB_OPTS)
end
harness.write(OTHER_REPO_MEM .. "/x.md", "another repo's memory")
expect_deny_intact(OTHER_REPO_MEM .. "/x.md", "another slug's memory/x.md from <repo>/sub", SUB_OPTS)
harness.write(SUB_MEM .. "/x.md", "the subdirectory slug's memory")
expect_deny_intact(SUB_MEM .. "/x.md", "<repo>/sub's own slug memory/x.md (no longer the allowance)", SUB_OPTS)

-- In-process, the ctx the decision core receives names the same directory.
local sub_ctx = live.ctx(
  { CLAUDE_PROJECT_DIR = SUB, CLAUDE_CONFIG_DIR = CFG },
  { cwd = SUB, transcript_path = SUB_TRANSCRIPT }
)
harness.expect_eq(sub_ctx.memory_dir, REPO_MEM, "live.ctx memory_dir from <repo>/sub")
harness.expect_eq(
  live.ctx({ CLAUDE_PROJECT_DIR = P, CLAUDE_CONFIG_DIR = CFG_AUTO }, { cwd = P, transcript_path = TRANSCRIPT }).memory_dir,
  AUTO_MEM,
  "live.ctx memory_dir under a user-settings autoMemoryDirectory"
)

-- 7d. A memory/ that is itself a symlink out of its parent gets no allowance:
-- no memory root at all, and neither path through it writes.
local LINKED_SLUG_DIR = CFG .. "/projects/zz-linked"
local LINKED_TRANSCRIPT = LINKED_SLUG_DIR .. "/s1.jsonl"
local LINKED_TARGET = ROOT .. "/memory target"
harness.write(LINKED_TRANSCRIPT, "")
vim.fn.mkdir(LINKED_TARGET, "p")
harness.expect(
  vim.uv.fs_symlink(LINKED_TARGET, LINKED_SLUG_DIR .. "/memory"),
  "could not create zz-linked/memory -> %s",
  LINKED_TARGET
)
local linked_ctx = live.ctx(
  { CLAUDE_PROJECT_DIR = P, CLAUDE_CONFIG_DIR = CFG },
  { cwd = P, transcript_path = LINKED_TRANSCRIPT }
)
for _, root in ipairs(decision.writable_roots({ live = true, role = "navigator" }, linked_ctx)) do
  harness.expect(root.kind ~= "memory", "a memory/ symlinked out of its parent got an allowance: %s", root.path)
end
expect_deny(
  "Write",
  LINKED_SLUG_DIR .. "/memory/x.md",
  "memory/ (symlink out)/x.md",
  { transcript = LINKED_TRANSCRIPT }
)
expect_deny("Write", LINKED_TARGET .. "/x.md", "the symlinked memory/'s target", { transcript = LINKED_TRANSCRIPT })

-- 7e. A settings file that exists but cannot be read may name a higher-ranked
-- memory dir, so it is never read as absent: resolution fails closed, with no
-- fall-through to git-root keying or the transcript. Managed policy lives at a
-- fixed system path this check cannot sandbox, so the user settings file under
-- $CLAUDE_CONFIG_DIR stands in for it — the helper reading both is the same.
local CFG_LOCKED = ROOT .. "/cfg locked"
local LOCKED_SETTINGS = CFG_LOCKED .. "/settings.json"
harness.write(LOCKED_SETTINGS, vim.json.encode({ autoMemoryDirectory = AUTO_MEM }))
local LOCKED_ENV = { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P, CLAUDE_CONFIG_DIR = CFG_LOCKED }
-- Everything between the two chmods runs under pcall, so the mode is put back
-- even when one of the calls raises; the raise is reported after.
vim.uv.fs_chmod(LOCKED_SETTINGS, tonumber("000", 8))
local ok_locked_runs, locked_runs = pcall(function()
  local runs = {}
  local readable = io.open(LOCKED_SETTINGS, "rb")
  if readable then
    readable:close()
  end
  runs.readable = readable ~= nil
  runs.mem_result, runs.mem_doc = run("Write", MEM .. "/x.md", { env = LOCKED_ENV })
  runs.auto_result, runs.auto_doc = run("Write", AUTO_MEM .. "/note.md", { env = LOCKED_ENV })
  runs.ctx = live.ctx(
    { CLAUDE_PROJECT_DIR = P, CLAUDE_CONFIG_DIR = CFG_LOCKED },
    { cwd = P, transcript_path = TRANSCRIPT }
  )
  return runs
end)
vim.uv.fs_chmod(LOCKED_SETTINGS, tonumber("600", 8))
harness.expect(ok_locked_runs, "the unreadable-settings case raised: %s", tostring(locked_runs))
local locked_readable = locked_runs.readable
local locked_mem_result, locked_mem_doc = locked_runs.mem_result, locked_runs.mem_doc
local locked_auto_result, locked_auto_doc = locked_runs.auto_result, locked_runs.auto_doc
local locked_ctx = locked_runs.ctx
harness.expect(
  not locked_readable,
  "%s stayed readable at mode 000 (running as root?), so this case cannot be exercised",
  LOCKED_SETTINGS
)
harness.expect_eq(locked_mem_result.code, 0, "unreadable user settings, memory/ beside the transcript: exit code")
harness.expect(
  deny_reason(locked_mem_doc) ~= nil,
  "an unreadable user settings file fell through to memory/ beside the transcript: stdout %q",
  locked_mem_result.stdout
)
harness.expect_eq(locked_auto_result.code, 0, "unreadable user settings, its autoMemoryDirectory: exit code")
harness.expect(
  deny_reason(locked_auto_doc) ~= nil,
  "a write to the unreadable settings' autoMemoryDirectory was allowed: stdout %q",
  locked_auto_result.stdout
)
harness.expect_eq(locked_ctx.memory_dir, false, "live.ctx memory_dir under an unreadable user settings file")

-- 7f. A memory dir may not take in the project, Claude's config dir or HOME:
-- any of those would make .dross/gate, .dross/local.toml or Claude's
-- settings.json (the hooks that enforce codriver) navigator-writable. And
-- .dross/gate/ and .dross/local.toml are refused ahead of every root, so even
-- a memory dir of <project>/.dross cannot reach them.

---A user config dir whose settings.json names `dir` as autoMemoryDirectory.
---@param config string
---@param dir string
---@return table env for the hook
local function auto_env(config, dir)
  harness.write(config .. "/settings.json", vim.json.encode({ autoMemoryDirectory = dir }))
  return { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P, CLAUDE_CONFIG_DIR = config }
end

-- autoMemoryDirectory = HOME, with the config dir under it, as ~/.claude is.
local WIDE_HOME = ROOT .. "/home wide"
local WIDE_CFG = WIDE_HOME .. "/.claude"
local HOME_ENV = auto_env(WIDE_CFG, WIDE_HOME)
HOME_ENV.HOME = WIDE_HOME
expect_deny_intact(WIDE_CFG .. "/settings.json", "autoMemoryDirectory = HOME: $CLAUDE_CONFIG_DIR/settings.json", {
  env = HOME_ENV,
})
expect_deny("Write", WIDE_HOME .. "/notes.md", "autoMemoryDirectory = HOME: a file under HOME", { env = HOME_ENV })

-- autoMemoryDirectory = HOME with the config dir beside HOME, not inside it:
-- only the HOME comparison can refuse this one.
local SOLO_HOME = ROOT .. "/home solo"
vim.fn.mkdir(SOLO_HOME, "p")
local SOLO_ENV = auto_env(ROOT .. "/cfg beside home", SOLO_HOME)
SOLO_ENV.HOME = SOLO_HOME
local ZSHRC = SOLO_HOME .. "/.zshrc"
harness.expect(vim.uv.fs_stat(ZSHRC) == nil, "%s exists before the refused write", ZSHRC)
expect_deny("Write", ZSHRC, "autoMemoryDirectory = HOME, config dir beside it: HOME/.zshrc", { env = SOLO_ENV })
harness.expect(vim.uv.fs_stat(ZSHRC) == nil, "%s exists after a refused write", ZSHRC)

-- autoMemoryDirectory = $CLAUDE_CONFIG_DIR itself.
local SELF_CFG = ROOT .. "/cfg self"
local SELF_ENV = auto_env(SELF_CFG, SELF_CFG)
expect_deny_intact(SELF_CFG .. "/settings.json", "autoMemoryDirectory = $CLAUDE_CONFIG_DIR: its settings.json", {
  env = SELF_ENV,
})

-- autoMemoryDirectory = the project itself, or a dir above it.
local PROJ_ENV = auto_env(ROOT .. "/cfg project", P)
expect_deny_intact(P .. "/lua/x.lua", "autoMemoryDirectory = the project: lua/x.lua", { env = PROJ_ENV })
local ABOVE_ENV = auto_env(ROOT .. "/cfg above", ROOT .. "/work")
expect_deny_intact(P .. "/lua/x.lua", "autoMemoryDirectory above the project: lua/x.lua", { env = ABOVE_ENV })

-- autoMemoryDirectory = <project>/.dross: gate results and consent stay refused.
local DROSS_ENV = auto_env(ROOT .. "/cfg dross", P .. "/.dross")
local GATE = P .. "/.dross/gate/green.json"
harness.expect(vim.uv.fs_stat(GATE) == nil, "%s exists before the refused write", GATE)
local gate_reason = expect_deny("Write", GATE, "autoMemoryDirectory = <project>/.dross: .dross/gate/green.json", {
  env = DROSS_ENV,
})
harness.expect_contains(gate_reason, ".dross/gate/", "the gate refusal names its rule")
harness.expect(vim.uv.fs_stat(GATE) == nil, "%s exists after a refused write", GATE)
expect_deny("Write", P .. "/.dross/local.toml", "autoMemoryDirectory = <project>/.dross: .dross/local.toml", {
  env = DROSS_ENV,
})

-- A memory dir inside the project that does not contain it, and one outside
-- all three, are still allowed.
local INNER_ENV = auto_env(ROOT .. "/cfg inner", P .. "/notes/mem")
expect_allow("Write", P .. "/notes/mem/x.md", "autoMemoryDirectory = <project>/notes/mem", { env = INNER_ENV })
expect_allow("Write", AUTO_MEM .. "/note.md", "autoMemoryDirectory = <sandbox>/mem, still", { env = AUTO_ENV })

-- 7g. navigator-writes' memory_dir_source is superseded by c-8: no source file
-- may still cite it as locked.
for _, file in ipairs({ "lua/codriver/hook/decision.lua", "lua/codriver/hook/live.lua" }) do
  local text = table.concat(vim.fn.readfile(harness.repo_root .. "/" .. file), "\n")
  harness.expect(
    not text:find("locked: memory_dir_source", 1, true),
    "%s still cites memory_dir_source as locked; c-8 superseded it",
    file
  )
end

-- ---------------------------------------------------------------------------
-- 8. live.resolve, in-process
-- ---------------------------------------------------------------------------

local payload = { cwd = P, transcript_path = TRANSCRIPT }

local linked = live.resolve({ CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P }, payload)
harness.expect_eq(linked.kind, "linked", "resolve with a live, answering state file")
harness.expect_eq(#linked.sessions, 1, "a linked resolution carries one session")
harness.expect_eq(linked.ctx.transcript_path, TRANSCRIPT, "ctx.transcript_path")
harness.expect_eq(linked.ctx.project_root, P, "ctx.project_root")
harness.expect_eq(linked.ctx.cwd, P, "ctx.cwd")
harness.expect_eq(linked.ctx.memory_dir, MEM, "ctx.memory_dir with no setting and no enclosing repo")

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
-- 9. Driver still writes anywhere
-- ---------------------------------------------------------------------------

publish("driver")
expect_allow("Write", P .. "/lua/x.lua", "driver Write to lua/x.lua")

state.clear()

harness.ok(
  "memory-dir writes allow for all four write tools (before and after memory/ exists, through a symlinked config "
    .. "dir), fail closed without transcript_path, and every escape — symlink, .., another slug, the cwd-derived "
    .. "slug, settings.json, write_allow via .. or a symlink — denies with its target intact; the unlinked path "
    .. "allows memory and denies with the unlinked note; a user-settings autoMemoryDirectory moves the memory dir, "
    .. "a project-settings one moves nothing, a Claude in <repo>/sub writes only the repo root's slug memory, and a "
    .. "symlinked-out memory/ gets no root, nor one taking in the project, the config dir or HOME, and "
    .. ".dross/gate and .dross/local.toml stay refused under any root; live.resolve reads linked/unlinked/none, a refusing address and an "
    .. "unlistable state dir correctly; driver still writes"
)
