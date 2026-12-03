-- tmux launch: where Claude's window lands and what it starts with — run under
-- real Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/tmux_launch_check.lua
--
-- Real tmux on the sandboxed socket; Claude is the harness's fake, which
-- records its cwd, environment and a probe run from inside the window.
--
-- The tmux server is started BEFORE setup(), with poisoned CODRIVER_* and
-- CLAUDE_CODE_SSE_PORT values in its global environment. A new window inherits
-- that environment, so only values codriver passes on the window itself
-- (new-window -e) can reach Claude intact — which is the point (c-2): a Claude
-- started from tmux must link to this Neovim, not to whatever the server
-- remembers.
--
-- Scenarios run in this one process, each stopping its session (which kills its
-- window) before the next.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

harness.require_tmux()

local codriver = require("codriver")
local decision = require("codriver.hook.decision")
local session = require("codriver.session")
local state = require("codriver.hook.state")
local tmux = require("codriver.tmux")

local ROOT = harness.sandbox_root

-- ------------------------------------------------- a poisoned tmux server ---

local POISON = {
  CODRIVER_STATE_FILE = ROOT .. "/poison/state.json",
  CODRIVER_NVIM_ADDRESS = ROOT .. "/poison/nvim.sock",
  CLAUDE_CODE_SSE_PORT = "1",
  ENABLE_IDE_INTEGRATION = "false",
}

local seeded = harness.tmux({ "new-session", "-d", "-s", "seed" })
harness.expect_eq(seeded.code, 0, "could not start the sandboxed tmux server: " .. tostring(seeded.stderr))
for key, value in pairs(POISON) do
  local set = harness.tmux({ "set-environment", "-g", key, value })
  harness.expect_eq(set.code, 0, "could not poison the server's " .. key .. ": " .. tostring(set.stderr))
end

-- ------------------------------------------------------------- helpers ---

---Everything vim.notify was handed. ERROR is recorded, not echoed: under
---vim.cmd an echoed error message is rethrown as a "Vim:" exception.
---@type { msg: string, level: integer|nil }[]
local notified = {}
do
  local real_notify = vim.notify
  vim.notify = function(msg, level, opts)
    table.insert(notified, { msg = tostring(msg), level = level })
    if level ~= vim.log.levels.ERROR then
      return real_notify(msg, level, opts)
    end
  end
end

---POSIX single-quoting for terminal_cmd, which tmux runs under `sh -c`.
---@param word string
---@return string
local function sh_quote(word)
  return "'" .. word:gsub("'", "'\\''") .. "'"
end

---Run :CodriverStart; its own result line, or fail the check.
---@return string
local function start()
  local from = #notified + 1
  local ok, err = pcall(vim.cmd, "CodriverStart")
  harness.expect(ok, ":CodriverStart raised: %s", tostring(err))
  for i = from, #notified do
    if notified[i].msg:match("^codriver: listening") then
      return notified[i].msg
    end
  end
  harness.fail(":CodriverStart printed no result line")
  error("unreachable")
end

local function stop()
  local ok, err = pcall(vim.cmd, "CodriverStop")
  harness.expect(ok, ":CodriverStop raised: %s", tostring(err))
end

---@param argv string[]
---@return string stdout, trimmed
local function tmux_out(argv)
  local res = harness.tmux(argv)
  harness.expect_eq(res.code, 0, "tmux " .. table.concat(argv, " ") .. ": " .. tostring(res.stderr))
  return vim.trim(res.stdout or "")
end

---@return table<string, true>
local function sessions()
  local set = {}
  for name in (tmux_out({ "list-sessions", "-F", "#{session_name}" }) .. "\n"):gmatch("([^\n]*)\n") do
    if name ~= "" then
      set[name] = true
    end
  end
  return set
end

---This Neovim's ownership token, as the provider tags its window.
local TOKEN = tmux.owner_token(vim.v.servername, vim.fn.getpid())

---The live window tagged with this Neovim's token, and the session it is in.
---@return string|nil window, string|nil session
local function own_window()
  local listed =
    tmux_out({ "list-windows", "-a", "-F", "#{window_id}\t#{session_name}\t#{" .. tmux.OWNER_OPTION .. "}" })
  for line in (listed .. "\n"):gmatch("([^\n]*)\n") do
    local id, name, tag = line:match("^(@%d+)\t(.-)\t(.*)$")
    if id and tag == TOKEN then
      return id, name
    end
  end
  return nil, nil
end

---@param name string
---@return integer
local function window_count(name)
  return tonumber(tmux_out({ "display-message", "-p", "-t", "=" .. name .. ":", "#{session_windows}" })) or -1
