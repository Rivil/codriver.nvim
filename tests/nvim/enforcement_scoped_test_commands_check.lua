-- Project-scoped test commands through the real hook — run under real Neovim
-- by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/enforcement_scoped_test_commands_check.lua
--
-- A test_commands.lua entry scoped to a project must be allowed exactly while
-- the codriver session serves that project, and refused — saying it is scoped
-- elsewhere — before :CodriverStart and in any other project. Plain entries and
-- opts.test_command apply everywhere. Edits to the file take effect on the next
-- :CodriverStart and not before, and a malformed reload drops the file's
-- entries while opts.test_command keeps working (c-1, c-2, c-3, c-10;
-- reload_timing, malformed_file).

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

-- Pinned before setup(): ensure_server() arms the hooks in vim.fn.getcwd(), and
-- this check must never arm the developer's own repository.
local PROJECT = harness.sandbox_root .. "/project"
local OTHER = harness.sandbox_root .. "/other"
vim.fn.mkdir(PROJECT, "p")
vim.fn.mkdir(OTHER, "p")
vim.fn.chdir(PROJECT)

local TEST_COMMAND = "mise run test"
local PLAIN = "make lint-everywhere"
local SCOPED = "make check-project"
local ADDED = "make check-added"

local FILE = harness.sandbox_root .. "/config/codriver/test_commands.lua"
vim.fn.mkdir(vim.fn.fnamemodify(FILE, ":h"), "p")

---@param extra string|nil one more entry line, verbatim
local function write_file(extra)
  harness.write(
    FILE,
    table.concat({
      "return {",
      ("  %q,"):format(PLAIN),
      ("  { command = %q, projects = { %q } },"):format(SCOPED, PROJECT),
      extra or "",
      "}",
    }, "\n")
  )
end
write_file()

-- Every notify, so a reload's ERROR can be counted. Recorded, not forwarded:
-- under `-l`, an ERROR echoed while vim.cmd() runs a command comes back out of
-- vim.cmd() as a Lua error once the command has finished.
local notified = {}
local real_notify = vim.notify
vim.notify = function(msg, level)
  table.insert(notified, { msg = tostring(msg), level = level })
end

---ERROR notifies naming the test-commands file since `from`.
---@param from integer
---@return integer
local function file_errors_since(from)
  local n = 0
  for i = from + 1, #notified do
    local entry = notified[i]
    if entry.level == vim.log.levels.ERROR and entry.msg:find(FILE, 1, true) then
      n = n + 1
    end
  end
  return n
end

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
local role = require("codriver.role")
local state = require("codriver.hook.state")

codriver.setup({
  test_command = TEST_COMMAND,
  test_commands_file = FILE,
  claudecode = { terminal = { provider = provider } },
})

harness.expect_eq(file_errors_since(0), 0, "a valid test_commands.lua raised an ERROR at setup()")

---The real hook's verdict on `command` for this Neovim's live record.
---@param command string
---@return { allow: boolean, reason: string|nil, stdout: string }
local function verdict(command)
  local result = harness.run_hook({
    hook_event_name = "PreToolUse",
    tool_name = "Bash",
    tool_input = { command = command },
  }, { CODRIVER_STATE_FILE = state.path() })
  harness.expect_eq(result.code, 0, "the hook exited non-zero for " .. command .. ": " .. tostring(result.stderr))
  if result.stdout == nil or result.stdout == "" then
    return { allow = true, stdout = "" }
  end
  local ok, decoded = pcall(vim.json.decode, result.stdout)
  local out = ok and type(decoded) == "table" and decoded.hookSpecificOutput or {}
  return {
    allow = out.permissionDecision ~= "deny",
    reason = out.permissionDecisionReason,
    stdout = result.stdout,
  }
end

---@param command string
---@param when string
local function expect_allowed(command, when)
  local v = verdict(command)
  harness.expect(v.allow, "%s must be allowed %s, got: %s", command, when, v.stdout)
end

---@param command string
---@param when string
---@param scoped_elsewhere boolean the refusal must say the command is scoped to other projects
local function expect_refused(command, when, scoped_elsewhere)
  local v = verdict(command)
  harness.expect(not v.allow, "%s must be refused %s", command, when)
  if scoped_elsewhere then
    harness.expect_contains(
      v.reason or "",
      "scoped to other projects",
      command .. " refused " .. when .. " must say it is scoped elsewhere"
    )
  end
end

-- ------------------------------------------------- before :CodriverStart ---
-- No session project yet: the scoped entry is elsewhere, plain ones apply.

expect_refused(SCOPED, "before :CodriverStart", true)
expect_allowed(PLAIN, "before :CodriverStart")
expect_allowed(TEST_COMMAND, "before :CodriverStart")

-- ----------------------------------------------- serving the project ---

vim.cmd("CodriverStart")
expect_allowed(SCOPED, "while the session serves its project")
expect_allowed(PLAIN, "while the session serves its project")
expect_allowed(TEST_COMMAND, "while the session serves its project")

-- A handover republish must keep the resolved list, not drop it.
role.set("driver")
role.set("navigator")
local after_handover = state.read(state.path())
harness.expect(
  after_handover and vim.tbl_contains(after_handover.test_commands or {}, SCOPED),
  "the handover republish dropped test_commands: %s",
  vim.inspect(after_handover and after_handover.test_commands)
)
expect_allowed(SCOPED, "after a role handover")

-- ------------------------------------------------------------- reload ---
-- An edit is not live: only the next :CodriverStart reads it.

write_file(("  %q,"):format(ADDED))
expect_refused(ADDED, "after editing the file but before :CodriverStart", false)
harness.expect(
  not vim.tbl_contains(codriver.config.test_commands, ADDED),
  "M.config picked up an edit before :CodriverStart"
)

vim.cmd("CodriverStart")
expect_allowed(ADDED, "after :CodriverStart re-read the edited file")
expect_allowed(SCOPED, "after :CodriverStart re-read the edited file")
harness.expect(
  vim.tbl_contains(codriver.config.test_commands, ADDED),
  "M.config does not hold the reloaded entries: %s",
  vim.inspect(codriver.config.test_commands)
)

-- A malformed reload: one ERROR, the file's entries gone, opts.test_command kept.
harness.write(FILE, 'return { ("x"):upper() }')
local before_bad = #notified
vim.cmd("CodriverStart")
harness.expect_eq(file_errors_since(before_bad), 1, "ERROR notifies naming the file after a malformed reload")
expect_refused(SCOPED, "after a malformed reload in its own project", false)
expect_refused(ADDED, "after a malformed reload", false)
expect_allowed(TEST_COMMAND, "after a malformed reload")
harness.expect(codriver.config.test_commands_error ~= nil, "M.config carries no load error after a malformed reload")

-- ------------------------------------------------ serving another project ---

write_file()
vim.cmd("CodriverStop")
vim.fn.chdir(OTHER)
vim.cmd("CodriverStart")
expect_refused(SCOPED, "while the session serves a different project", true)
expect_allowed(PLAIN, "while the session serves a different project")
expect_allowed(TEST_COMMAND, "while the session serves a different project")

vim.cmd("CodriverStop")
vim.notify = real_notify

harness.ok(
  "a test_commands.lua entry scoped to the session project is allowed by the real hook after :CodriverStart and "
    .. "refused as scoped elsewhere before it and in another project; plain entries and opts.test_command apply "
    .. "everywhere; a handover keeps the list; edits apply on the next :CodriverStart only, and a malformed reload "
    .. "raises one ERROR and drops the file's entries while opts.test_command still runs"
)
