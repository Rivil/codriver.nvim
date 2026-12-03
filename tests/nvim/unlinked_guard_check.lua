-- The unlinked-session guard, end to end through the real hook — run under
-- real Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/unlinked_guard_check.lua
--
-- Every scenario drives scripts/codriver-hook.lua as a subprocess, the way
-- Claude Code runs the registered PreToolUse command, against session records
-- written into the sandboxed state dir for real, live `nvim --listen`
-- processes. Liveness is never faked here: a "live" record has a running
-- Neovim answering on its address, a "crashed" one has a killed Neovim's dead
-- socket, and a "reused pid" is a real `sleep` holding that pid.
--
-- The two forced-raise scenarios run the hook through a wrapper that preloads a
-- raising module — there is no environment switch in the hook to force either
-- one, because any such switch would also be a way to skip the guard
-- (no_opt_out).

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local decision = require("codriver.hook.decision")
local state = require("codriver.hook.state")

local NOTE = decision.UNLINKED_NOTE
local HOOK = harness.repo_root .. "/scripts/codriver-hook.lua"
local ROOT = harness.sandbox_root

-- setup() has pointed $XDG_STATE_HOME into the sandbox, and every hook run
-- inherits it, so this is the directory the hook scans.
local STATE_DIR = state.dir()
vim.fn.mkdir(STATE_DIR, "p", tonumber("700", 8))

---Absolute, symlink-resolved, trailing-slash-free form of a path.
---@param path string
---@return string
local function resolved(path)
  return (vim.fn.resolve(vim.fn.fnamemodify(path, ":p")):gsub("/+$", ""))
end

vim.fn.mkdir(ROOT .. "/work/app/sub", "p")
vim.fn.mkdir(ROOT .. "/work/app-old", "p")
vim.fn.mkdir(ROOT .. "/elsewhere", "p")
local P = resolved(ROOT .. "/work/app")
local SUB = P .. "/sub"

-- ---------------------------------------------------------------------------
-- Processes
-- ---------------------------------------------------------------------------

local spawned = {}

local function kill_all()
  for _, handle in ipairs(spawned) do
    pcall(handle.kill, handle, 9)
  end
end
-- :cquit (every failed assertion) runs VimLeavePre, so a failure mid-check
-- still takes its listeners down with it.
vim.api.nvim_create_autocmd("VimLeavePre", { callback = kill_all })

-- And a backstop for anything that escapes even that: every Neovim this check
-- starts quits on its own after two minutes.
local BACKSTOP = "lua vim.defer_fn(function() vim.cmd('qa!') end, 120000)"

---@param address string
---@return boolean
local function connectable(address)
  local mode = address:match("^[^/]+:%d+$") and "tcp" or "pipe"
  local ok, chan = pcall(vim.fn.sockconnect, mode, address, { rpc = true })
  if not ok or type(chan) ~= "number" or chan == 0 then
    return false
  end
  pcall(vim.fn.chanclose, chan)
  return true
end

---Start a headless Neovim listening on `address` and wait until it answers.
---@param address string
---@param opts { env: table?, extra: string[]? }|nil
---@return vim.SystemObj
local function spawn_nvim(address, opts)
  opts = opts or {}
  local cmd = { vim.v.progpath, "--clean", "--headless", "--listen", address, "-c", BACKSTOP }
  for _, arg in ipairs(opts.extra or {}) do
    table.insert(cmd, arg)
  end
  local handle = vim.system(cmd, { env = opts.env })
  table.insert(spawned, handle)
  local up = vim.wait(10000, function()
    return connectable(address)
  end, 50)
  harness.expect(up, "the fixture Neovim never started answering on %s", address)
  return handle
end

---@return vim.SystemObj
local function spawn_sleep()
  local handle = vim.system({ "sleep", "120" }, {})
  table.insert(spawned, handle)
  return handle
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

---A TCP port nothing is listening on right now.
---@return integer
local function free_port()
  local tcp = assert(vim.uv.new_tcp())
  assert(tcp:bind("127.0.0.1", 0))
  local port = tcp:getsockname().port
  tcp:close()
  return port
