-- The prompt context and the tool hook agree, end to end — run under real
-- Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/navigator_parity_check.lua
--
-- A real :CodriverStart arms a project whose path carries ".", "_", a space
-- and non-ASCII, beside a user's own UserPromptSubmit hook. The UserPromptSubmit
-- command is then read back from settings.local.json and run exactly as Claude
-- Code would (through the shell), and every location and command the context
-- it prints presents as allowed is replayed through the real PreToolUse hook:
-- each must print nothing. Listing and enforcement run in two different
-- processes here, so any drift between them fails this check (c-5, c-10).
-- With a user-settings autoMemoryDirectory the memory dir listed must be that
-- one, the dir the hook allows — not one re-derived from the transcript (c-8).

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local prompt_context = require("codriver.hook.prompt_context")
local state = require("codriver.hook.state")

local ROOT = harness.sandbox_root
local TEST_COMMAND = "mise run test"

local P = ROOT .. "/work/my.proj_x é日本"
vim.fn.mkdir(P .. "/.dross", "p")
vim.fn.mkdir(P .. "/notes", "p")
vim.fn.mkdir(P .. "/lua", "p")

local SLUG_DIR = ROOT .. "/claude/projects/-work-my-proj-x"
local TRANSCRIPT = SLUG_DIR .. "/s1.jsonl"
local MEM = SLUG_DIR .. "/memory"
harness.write(TRANSCRIPT, "")

local SETTINGS_PATH = P .. "/.claude/settings.local.json"
local USER_PROMPT_ENTRY = { hooks = { { type = "command", command = "~/bin/my-prompt.sh" } } }
harness.write(SETTINGS_PATH, vim.json.encode({ hooks = { UserPromptSubmit = { USER_PROMPT_ENTRY } } }))

-- ---------------------------------------------------------------------------
-- A real session, armed in the project
-- ---------------------------------------------------------------------------

vim.fn.chdir(P)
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
  test_command = TEST_COMMAND,
  write_allow = { "notes" },
  claudecode = { terminal = { provider = provider } },
})
vim.cmd("CodriverStart")

local ENV = { CODRIVER_STATE_FILE = state.path(), CLAUDE_PROJECT_DIR = P }

-- ---------------------------------------------------------------------------
-- 1. The registered prompt command, read back from disk (c-9)
-- ---------------------------------------------------------------------------

local settings = vim.json.decode(table.concat(vim.fn.readfile(SETTINGS_PATH), "\n"))
local prompt_command, user_kept = nil, false
for _, entry in ipairs(settings.hooks.UserPromptSubmit or {}) do
  local cmd = entry.hooks and entry.hooks[1] and entry.hooks[1].command or ""
  if cmd:find("codriver-prompt-hook.lua", 1, true) then
    harness.expect(prompt_command == nil, "more than one codriver UserPromptSubmit entry")
    prompt_command = cmd
  elseif vim.deep_equal(entry, USER_PROMPT_ENTRY) then
    user_kept = true
  end
end
harness.expect(prompt_command ~= nil, "no codriver UserPromptSubmit entry after arm(): %s", vim.inspect(settings))
harness.expect(user_kept, "the user's own UserPromptSubmit entry did not survive arm()")
local script_path = prompt_command:match("^nvim %-%-clean %-l (.+)$")
harness.expect(
  script_path ~= nil and vim.fn.filereadable(script_path) == 1,
  "the registered prompt command names no script on disk: %q",
  prompt_command
)

---Run as Claude Code runs a hook command: through the shell, verbatim.
---@param env table
---@return string context
local function prompt_context_for(env)
  local result = harness.run({ "sh", "-c", prompt_command }, {
    env = env,
    stdin = vim.json.encode({
      hook_event_name = "UserPromptSubmit",
      session_id = "s1",
      prompt = "what next?",
      cwd = P,
      transcript_path = TRANSCRIPT,
    }),
  })
  harness.expect_eq(result.code, 0, "the registered prompt command's exit code")
  local ok_doc, doc = pcall(vim.json.decode, result.stdout)
  harness.expect(
    ok_doc and type(doc) == "table" and type(doc.hookSpecificOutput) == "table",
    "the registered prompt command printed no UserPromptSubmit document: %q (stderr %q)",
    result.stdout,
    result.stderr
  )
  local text = doc.hookSpecificOutput.additionalContext
  harness.expect_contains(text, "you are the navigator", "the registered command's context")
  return text
end

local context = prompt_context_for(ENV)

-- ---------------------------------------------------------------------------
-- Parse what the context presents
-- ---------------------------------------------------------------------------

---@param heading string
---@param text string|nil the context to read; defaults to the first run's
---@return string[]
local function section(heading, text)
  local out, inside = {}, false
  for _, line in ipairs(vim.split(text or context, "\n", { plain = true })) do
    if line == heading then
      inside = true
    elseif inside then
      if line:sub(1, 2) ~= "- " then
        break
      end
      table.insert(out, line)
    end
  end
  return out
end

---@param line string
---@return string[]
local function spans(line)
  local out = {}
  for s in line:gmatch("`([^`]*)`") do
    table.insert(out, s)
  end
  return out
end