end

-- -------------------------------- tmux = true, no session yet (c-1, c-10) ---
-- The default session is created detached, and named after the project's
-- basename with tmux's own `.` rewrite applied. A same-prefixed older session
-- is never reused: `-t codriver-my_proj` alone would prefix-match it.

local MY_PROJ = ROOT .. "/my.proj"
vim.fn.mkdir(MY_PROJ, "p")
vim.fn.chdir(MY_PROJ)

local OLD = "codriver-my_proj-old"
tmux_out({ "new-session", "-d", "-s", OLD })
local old_windows_before = window_count(OLD)

local fake_default = harness.fake_claude(ROOT .. "/fake-default")
codriver.setup({ tmux = true, claudecode = { terminal_cmd = sh_quote(fake_default) } })
local default_line = start()
local default_record, default_err = harness.read_fake_claude(fake_default, 10000)
local default_window, default_session = own_window()
local default_attached = sessions()["codriver-my_proj"]
    and tmux_out({ "display-message", "-p", "-t", "=codriver-my_proj:", "#{session_attached}" })
  or nil
local old_windows_after = window_count(OLD)
stop()
harness.release_fake_claude(fake_default)

harness.expect(default_record ~= nil, "tmux = true: the fake Claude never started: %s", tostring(default_err))
harness.expect(default_window ~= nil, "tmux = true: no window carries this Neovim's owner tag %s", TOKEN)
harness.expect_eq(default_session, "codriver-my_proj", "tmux = true: the session Claude's window is in")
harness.expect_eq(default_attached, "0", "tmux = true: clients attached to the session codriver created")
harness.expect_eq(old_windows_after, old_windows_before, "tmux = true: windows in the same-prefixed " .. OLD)
harness.expect_contains(default_line, "codriver-my_proj", "tmux = true: the :CodriverStart line")

-- --------------------------------- tmux = { session = "work" } (c-1, c-10) ---

tmux_out({ "new-session", "-d", "-s", "work" })
local before_work = sessions()
local fake_work = harness.fake_claude(ROOT .. "/fake-work")
codriver.setup({ tmux = { session = "work" }, claudecode = { terminal_cmd = sh_quote(fake_work) } })
start()
local work_record, work_err = harness.read_fake_claude(fake_work, 10000)
local work_window, work_session = own_window()
local after_work = sessions()
stop()
harness.release_fake_claude(fake_work)

harness.expect(work_record ~= nil, "session work: the fake Claude never started: %s", tostring(work_err))
harness.expect(work_window ~= nil, "session work: no window carries this Neovim's owner tag")
harness.expect_eq(work_session, "work", "session work: the session Claude's window is in")
for name in pairs(after_work) do
  harness.expect(before_work[name], "session work: a session was created alongside it: %s", name)
end

-- ------------------------------ environment, link and probe (c-2, c-10) ---
-- Claude's window carries this Neovim's values, never the poisoned server's;
-- the address it carries reaches this very Neovim; and the hook, run with
-- exactly that environment, decides as linked.

-- --headless and no tty on stdin: a client nvim in a tmux pane would otherwise
-- start its TUI and write terminal escapes around the answer.
local PROBE = ("%s --headless --server \"$CODRIVER_NVIM_ADDRESS\" --remote-expr 'getpid()' < /dev/null"):format(
  sh_quote(vim.v.progpath)
)
local fake_env = harness.fake_claude(ROOT .. "/fake-env", PROBE)
codriver.setup({ tmux = { session = "env" }, claudecode = { terminal_cmd = sh_quote(fake_env) } })
start()
local snap = session.snapshot()
-- The probe calls back into this Neovim, so read_fake_claude's wait must keep
-- the event loop turning, which it does.
local env_record, env_err = harness.read_fake_claude(fake_env, 10000)
harness.expect(env_record ~= nil, "env: the fake Claude never started: %s", tostring(env_err))
local env = env_record.env

