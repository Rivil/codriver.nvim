-- :CodriverAttachCmd end to end — run under real Neovim by `mise run test-nvim`,
-- or alone:
--
--   nvim --clean --headless -l tests/nvim/attach_cmd_check.lua
--
-- From a cold Neovim (no server), :CodriverAttachCmd brings the server up and
-- leaves a command in the unnamed register (headless: no clipboard). That
-- command is then run, verbatim, under every shell a user might paste it into
-- — sh and bash always, zsh and fish when installed — from an unrelated
-- directory, with a fake `claude` first on PATH and poisoned CODRIVER_* and
-- CLAUDE_CODE_SSE_PORT values in the shell's own environment. Each run must
-- land in the project, a directory full of quotes, `$` and UTF-8, and hand
-- Claude this Neovim's values byte for byte (c-4, c-10).
--
-- The drift half: the environment attach builds must be, key for key, the one
-- the vendored terminal hands a provider — attach mirrors that builder rather
-- than calling it (tests/nvim/terminal_env_check.lua exempts attach.lua from
-- its "only the vendored builder" guard on exactly this condition).

-- Before anything can ask: no clipboard provider, so has('clipboard') is 0 and
-- the command goes to the unnamed register — never the developer's clipboard.
vim.g.loaded_clipboard_provider = 1

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local attach = require("codriver.attach")
local codriver = require("codriver")
local decision = require("codriver.hook.decision")
local session = require("codriver.session")
local state = require("codriver.hook.state")

harness.expect_eq(vim.fn.has("clipboard"), 0, "has('clipboard') with the provider disabled")

local ROOT = harness.sandbox_root
local PROJECT = ROOT .. '/it\'s "q" $x ü'
local ELSEWHERE = ROOT .. "/elsewhere"
local BIN = ROOT .. "/bin"
local SHELL_CONFIG = ROOT .. "/shell-config"
for _, dir in ipairs({ PROJECT, ELSEWHERE, BIN, SHELL_CONFIG }) do
  vim.fn.mkdir(dir, "p")
end
vim.fn.chdir(PROJECT)

local PROBE_VALUE = "a 'b' \"c\" $d \\ ü"

-- The fake is `claude` itself, found on PATH, exactly as a pasted command
-- finds the real one. It exits as soon as it has recorded.
local FAKE = harness.fake_claude(BIN .. "/claude", nil, { linger = false })

-- A recording provider stands in for the in-editor terminal (tmux unset): it
-- keeps the environment the vendored terminal.open() built for Claude.
local provided = {}
local recorder = {
  setup = function() end,
  open = function(_, env_table)
    table.insert(provided, vim.deepcopy(env_table or {}))
  end,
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

codriver.setup({ claudecode = { terminal = { provider = recorder }, env = { CODRIVER_PROBE = PROBE_VALUE } } })

-- ------------------------------------------------------- from cold (c-4) ---

harness.expect_eq(session.snapshot().listening, false, "the server before :CodriverAttachCmd")
local ok, err = pcall(vim.cmd, "CodriverAttachCmd")
harness.expect(ok, ":CodriverAttachCmd raised: %s", tostring(err))
local snap = session.snapshot()
harness.expect_eq(snap.listening, true, "the server after :CodriverAttachCmd")

local command = vim.fn.getreg('"')
harness.expect(command ~= "", "the unnamed register is empty after :CodriverAttachCmd")
harness.expect_contains(
  command,
  "CLAUDE_CODE_SSE_PORT=" .. tostring(snap.port),
  "the attach command's CLAUDE_CODE_SSE_PORT against snapshot().port"
)
harness.expect_not_contains(command, "\n", "the attach command spans lines")

-- -------------------------------------------- pasted into each shell (c-10) ---

local WANT = {
  CLAUDE_CODE_SSE_PORT = tostring(snap.port),
  ENABLE_IDE_INTEGRATION = "true",
  CODRIVER_STATE_FILE = state.path(),
  CODRIVER_NVIM_ADDRESS = vim.v.servername,
  CODRIVER_PROBE = PROBE_VALUE,
}

-- What the pasting shell already has: values attach must override, and no
-- startup file of the developer's own may run (zsh reads $ZDOTDIR/.zshenv,
-- fish $XDG_CONFIG_HOME/fish, bash -c $BASH_ENV).
local SHELL_ENV = {
  PATH = BIN .. ":" .. vim.env.PATH,
  CODRIVER_STATE_FILE = ROOT .. "/poison/state.json",
  CODRIVER_NVIM_ADDRESS = ROOT .. "/poison/nvim.sock",
  CLAUDE_CODE_SSE_PORT = "1",
  ENABLE_IDE_INTEGRATION = "false",
  CODRIVER_PROBE = "poison",
  ZDOTDIR = SHELL_CONFIG,
  XDG_CONFIG_HOME = SHELL_CONFIG,
  BASH_ENV = "",
}

