-- Headless navigator dross-planning check — run under real Neovim by
-- `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/enforcement_dross_check.lua
--
-- The end-to-end half of hook_decision_spec.lua's "navigator dross planning"
-- block: the real entrypoint, a real project root taken from
-- CLAUDE_PROJECT_DIR, and a real symlink on disk. The unit spec fakes
-- realpath; this proves the entrypoint's realpath is the one wired in.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local state = require("codriver.hook.state")

local STATE_HOME = harness.sandbox_root .. "/state"
vim.fn.mkdir(STATE_HOME, "p", tonumber("700", 8))
vim.env.XDG_STATE_HOME = STATE_HOME

-- A throwaway project: .dross/phases/01-ingest/ plus internal/, and a
-- symlink inside .dross/ that points back out at internal/.
local PROJECT = harness.sandbox_root .. "/project"
vim.fn.mkdir(PROJECT .. "/.dross/phases/01-ingest", "p")
vim.fn.mkdir(PROJECT .. "/.dross/gate", "p")
vim.fn.mkdir(PROJECT .. "/internal", "p")
local LINK = PROJECT .. "/.dross/phases/01-ingest/link"
harness.expect(vim.uv.fs_symlink(PROJECT .. "/internal", LINK), "could not create the escape symlink %s", LINK)

---@param tool string
---@param tool_input table
---@return { code: integer, stdout: string }, table|nil
local function run(tool, tool_input)
  vim.fn.delete(state.path())
  state.publish({ role = "navigator" })
  local result = harness.run_hook({
    hook_event_name = "PreToolUse",
    tool_name = tool,
    tool_input = tool_input,
    cwd = PROJECT,
  }, { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = PROJECT })
  local decoded = nil
  if result.stdout and result.stdout ~= "" then
    local ok, parsed = pcall(vim.json.decode, result.stdout)
    decoded = ok and parsed or nil
  end
  return result, decoded
end

local function expect_allow(tool, tool_input, label)
  local result = run(tool, tool_input)
  harness.expect_eq(result.code, 0, label .. ": must exit 0")
  harness.expect_eq(result.stdout, "", label .. ": must be allowed (silent) while navigator")
end

local function expect_deny(tool, tool_input, label, rule)
  local result, decoded = run(tool, tool_input)
  harness.expect_eq(result.code, 0, label .. ": must exit 0")
  local reason = type(decoded) == "table"
    and type(decoded.hookSpecificOutput) == "table"
    and decoded.hookSpecificOutput.permissionDecision == "deny"
    and decoded.hookSpecificOutput.permissionDecisionReason
  harness.expect(type(reason) == "string", "%s: expected a deny, got stdout: %s", label, result.stdout)
  harness.expect(reason:find(rule, 1, true) ~= nil, "%s: reason must name %q, got: %s", label, rule, reason)
end

-- Writes: .dross/ yes, .dross/gate/ never, and no escape by .. or symlink.
expect_allow("Write", { file_path = PROJECT .. "/.dross/phases/01-ingest/spec.toml" }, "Write spec.toml")
expect_allow("Edit", { file_path = ".dross/phases/01-ingest/spec.toml" }, "relative Edit spec.toml")
expect_deny("Write", { file_path = PROJECT .. "/.dross/gate/green.json" }, "Write green.json", ".dross/gate/")
expect_deny("Write", { file_path = PROJECT .. "/.dross/local.toml" }, "Write local.toml", ".dross/local.toml")
expect_deny("Write", { file_path = PROJECT .. "/.dross/../internal/x.go" }, "Write via ..", "only under .dross/")
expect_deny("Write", { file_path = LINK .. "/x.go" }, "Write via symlink", "only under .dross/")
expect_deny("Write", { file_path = PROJECT .. "/internal/x.go" }, "Write internal/x.go", "only under .dross/")

-- Bash: planning dross calls yes, driver-only and chained ones no.
expect_allow("Bash", { command = "dross rule show" }, "dross rule show")
expect_allow("Bash", { command = 'dross phase create "01-ingest"' }, "dross phase create")
expect_allow("Bash", { command = "ls -R .dross" }, "ls -R .dross")
expect_deny("Bash", { command = "dross execute begin 01-ingest" }, "dross execute", "dross execute is driver-only")
expect_deny("Bash", { command = "dross rule show && touch x" }, "chained dross", "must run alone")
expect_deny("Bash", { command = "find . -delete" }, "find -delete", "find -delete")

harness.expect_eq(vim.fn.filereadable(PROJECT .. "/x"), 0, "no decision may have run the command it judged")

harness.ok(
  "through the real entrypoint, a navigator may write under .dross/ but not .dross/gate/, .dross/local.toml, "
    .. "or out through .. or a real symlink, and may run planning dross calls but not driver-only or chained ones"
)