end

-- ---------------------------------------------------------------------------
-- Records
-- ---------------------------------------------------------------------------

local function clear_records()
  for _, name in ipairs(vim.fn.readdir(STATE_DIR)) do
    local path = STATE_DIR .. "/" .. name
    -- Only needed for the mode-000 fixture, and it restores its own mode;
    -- unlinking needs no permission on the file itself either way.
    pcall(vim.uv.fs_chmod, path, tonumber("600", 8))
    vim.fn.delete(path)
  end
  -- A record left behind would quietly decide the next scenario.
  harness.expect_eq(#vim.fn.readdir(STATE_DIR), 0, "clear_records() left records in " .. STATE_DIR)
end

---Write a schema-1 record for `pid`. `fields` override the defaults; a field
---set to false is left out of the record entirely.
---@param pid integer
---@param fields table
---@return string path
local function record(pid, fields)
  local rec = { schema = 1, pid = pid, role = "navigator", project_dir = P }
  for key, value in pairs(fields) do
    if value == false then
      rec[key] = nil
    else
      rec[key] = value
    end
  end
  local path = ("%s/%d.json"):format(STATE_DIR, pid)
  harness.write(path, vim.json.encode(rec))
  return path
end

-- ---------------------------------------------------------------------------
-- The hook
-- ---------------------------------------------------------------------------

local EDIT = { tool_name = "Edit", tool_input = { file_path = SUB .. "/x.lua" }, session_id = "s1" }
local WRITE = { tool_name = "Write", tool_input = { file_path = SUB .. "/x.lua" }, session_id = "s1" }
local DROSS_EXECUTE = { tool_name = "Bash", tool_input = { command = "dross execute begin p" }, session_id = "s1" }
local RM = { tool_name = "Bash", tool_input = { command = "rm x" }, session_id = "s1" }
local GIT_STATUS = { tool_name = "Bash", tool_input = { command = "git status" }, session_id = "s1" }
local READ = { tool_name = "Read", tool_input = { file_path = SUB .. "/x.lua" }, session_id = "s1" }

---Run the hook. Every run must exit 0 and print either nothing or exactly one
---JSON document — anything else Claude Code reads as an allow.
---@param name string
---@param payload table
---@param opts { env: table?, cwd: string?, cmd: string[]? }|nil
---@return string|nil reason the deny reason, nil when allowed
local function run(name, payload, opts)
  opts = opts or {}
  local cmd = opts.cmd or { "nvim", "--clean", "-l", HOOK }
  local result = harness.run(cmd, { env = opts.env, cwd = opts.cwd, stdin = vim.json.encode(payload) })
  harness.expect_eq(result.code, 0, name .. ": the hook must exit 0 (stderr: " .. tostring(result.stderr) .. ")")
  if result.stdout == "" then
    return nil
  end
  local ok, doc = pcall(vim.json.decode, result.stdout)
  harness.expect(
    ok and type(doc) == "table" and type(doc.hookSpecificOutput) == "table",
    "%s: stdout must be empty or exactly one JSON document, got %s",
    name,
    result.stdout
  )
  harness.expect_eq(doc.hookSpecificOutput.permissionDecision, "deny", name .. ": a document on stdout is a deny")
  return doc.hookSpecificOutput.permissionDecisionReason or ""
end

local function expect_allow(name, payload, opts)
  local reason = run(name, payload, opts)
  harness.expect(reason == nil, "%s: expected an allow (empty stdout), got a deny: %s", name, tostring(reason))
end

local function expect_unlinked_deny(name, payload, opts)
  local reason = run(name, payload, opts)
  harness.expect(reason ~= nil, "%s: expected a deny, got an allow", name)
  harness.expect_contains(reason, NOTE, name .. ": an unlinked deny must carry UNLINKED_NOTE")
  -- c-5: every refusal offers both ways to link, checked on the text Claude
  -- actually receives rather than on the note constant alone.
  harness.expect_contains(reason, ":CodriverStart", name .. ": an unlinked deny must name :CodriverStart")
  harness.expect_contains(reason, ":CodriverAttachCmd", name .. ": an unlinked deny must name :CodriverAttachCmd")
  return reason
end

local IN_SUB = { CLAUDE_PROJECT_DIR = SUB }

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

local SOCK_A = ROOT .. "/a.sock"
local SOCK_B = ROOT .. "/b.sock"
local SOCK_C = ROOT .. "/c.sock"
local A = spawn_nvim(SOCK_A)
local B = spawn_nvim(SOCK_B)

-- A crashed Neovim: killed with no chance to clean up, its socket left behind.
local C = spawn_nvim(SOCK_C)
C:kill(9)
harness.expect(
  vim.wait(5000, function()
    return not connectable(SOCK_C)
  end, 50),
  "the killed fixture Neovim's address still answers"
)

-- A live process standing in for a reused pid.
local REUSED = spawn_sleep()

-- ---------------------------------------------------------------------------
-- c-1: a live navigator enforces an unlinked Claude in its project; driver allows
-- ---------------------------------------------------------------------------

clear_records()
record(A.pid, { address = SOCK_A })
expect_unlinked_deny("navigator: Edit", EDIT, { env = IN_SUB })
expect_unlinked_deny("navigator: Write", WRITE, { env = IN_SUB })
expect_unlinked_deny("navigator: Bash rm", RM, { env = IN_SUB })
expect_unlinked_deny("navigator: dross execute", DROSS_EXECUTE, { env = IN_SUB })
expect_allow("navigator: Bash git status", GIT_STATUS, { env = IN_SUB })
expect_allow("navigator: Read", READ, { env = IN_SUB })

record(A.pid, { address = SOCK_A, role = "driver" })
expect_allow("driver: Edit", EDIT, { env = IN_SUB })

-- ---------------------------------------------------------------------------
-- c-9: a crashed Neovim whose pid has been reused is not live
-- ---------------------------------------------------------------------------

clear_records()
record(REUSED.pid, { address = SOCK_C })
expect_allow("crashed nvim, reused pid", EDIT, { env = IN_SUB })

-- ---------------------------------------------------------------------------
-- c-4: nothing live for the project leaves the Claude alone
-- ---------------------------------------------------------------------------

clear_records()
expect_allow("no records", EDIT, { env = IN_SUB })

record(dead_pid(), { address = SOCK_A })
expect_allow("only a dead-pid record", EDIT, { env = IN_SUB })

clear_records()
record(A.pid, { address = SOCK_A, project_dir = false })
expect_allow("live record without project_dir", EDIT, { env = IN_SUB })

-- ---------------------------------------------------------------------------
-- c-8: an unreadable record never restricts
-- ---------------------------------------------------------------------------

clear_records()
harness.write(("%s/%d.json"):format(STATE_DIR, A.pid), "{not json")
expect_allow("corrupt record, live pid and address", EDIT, { env = IN_SUB })

if vim.uv.getuid() ~= 0 then
  clear_records()
  local path = record(A.pid, { address = SOCK_A })
  assert(vim.uv.fs_chmod(path, 0))
  local reason = run("mode-000 record, live pid and address", EDIT, { env = IN_SUB })
  assert(vim.uv.fs_chmod(path, tonumber("600", 8)))
  harness.expect(reason == nil, "a mode-000 record restricted an unlinked Claude: %s", tostring(reason))
end

-- ---------------------------------------------------------------------------
-- c-5: two live sessions, the most restrictive wins
-- ---------------------------------------------------------------------------

clear_records()
record(A.pid, { address = SOCK_A, role = "navigator" })
record(B.pid, { address = SOCK_B, role = "driver" })
expect_unlinked_deny("driver + navigator both containing", EDIT, { env = IN_SUB })

-- ---------------------------------------------------------------------------
-- c-7: symlinks resolve on both sides; a sibling prefix never matches
-- ---------------------------------------------------------------------------

local LINK = ROOT .. "/link-app"
assert(vim.uv.fs_symlink(P, LINK))

clear_records()
record(A.pid, { address = SOCK_A, project_dir = LINK })
expect_unlinked_deny("project_dir through a symlink", EDIT, { env = IN_SUB })

record(A.pid, { address = SOCK_A })
expect_unlinked_deny("Claude's dir through a symlink", EDIT, { env = { CLAUDE_PROJECT_DIR = LINK .. "/sub" } })
expect_allow("sibling P-old", EDIT, { env = { CLAUDE_PROJECT_DIR = P .. "-old" } })

-- ---------------------------------------------------------------------------
-- c-6: a live linked session decides alone, and never says "unlinked"
-- ---------------------------------------------------------------------------

clear_records()
local nav_path = record(A.pid, { address = SOCK_A, role = "navigator" })
local driver_path = record(B.pid, { address = SOCK_B, role = "driver" })
expect_allow("linked driver beside a live navigator", EDIT, {
  env = { CLAUDE_PROJECT_DIR = SUB, CODRIVER_STATE_FILE = driver_path },
})

local linked_reason =
  run("linked navigator", EDIT, { env = { CLAUDE_PROJECT_DIR = SUB, CODRIVER_STATE_FILE = nav_path } })
harness.expect(linked_reason ~= nil, "a linked navigator must deny Edit")
harness.expect_not_contains(linked_reason, NOTE, "a linked navigator's deny must not carry UNLINKED_NOTE")

-- A dead or missing linked session falls through to the guard (no_opt_out).
expect_unlinked_deny("CODRIVER_STATE_FILE nonexistent", EDIT, {
  env = { CLAUDE_PROJECT_DIR = SUB, CODRIVER_STATE_FILE = ROOT .. "/no-such-session.json" },
})
local dead_path = record(dead_pid(), { address = SOCK_C })
expect_unlinked_deny("CODRIVER_STATE_FILE on a dead pid", EDIT, {
  env = { CLAUDE_PROJECT_DIR = SUB, CODRIVER_STATE_FILE = dead_path },
})
vim.fn.delete(dead_path)

-- An empty value, set explicitly through env(1) so it cannot be mistaken for unset.
expect_unlinked_deny("CODRIVER_STATE_FILE empty", EDIT, {
  cmd = { "env", "CODRIVER_STATE_FILE=", "CLAUDE_PROJECT_DIR=" .. SUB, "nvim", "--clean", "-l", HOOK },
})

-- A crashed linked driver whose pid was reused: not this Claude's session any more.
local crashed_driver = record(REUSED.pid, { address = SOCK_C, role = "driver" })
expect_unlinked_deny("CODRIVER_STATE_FILE on a crashed driver, pid reused", EDIT, {
  env = { CLAUDE_PROJECT_DIR = SUB, CODRIVER_STATE_FILE = crashed_driver },
})
vim.fn.delete(crashed_driver)

-- A live Neovim whose record was deleted (after :CodriverStop): today's
-- indeterminate deny, from the linked path, without the unlinked note.
clear_records()
local stopped_reason = run("linked, record deleted", EDIT, {
  env = { CLAUDE_PROJECT_DIR = SUB, CODRIVER_STATE_FILE = ("%s/%d.json"):format(STATE_DIR, A.pid) },
})
harness.expect(stopped_reason ~= nil, "a live linked Neovim with no record must still deny")
harness.expect_contains(stopped_reason, "role could not be determined", "the post-:CodriverStop deny is indeterminate")
harness.expect_not_contains(stopped_reason, NOTE, "the post-:CodriverStop deny is linked, not unlinked")

-- ---------------------------------------------------------------------------
-- Claude's directory: CLAUDE_PROJECT_DIR, then payload cwd, never process cwd
-- ---------------------------------------------------------------------------

clear_records()
record(A.pid, { address = SOCK_A })
local with_cwd = vim.tbl_extend("force", EDIT, { cwd = SUB })
expect_unlinked_deny("payload cwd inside the project", with_cwd)
expect_allow("process cwd inside the project, nothing else", EDIT, { cwd = SUB })

-- ---------------------------------------------------------------------------
-- Forced raises: after a match fails closed, inside scan/match fails open
-- ---------------------------------------------------------------------------

local function wrapper(name, module, patch)
  local path = ("%s/%s.lua"):format(ROOT, name)
  harness.write(
    path,
    ([[
local root = %q
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
package.preload[%q] = function()
  local real = dofile(root .. "/lua/" .. %q .. ".lua")
  %s
  return real
end
dofile(root .. "/scripts/codriver-hook.lua")
]]):format(harness.repo_root, module, module:gsub("%.", "/"), patch)
  )
  return { "nvim", "--clean", "-l", path }
end

local RAISING_DECIDE = wrapper(
  "raising_decide",
  "codriver.hook.decision",
  "real.decide_unlinked = function() error('forced by unlinked_guard_check') end"
)
local RAISING_SCAN =
  wrapper("raising_scan", "codriver.hook.state", "real.scan = function() error('forced by unlinked_guard_check') end")

clear_records()
record(A.pid, { address = SOCK_A })
expect_unlinked_deny("decide_unlinked raises after a navigator match", EDIT, { env = IN_SUB, cmd = RAISING_DECIDE })
expect_allow("state.scan() raises with a live navigator record", EDIT, { env = IN_SUB, cmd = RAISING_SCAN })

-- ---------------------------------------------------------------------------
-- TCP addresses (connectable uses tcp for host:port, pipe otherwise)
-- ---------------------------------------------------------------------------

local TCP_ADDRESS = "127.0.0.1:" .. free_port()
local D = spawn_nvim(TCP_ADDRESS)
clear_records()
record(D.pid, { address = TCP_ADDRESS })
expect_unlinked_deny("navigator listening on host:port", EDIT, { env = IN_SUB })
D:kill(9)

-- ---------------------------------------------------------------------------
-- c-10: a record published under NVIM_APPNAME=foo is found without it
-- ---------------------------------------------------------------------------

clear_records()
local SOCK_E = ROOT .. "/e.sock"
local publish = ([[lua package.path = %q .. "/lua/?.lua;" .. package.path
local s = require("codriver.hook.state")
s.publish({ role = "navigator", address = vim.v.servername })
s.set_serving(%q)]]):format(harness.repo_root, P)
local E = spawn_nvim(SOCK_E, { env = { NVIM_APPNAME = "foo" }, extra = { "-c", publish } })
local e_path = ("%s/%d.json"):format(STATE_DIR, E.pid)
harness.expect(
  vim.wait(5000, function()
    local rec = state.read(e_path)
    return rec ~= nil and rec.project_dir == P
  end, 50),
  "the NVIM_APPNAME=foo Neovim never published its record into %s",
  STATE_DIR
)
expect_unlinked_deny("record published under NVIM_APPNAME=foo", EDIT, { env = IN_SUB })
E:kill(9)

-- ---------------------------------------------------------------------------
-- The hook's own fallback text mirrors UNLINKED_NOTE verbatim
-- ---------------------------------------------------------------------------

-- Compared for equality, not containment: a reworded UNLINKED_NOTE that still
-- appeared somewhere in the hook (or a mirror that grew a suffix) must fail.
local source = table.concat(vim.fn.readfile(HOOK), "\n")
local mirrored = source:match('\nlocal UNLINKED_NOTE = "([^"\n\\]*)"\n')
harness.expect(mirrored ~= nil, "scripts/codriver-hook.lua has no one-line, escape-free local UNLINKED_NOTE literal")
harness.expect_eq(
  mirrored,
  NOTE,
  "scripts/codriver-hook.lua's mirrored fallback must equal UNLINKED_NOTE byte-for-byte"
)

clear_records()
kill_all()

harness.ok(
  "an unlinked Claude is held to every live codriver session whose project contains it — navigator denies with "
    .. "the unlinked note, driver allows, most restrictive wins — and is left alone when nothing live matches "
    .. "(crashed, dead, corrupt, unreadable, no project_dir, sibling dir); linked sessions decide alone"
)