local ran = {}
local records = {} -- shell name -> what claude recorded under it
local captured -- the last shell's record, for the hook below

for _, spec in ipairs({
  { shell = "sh", required = true },
  { shell = "bash", required = true },
  { shell = "zsh" },
  { shell = "fish" },
}) do
  local exe = vim.fn.exepath(spec.shell)
  if exe == "" then
    if spec.required then
      harness.fail("%s is required to check the attach command, and is not on PATH", spec.shell)
    end
    io.stderr:write(("attach_cmd_check.lua: %s not on PATH — skipped\n"):format(spec.shell))
  else
    vim.fn.delete(FAKE .. ".done")
    local res = harness.run({ exe, "-c", command }, { cwd = ELSEWHERE, env = SHELL_ENV })
    harness.expect_eq(
      res.code,
      0,
      spec.shell .. ": the pasted command's exit status (stderr: " .. tostring(res.stderr) .. ")"
    )
    local record, record_err = harness.read_fake_claude(FAKE, 10000)
    harness.expect(record ~= nil, "%s: the fake claude never ran: %s", spec.shell, tostring(record_err))
    harness.expect_eq(record.pwd, vim.uv.fs_realpath(PROJECT), spec.shell .. ": claude's pwd -P")
    for key, value in pairs(WANT) do
      harness.expect_eq(record.env[key], value, spec.shell .. ": claude's " .. key)
    end
    ran[#ran + 1] = spec.shell
    records[spec.shell] = record
    captured = record
  end
end

harness.expect(#ran >= 2, "the attach command ran under %d shell(s) — sh and bash at least", #ran)

-- ------------------------------------------- linked, not unlinked (c-4) ---

local before = #provided
local hook = harness.run_hook({
  hook_event_name = "PreToolUse",
  session_id = "attach-cmd-check",
  cwd = PROJECT,
  tool_name = "Edit",
  tool_input = { file_path = PROJECT .. "/file.lua" },
}, {
  CODRIVER_STATE_FILE = captured.env.CODRIVER_STATE_FILE,
  CODRIVER_NVIM_ADDRESS = captured.env.CODRIVER_NVIM_ADDRESS,
  CLAUDE_CODE_SSE_PORT = captured.env.CLAUDE_CODE_SSE_PORT,
  ENABLE_IDE_INTEGRATION = captured.env.ENABLE_IDE_INTEGRATION,
  CLAUDE_PROJECT_DIR = PROJECT,
})
harness.expect_eq(hook.code, 0, "the hook exited non-zero: " .. tostring(hook.stderr))
local hso = (vim.json.decode(hook.stdout) or {}).hookSpecificOutput or {}
harness.expect_eq(hso.permissionDecision, "deny", "a navigator Edit through the attached Claude's environment")
harness.expect_not_contains(
  tostring(hso.permissionDecisionReason),
  decision.UNLINKED_NOTE,
  "the hook run with the attached Claude's environment decided as unlinked"
)

-- -------------------------------------------------------- drift (c-10) ---
-- The env the vendored terminal hands a provider, against the env attach
-- builds for the same port and config: the same keys, the same values.

local start_ok, start_err = pcall(vim.cmd, "CodriverStart")
harness.expect(start_ok, ":CodriverStart raised: %s", tostring(start_err))
harness.expect_eq(#provided, before + 1, "opens the recording provider received on :CodriverStart")
local vendored = provided[#provided]
local claude_config = (require("codriver.vendor.claudecode").state or {}).config or {}
local mirrored = attach.env(snap.port, claude_config.env, os.getenv)

for key, value in pairs(vendored) do
  harness.expect_eq(mirrored[key], value, "attach.env against the vendored terminal env: " .. key)
end
for key in pairs(mirrored) do
  harness.expect(vendored[key] ~= nil, "attach.env sets %s, which the vendored terminal env does not", key)
end
for _, key in ipairs({ "FORCE_CODE_TERMINAL", "no_proxy", "NO_PROXY" }) do
  harness.expect(vendored[key] ~= nil, "the vendored terminal env has no %s — the drift check is not seeing it", key)
end
-- And the command itself carries every one of them to Claude, in every shell.
for _, shell in ipairs(ran) do
  for key, value in pairs(vendored) do
    harness.expect_eq(
      records[shell].env[key],
      value,
      shell .. ": the attached claude's " .. key .. " against the vendored terminal env"
    )
  end
end

local stop_ok, stop_err = pcall(vim.cmd, "CodriverStop")
harness.expect(stop_ok, ":CodriverStop raised: %s", tostring(stop_err))

-- --------------------- a failed command build still serves the inbox ---
-- run() brings the server up before it builds the command; a newline in an
-- env value fails the build after that. The server it left listening is a
-- session all the same, so it gets the reply poller and the winbar.

local replies = require("codriver.replies")
harness.expect_eq(session.snapshot().listening, false, "the server before the failing :CodriverAttachCmd")
local vendored_config = require("codriver.vendor.claudecode").state.config
vendored_config.env.CODRIVER_BAD = "two\nlines"
local errors = {}
local real_notify = vim.notify
vim.notify = function(msg, level, opts)
  if level == vim.log.levels.ERROR then
    -- Recorded, not passed on: headless, an ERROR notify raises out of the
    -- command and would hide what the handler did after it.
    table.insert(errors, tostring(msg))
    return
  end
  return real_notify(msg, level, opts)
end
local bad_ok, bad_err = pcall(vim.cmd, "CodriverAttachCmd")
vim.notify = real_notify
vendored_config.env.CODRIVER_BAD = nil
harness.expect(bad_ok, ":CodriverAttachCmd raised: %s", tostring(bad_err))
harness.expect(
  #errors == 1 and errors[1]:find("no attach command", 1, true) ~= nil,
  "the failing build must raise one 'no attach command' ERROR, got: %s",
  table.concat(errors, " | ")
)
harness.expect_eq(session.snapshot().listening, true, "the server after a failed command build")
harness.expect(replies.running(), "a failed command build left a listening server with no reply poller")
harness.expect(vim.o.winbar ~= "", "a failed command build left a listening server with no winbar")

local stop2_ok, stop2_err = pcall(vim.cmd, "CodriverStop")
harness.expect(stop2_ok, ":CodriverStop raised: %s", tostring(stop2_err))
harness.expect(not replies.running(), ":CodriverStop left the reply poller running")

harness.ok(
  ":CodriverAttachCmd from cold starts the server and leaves a command in the unnamed register that, pasted into "
    .. table.concat(ran, ", ")
    .. " from elsewhere, starts claude in the hostile project dir with this Neovim's values byte for byte over a "
    .. "poisoned shell env; the hook decides it linked, and its env matches the vendored terminal's key for key"
)
