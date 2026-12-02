-- The prompt context follows the role live — run under real Neovim by
-- `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/prompt_role_flip_check.lua
--
-- A real setup() session in this very process, never re-run: the real
-- :CodriverHandover and :CodriverTakeback commands flip the role, and the very
-- next prompt hook run must name the new one (c-6). Any caching of the role —
-- in the hook, the record or the context builder — fails this.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local prompt_context = require("codriver.hook.prompt_context")
local state = require("codriver.hook.state")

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
require("codriver").setup({
  test_command = "mise run test",
  claudecode = { terminal = { provider = provider } },
})

local P = harness.sandbox_root .. "/work/app"
vim.fn.mkdir(P, "p")
local LIVE_ENV = { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P }
local PAYLOAD = {
  hook_event_name = "UserPromptSubmit",
  session_id = "s1",
  prompt = "next?",
  cwd = P,
  transcript_path = harness.sandbox_root .. "/claude/projects/app/s1.jsonl",
}

---@param what string
---@return string
local function context(what)
  local result = harness.run_prompt_hook(PAYLOAD, LIVE_ENV)
  harness.expect_eq(result.code, 0, what .. ": exit code")
  local ok, doc = pcall(vim.json.decode, result.stdout)
  harness.expect(
    ok and type(doc) == "table" and type(doc.hookSpecificOutput) == "table",
    "%s: expected one UserPromptSubmit document, got %q",
    what,
    result.stdout
  )
  return doc.hookSpecificOutput.additionalContext
end

local first = context("fresh session")
harness.expect_contains(first, "you are the navigator", "a fresh session's context")

vim.cmd("CodriverHandover")
local handed = context("after :CodriverHandover")
harness.expect_eq(handed, prompt_context.DRIVER_TEXT, "the first prompt after :CodriverHandover")

vim.cmd("CodriverTakeback")
local taken = context("after :CodriverTakeback")
harness.expect_contains(taken, "you are the navigator", "the first prompt after :CodriverTakeback")
harness.expect_eq(taken, first, "the navigator context after :CodriverTakeback matches the original")

vim.cmd("CodriverHandover")
harness.expect_eq(context("second :CodriverHandover"), prompt_context.DRIVER_TEXT, "a second handover")

harness.ok(
  "the prompt context names navigator in a fresh session, driver on the first prompt after :CodriverHandover and "
    .. "navigator again after :CodriverTakeback, with no re-setup in between"
)