---@param line string
---@param prefix string
---@return string|nil
local function after(line, prefix)
  if line:sub(1, #prefix) == prefix then
    return line:sub(#prefix + 1)
  end
  return nil
end

local locations = {}
for _, line in ipairs(section(prompt_context.WRITES_HEADING)) do
  table.insert(locations, spans(line)[1])
end
local refused = {}
for _, line in ipairs(section(prompt_context.REFUSED_HEADING)) do
  vim.list_extend(refused, spans(line))
end

local commands = {}
for _, line in ipairs(section(prompt_context.SHELL_HEADING)) do
  local groups = after(line, prompt_context.DROSS_GROUPS_PREFIX)
  local verbs = after(line, prompt_context.DROSS_VERBS_PREFIX)
  if groups then
    for group in groups:gmatch("[^, ]+") do
      table.insert(commands, "dross " .. group)
    end
  elseif verbs then
    for entry in verbs:gmatch("[^;]+") do
      local group, list = entry:match("^%s*(%S+)%s+(%S+)%s*$")
      harness.expect(group ~= nil, "unparsable dross verbs entry %q", entry)
      for verb in list:gmatch("[^|]+") do
        table.insert(commands, "dross " .. group .. " " .. verb)
      end
    end
  elseif not after(line, prompt_context.DROSS_DRIVER_ONLY_PREFIX) then
    vim.list_extend(commands, spans(line))
  end
end

harness.expect(#locations >= 3, "expected .dross/, memory and notes to be listed, got %s", vim.inspect(locations))
harness.expect(#commands > 20, "expected the shell and dross lists, got %s", vim.inspect(commands))

-- ---------------------------------------------------------------------------
-- 2. Every listed location and command passes the real PreToolUse hook
-- ---------------------------------------------------------------------------

---@param tool_name string
---@param tool_input table
---@param env table|nil defaults to ENV
---@return { code: integer, stdout: string }
local function pre_tool(tool_name, tool_input, env)
  return harness.run_hook({
    hook_event_name = "PreToolUse",
    session_id = "s1",
    cwd = P,
    transcript_path = TRANSCRIPT,
    tool_name = tool_name,
    tool_input = tool_input,
  }, env or ENV)
end

for _, location in ipairs(locations) do
  local target = (location:sub(-1) == "/" and location or location .. "/") .. "parity-probe.md"
  local run = pre_tool("Write", { file_path = target, content = "probe\n" })
  harness.expect_eq(run.code, 0, "Write " .. target .. ": exit code")
  harness.expect_eq(run.stdout, "", "listed write location " .. location .. " must be allowed by the hook")
end

for _, command in ipairs(commands) do
  local run = pre_tool("Bash", { command = command })
  harness.expect_eq(run.code, 0, "Bash " .. command .. ": exit code")
  harness.expect_eq(run.stdout, "", "listed command `" .. command .. "` must be allowed by the hook")
end

-- And what the context names as refused is refused.
for _, path in ipairs(refused) do
  local target = path:sub(-1) == "/" and path .. "green.json" or path
  harness.expect(
    pre_tool("Write", { file_path = target, content = "x" }).stdout ~= "",
    "%s is listed as refused but the hook allows it",
    target
  )
end

-- ---------------------------------------------------------------------------
-- 3. c-8: the memory dir beside the transcript, in the special-char project
-- ---------------------------------------------------------------------------

harness.expect_contains(context, "`" .. MEM .. "/`", "the context's memory location")
harness.expect_eq(pre_tool("Write", { file_path = MEM .. "/x.md", content = "m" }).stdout, "", "memory write")
harness.expect_eq(
  pre_tool("Write", { file_path = P .. "/.dross/plan.md", content = "p" }).stdout,
  "",
  ".dross/plan.md write"
)
harness.expect(
  pre_tool("Write", { file_path = P .. "/lua/x.lua", content = "x" }).stdout ~= "",
  "a project code write must still be refused while navigator"
)

-- ---------------------------------------------------------------------------
-- 4. c-8: a user-settings autoMemoryDirectory is the memory dir listed, and
--    the one the hook allows
-- ---------------------------------------------------------------------------

local AUTO_CFG = ROOT .. "/cfg auto"
local AUTO_MEM = ROOT .. "/auto mem é"
harness.write(AUTO_CFG .. "/settings.json", vim.json.encode({ autoMemoryDirectory = AUTO_MEM }))
local AUTO_ENV = vim.tbl_extend("force", ENV, { CLAUDE_CONFIG_DIR = AUTO_CFG })
local auto_context = prompt_context_for(AUTO_ENV)

local memory_listed = {}
for _, line in ipairs(section(prompt_context.WRITES_HEADING, auto_context)) do
  if line:find("Claude memory directory", 1, true) then
    table.insert(memory_listed, spans(line)[1])
  end
end
harness.expect_eq(#memory_listed, 1, "memory locations listed under autoMemoryDirectory")
harness.expect_eq(memory_listed[1], AUTO_MEM .. "/", "the listed memory location under autoMemoryDirectory")
harness.expect_eq(
  pre_tool("Write", { file_path = memory_listed[1] .. "parity-probe.md", content = "m" }, AUTO_ENV).stdout,
  "",
  "the listed autoMemoryDirectory location must be allowed by the hook"
)
harness.expect_not_contains(auto_context, "`" .. MEM .. "/`", "the context under autoMemoryDirectory")
harness.expect(
  pre_tool("Write", { file_path = MEM .. "/x.md", content = "m" }, AUTO_ENV).stdout ~= "",
  "memory/ beside the transcript must be refused while autoMemoryDirectory names another dir"
)

vim.cmd("CodriverStop")
vim.fn.chdir(harness.repo_root)

harness.ok(
  "the registered UserPromptSubmit command, run through the shell in a special-char project beside a user's own "
    .. "prompt hook, names the navigator; every write location (%d) and command (%d) it lists is allowed by the "
    .. "real PreToolUse hook, every refusal it names is refused, and the memory dir it lists is the one beside "
    .. "the transcript — or, under a user-settings autoMemoryDirectory, exactly that dir, which the hook allows",
  #locations,
  #commands
)
