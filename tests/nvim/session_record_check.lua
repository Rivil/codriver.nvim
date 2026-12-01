-- The published record across a session's life — run under real Neovim by
-- `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/session_record_check.lua
--
-- The unlinked guard counts a Neovim as live only while its codriver session
-- is running (liveness_means_session_running), and reads the project it
-- serves from the record's `project_dir`. So the record has to carry
-- `address` from setup() on, gain `project_dir` exactly when the real
-- vendored server goes from stopped to started, keep it through role flips
-- and `:cd`, and lose it — with the whole record — on stop (c-1, c-4).
-- session_spec.lua drives the same transitions against a fake vendor; this is
-- what keeps that fake honest about the real one.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local TEST_COMMAND = "mise run test"
local BASH_ALLOW = { heads = { "foo" }, git_subcommands = { "stash" } }
local WRITE_ALLOW = { "notes" }

-- Pinned before setup(): ensure_server() arms the hooks in vim.fn.getcwd(),
-- and mise's test-nvim task launches every check from the repo root, whose
-- own .claude/settings.local.json this must never touch.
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
local role = require("codriver.role")
local session = require("codriver.session")
local state = require("codriver.hook.state")

codriver.setup({
  test_command = TEST_COMMAND,
  bash_allow = BASH_ALLOW,
  write_allow = WRITE_ALLOW,
  claudecode = { terminal = { provider = provider } },
})

---The on-disk record, failing the check when there is none.
---@param when string
---@return table
local function record(when)
  local read = state.read(state.path())
  harness.expect(read ~= nil, "no readable state record %s", when)
  return read
end

---@param read table
---@param when string
local function expect_config(read, when)
  harness.expect_eq(read.test_command, TEST_COMMAND, "test_command " .. when)
  harness.expect_eq(
    read.bash_allow and read.bash_allow.heads and read.bash_allow.heads[1],
    "foo",
    "bash_allow " .. when
  )
  harness.expect_eq(read.write_allow and read.write_allow[1], "notes", "write_allow " .. when)
  harness.expect(
    type(read.address) == "string" and read.address ~= "",
    "the record %s carries no address: %s",
    when,
    vim.inspect(read.address)
  )
end

-- ------------------------------------------------------- setup, no session ---
-- codriver loaded is not a session: an editor merely open in the repo must
-- not restrict a plain Claude there.

local idle = record("after setup()")
harness.expect(
  type(idle.address) == "string" and idle.address ~= "",
  "setup() published no address: %s",
  vim.inspect(idle.address)
)
harness.expect_eq(idle.project_dir, nil, "project_dir before any session started")

-- ------------------------------------------------------------ first start ---

local armed_dir = vim.fn.getcwd()
local started = session.ensure_server()
harness.expect(started.started == true, "ensure_server() did not start the server: %s", vim.inspect(started))

local serving = record("after ensure_server()")
harness.expect_eq(serving.project_dir, armed_dir, "project_dir after the server started")
harness.expect_eq(
  vim.fn.filereadable(serving.project_dir .. "/.claude/settings.local.json"),
  1,
  "project_dir does not name the directory arm() wrote .claude/settings.local.json into"
)
expect_config(serving, "after ensure_server()")

-- ------------------------------------------------------- while it is running ---

role.set("driver")
local flipped = record('after role.set("driver")')
harness.expect_eq(flipped.role, "driver", "role after the handover")
harness.expect_eq(flipped.project_dir, armed_dir, "project_dir after the handover republish")
expect_config(flipped, "after the handover republish")

vim.cmd.cd(ELSEWHERE)
harness.expect_eq(record("after :cd").project_dir, armed_dir, "project_dir after :cd — it is fixed for the session")

-- already_running re-arms in the new cwd, and still must not move the project.
local again = session.ensure_server()
harness.expect(again.already_running == true, "the second ensure_server() was not already_running")
harness.expect_eq(
  vim.fn.filereadable(ELSEWHERE .. "/.claude/settings.local.json"),
  1,
  "the already_running ensure_server() did not re-arm in the new cwd"
)
harness.expect_eq(
  record("after an already_running ensure_server()").project_dir,
  armed_dir,
  "project_dir after an already_running ensure_server() in another cwd"
)

-- -------------------------------------------------------------------- stop ---

harness.expect(session.stop().stopped == true, "stop() did not stop the session")
harness.expect_eq(vim.fn.filereadable(state.path()), 0, "stop() left the state record behind")
harness.expect_eq(
  require("codriver.vendor.claudecode").state.server,
  nil,
  "the vendored stop() left state.server set — the next ensure_server() would read already_running"
)

-- ----------------------------------------------------------------- restart ---
-- Nothing republishes between stop and start unless the role changes, so the
-- start itself has to bring the record back — in-memory role included.

vim.fn.chdir(PROJECT)
local restarted = session.ensure_server()
harness.expect(restarted.started == true, "ensure_server() after stop() did not restart: %s", vim.inspect(restarted))

local back = record("after the restart")
harness.expect_eq(back.role, "driver", "role after the restart — the in-memory role was not republished")
harness.expect_eq(back.project_dir, armed_dir, "project_dir after the restart")
expect_config(back, "after the restart")

harness.expect(session.stop().stopped == true, "the final stop() did not stop the session")
vim.fn.chdir(harness.repo_root)

harness.ok(
  "setup() publishes address without project_dir; the record gains the armed project_dir only when the server "
    .. "starts, keeps it through a handover, :cd and an already_running re-arm, is removed on stop, and a restart "
    .. "republishes it with the in-memory role"
)
