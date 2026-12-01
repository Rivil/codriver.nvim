-- The unlinked guard against a real codriver session — run under real Neovim by
-- `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/unlinked_e2e_check.lua
--
-- No hand-written records here: this process runs the real codriver.setup()
-- and session.ensure_server(), so the record the hook reads is exactly the one
-- the plugin publishes. The hook runs as an unlinked Claude would — an empty
-- CODRIVER_STATE_FILE, CLAUDE_PROJECT_DIR set to the directory the session
-- armed — and this proves the fields the plugin writes are the ones the hook
-- reads (c-1, c-4).

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

-- Pinned before anything arms: ensure_server() installs the hooks into
-- vim.fn.getcwd(), and mise's test-nvim task launches every check from the
-- repo root, whose own .claude/settings.local.json this must never touch.
local PROJECT = harness.sandbox_root .. "/project"
local ELSEWHERE = harness.sandbox_root .. "/elsewhere"
vim.fn.mkdir(PROJECT, "p")
vim.fn.mkdir(ELSEWHERE, "p")
vim.fn.chdir(PROJECT)

local provider = {
  setup = function() end,
  open = function() end,
  close = function() end,
  simple_toggle = function() end,
  focus_toggle = function() end,
  get_active_bufnr = function()
    return nil
  end,
  is_available = function()
    return true
  end,
}

local codriver = require("codriver")
local decision = require("codriver.hook.decision")
local role = require("codriver.role")
local session = require("codriver.session")

local NOTE = decision.UNLINKED_NOTE
local HOOK = harness.repo_root .. "/scripts/codriver-hook.lua"
local EDIT = { tool_name = "Edit", tool_input = { file_path = PROJECT .. "/x.lua" }, session_id = "e2e" }

---Run the hook as an unlinked Claude in PROJECT. CODRIVER_STATE_FILE is set
---to the empty string through env(1), so it cannot be mistaken for unset.
---
---Spawned with vim.system()'s async form plus vim.wait(), as in
---enforcement_notify_check.lua: the hook connects back into this process (the
---live Neovim it is checking), and that connection is never accepted while
---this process is blocked in :wait().
---@param name string
---@return string|nil reason the deny reason, nil when allowed
local function run(name)
  local done, obj = false, nil
  vim.system(
    { "env", "CODRIVER_STATE_FILE=", "CLAUDE_PROJECT_DIR=" .. PROJECT, "nvim", "--clean", "-l", HOOK },
    { text = true, stdin = vim.json.encode(EDIT) },
    function(result)
      obj = result
      done = true
    end
  )
  vim.wait(10000, function()
    return done
  end, 20)
  harness.expect(done, "%s: the hook subprocess did not complete within the 10s budget", name)
  harness.expect_eq(obj.code, 0, name .. ": the hook must exit 0 (stderr: " .. tostring(obj.stderr) .. ")")
  if obj.stdout == "" then
    return nil
  end
  local ok, doc = pcall(vim.json.decode, obj.stdout)
  harness.expect(
    ok and type(doc) == "table" and type(doc.hookSpecificOutput) == "table",
    "%s: stdout must be empty or exactly one JSON document, got %s",
    name,
    obj.stdout
  )
  return doc.hookSpecificOutput.permissionDecisionReason or ""
end

local function expect_deny(name)
  local reason = run(name)
  harness.expect(reason ~= nil, "%s: expected the unlinked Claude's Edit to be denied, got an allow", name)
  harness.expect_contains(reason, NOTE, name .. ": the deny must carry UNLINKED_NOTE")
end

local function expect_allow(name)
  local reason = run(name)
  harness.expect(reason == nil, "%s: expected an allow (empty stdout), got a deny: %s", name, tostring(reason))
end

codriver.setup({ claudecode = { terminal = { provider = provider } } })

-- 1. setup() alone publishes a record, but no project_dir: codriver loaded is
-- not a session (liveness_means_session_running).
expect_allow("setup() without ensure_server()")

-- 2. The session starts: the navigator now holds the unlinked Claude.
local started = session.ensure_server()
harness.expect(started.started, "ensure_server() did not start the server: %s", tostring(started.error))
expect_deny("navigator session running")

-- 3. The role governs, and survives the republish a flip makes.
role.set("driver")
expect_allow("role flipped to driver")
role.set("navigator")
expect_deny("role flipped back to navigator")

-- 4. project_dir is fixed for the session: :cd elsewhere changes nothing.
vim.fn.chdir(ELSEWHERE)
expect_deny(":cd to an unrelated dir after start")

-- 5. Nor does a second ensure_server() from there — what :Codriver does — even
-- though it re-arms the hooks in the new cwd.
local again = session.ensure_server()
harness.expect(again.already_running, "the second ensure_server() should find the session already running")
expect_deny(":cd then a second ensure_server()")

-- 6. Stopped: no session, no guard.
local stopped = session.stop()
harness.expect(stopped.stopped, "session.stop() did not stop the session: %s", tostring(stopped.error))
expect_allow("session stopped")

harness.ok(
  "against a real codriver session an unlinked Claude is allowed before :CodriverStart, denied with the unlinked "
    .. "note while the navigator serves the project — through role flips, :cd and a re-arming ensure_server() — "
    .. "allowed as driver, and allowed again once the session stops"
)