harness.expect_eq(env.CLAUDE_CODE_SSE_PORT, tostring(snap.port), "env: CLAUDE_CODE_SSE_PORT against snapshot().port")
harness.expect(
  type(snap.lockfile) == "string" and vim.uv.fs_stat(snap.lockfile) ~= nil,
  "env: the lockfile for port %s does not exist (%s)",
  tostring(snap.port),
  tostring(snap.lockfile)
)
harness.expect_eq(env.ENABLE_IDE_INTEGRATION, "true", "env: ENABLE_IDE_INTEGRATION")
harness.expect_eq(
  env.CODRIVER_STATE_FILE,
  state.path(),
  "env: CODRIVER_STATE_FILE (poison: " .. POISON.CODRIVER_STATE_FILE .. ")"
)
harness.expect_eq(
  env.CODRIVER_NVIM_ADDRESS,
  vim.v.servername,
  "env: CODRIVER_NVIM_ADDRESS (poison: " .. POISON.CODRIVER_NVIM_ADDRESS .. ")"
)
harness.expect_eq(
  vim.trim(env_record.probe or ""),
  tostring(vim.fn.getpid()),
  "env: getpid() asked of $CODRIVER_NVIM_ADDRESS from inside Claude's window"
)

-- The hook, as Claude would run it from that window: a navigator Edit inside
-- the project, with the captured environment.
local before_hook = #notified
local hook = harness.run_hook({
  hook_event_name = "PreToolUse",
  session_id = "tmux-launch-check",
  cwd = MY_PROJ,
  tool_name = "Edit",
  tool_input = { file_path = MY_PROJ .. "/file.lua" },
}, {
  CODRIVER_STATE_FILE = env.CODRIVER_STATE_FILE,
  CODRIVER_NVIM_ADDRESS = env.CODRIVER_NVIM_ADDRESS,
  CLAUDE_CODE_SSE_PORT = env.CLAUDE_CODE_SSE_PORT,
  ENABLE_IDE_INTEGRATION = env.ENABLE_IDE_INTEGRATION,
  CLAUDE_PROJECT_DIR = MY_PROJ,
})
-- An unlinked hook would notify this Neovim over RPC; give it the chance.
vim.wait(500, function()
  return false
end, 50)
stop()
harness.release_fake_claude(fake_env)

harness.expect_eq(hook.code, 0, "env: the hook exited non-zero: " .. tostring(hook.stderr))
local verdict = vim.json.decode(hook.stdout)
local hso = verdict.hookSpecificOutput or {}
harness.expect_eq(hso.permissionDecision, "deny", "env: a navigator Edit in the project")
harness.expect_not_contains(
  tostring(hso.permissionDecisionReason),
  decision.UNLINKED_NOTE,
  "env: the hook run with Claude's captured environment decided as unlinked"
)
for i = before_hook + 1, #notified do
  harness.expect_not_contains(notified[i].msg, "not linked", "env: an unlinked WARN reached Neovim")
end

-- ------------------------------- awkward bytes in dir and env (c-2, c-10) ---
-- A project directory and an env value full of quotes, `$`, a backslash and
-- UTF-8 reach Claude byte for byte: cwd as `pwd -P` sees it, values as `env -0`.

local AWKWARD_DIR = ROOT .. '/it\'s "a" $x ü'
vim.fn.mkdir(AWKWARD_DIR, "p")
vim.fn.chdir(AWKWARD_DIR)
local AWKWARD_VALUE = "a 'b' \"c\" $d \\ ü"

local fake_awkward = harness.fake_claude(ROOT .. "/fake-awkward")
codriver.setup({
  tmux = true,
  claudecode = { terminal_cmd = sh_quote(fake_awkward), env = { CODRIVER_PROBE = AWKWARD_VALUE } },
})
start()
local awkward_snap = session.snapshot()
local awkward_record, awkward_err = harness.read_fake_claude(fake_awkward, 10000)
stop()
harness.release_fake_claude(fake_awkward)

harness.expect(awkward_record ~= nil, "awkward: the fake Claude never started: %s", tostring(awkward_err))
harness.expect_eq(awkward_record.pwd, vim.uv.fs_realpath(AWKWARD_DIR), "awkward: Claude's pwd -P")
local want = {
  CODRIVER_PROBE = AWKWARD_VALUE,
  CLAUDE_CODE_SSE_PORT = tostring(awkward_snap.port),
  ENABLE_IDE_INTEGRATION = "true",
  CODRIVER_STATE_FILE = state.path(),
  CODRIVER_NVIM_ADDRESS = vim.v.servername,
}
for key, value in pairs(want) do
  harness.expect_eq(awkward_record.env[key], value, "awkward: Claude's " .. key)
end

harness.ok(
  "Claude opens in a detached codriver-<basename> session (never a same-prefixed one) or the configured one, "
    .. "carrying this Neovim's owner tag; its environment carries this Neovim's port, state file and address over "
    .. "a poisoned server's, the address answers with this Neovim's pid, the hook decides as linked, and awkward "
    .. "bytes in the project dir and env values arrive intact"
)
