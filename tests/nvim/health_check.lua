-- Health check surface — run under real Neovim by `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/health_check.lua
--
-- `:checkhealth codriver` is resolved by Neovim globbing `lua/**/codriver/
-- health.lua`, so a unit test of `require("codriver.health").check()` would pass
-- happily while the command itself reported "No healthcheck found". This drives
-- the real command and reads the buffer it produces.
--
-- The session is brought up with `session.ensure_server()` rather than
-- `:CodriverStart`: the server is the part the report describes, and starting
-- through the command would also launch a real `claude` terminal in a headless
-- process.
--
-- Harness assertions are fatal, so every report is captured first and the
-- session torn down before anything is asserted.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

---Run `:checkhealth codriver` and return the rendered report.
---@return string
local function report()
  vim.cmd("checkhealth codriver")
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  vim.cmd("bwipeout!")
  return text
end

---The whole line mentioning `needle`, so a state marker can be read off it.
---@param text string
---@param needle string
---@return string|nil
local function line_with(text, needle)
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    if line:find(needle, 1, true) then
      return line
    end
  end
  return nil
end

require("codriver").setup({})

-- ---------------------------------------------------------------- gather ---

local cold = report()

local session = require("codriver.session")
local started = session.ensure_server()
local snapshot = session.snapshot()
local port, lock_path = snapshot.port, snapshot.lockfile_path

local listening = report()

-- A listening server whose lockfile has gone is invisible to Claude. It is a
-- state the report has to name, because nothing else explains why no client
-- ever attaches.
if lock_path then
  vim.fn.delete(lock_path)
end
local unlocked = report()

local stopped = session.stop()
local leftover = harness.lock_files()

-- ---------------------------------------------------------------- assert ---

harness.expect(started.started, "ensure_server() did not bring the server up: %s", tostring(started.error))
harness.expect(type(port) == "number", "no port after ensure_server()")
harness.expect(type(lock_path) == "string", "snapshot gave no lockfile path")
harness.expect(stopped.stopped, "stop() failed: %s", tostring(stopped.error))
harness.expect_eq(#leftover, 0, "lockfiles left behind after stop")

-- The command resolved to lua/codriver/health.lua at all.
harness.expect_not_contains(cold, "No healthcheck found", "checkhealth codriver did not find the report")
harness.expect_contains(cold, "codriver.nvim", "the report has no codriver section")

-- And resolved to *only* that one. `lua/**/<name>/health.lua` matches on the
-- directory, so an un-renamed vendored health.lua would add its own section.
harness.expect_not_contains(cold, "claudecode.nvim", "the vendored health module is being globbed into this report")

-- Advice may only name commands codriver actually registers.
harness.expect_contains(cold, ":CodriverStart", "the no-session report does not say how to open one")
harness.expect_not_contains(cold, ":ClaudeCodeStart", "the report advises a command codriver does not register")
harness.expect_not_contains(cold, ":ClaudeCodeStop", "the report advises a command codriver does not register")

-- Listening and connected are two states on two lines, and only one of them is
-- OK with a server up and nothing attached (c-4).
local listening_line = line_with(listening, ("Listening on port %d"):format(port))
harness.expect(listening_line, "no listening line naming port %d:\n%s", port, listening)
harness.expect_contains(listening_line, "OK", "the listening line is not reported as OK")

local connected_line = line_with(listening, "Waiting for Claude")
harness.expect(connected_line, "no connected line:\n%s", listening)
harness.expect_not_contains(connected_line, "OK", "a listening server with nothing attached must not report as OK")
harness.expect_contains(connected_line, "WARNING", "the not-connected state is not distinguishable from OK")

harness.expect_contains(listening, lock_path, "the report does not name the lockfile")
harness.expect_contains(line_with(listening, lock_path), "OK", "a present lockfile is not reported as OK")

-- Unlinked underneath a still-listening server.
harness.expect_contains(unlocked, "Lockfile missing", "an unlinked lockfile is not reported")
harness.expect_contains(unlocked, lock_path, "the missing-lockfile report does not name the path")
harness.expect_contains(line_with(unlocked, "Lockfile missing"), "ERROR", "a missing lockfile is not an error")
harness.expect_contains(unlocked, ("Listening on port %d"):format(port), "the server is still up and should say so")

-- ---------------------------------------------------------- bash allowlist ---
-- c-5: the report names the effective read-only Bash allowlist — hardcoded
-- defaults with no bash_allow configured, and this session's own additions
-- once one is.

local heads_line = line_with(cold, "Bash allowlist heads")
harness.expect(heads_line, "no Bash allowlist heads line in the cold report:\n%s", cold)
for _, head in ipairs({ "rg", "git", "ls", "cat", "head", "wc" }) do
  harness.expect_contains(heads_line, head, "heads line does not list the hardcoded default " .. head)
end

require("codriver").setup({ bash_allow = { heads = { "gh" }, git_subcommands = { "stash" } } })
local with_allow = report()

local heads_line_with_allow = line_with(with_allow, "Bash allowlist heads")
harness.expect_contains(
  heads_line_with_allow,
  "gh",
  "the heads line does not include a head added via bash_allow.heads in setup()"
)

local subcommands_line_with_allow = line_with(with_allow, "Bash allowlist git subcommands")
harness.expect_contains(
  subcommands_line_with_allow,
  "stash",
  "the git-subcommand line does not include a subcommand added via bash_allow.git_subcommands"
)

-- ---------------------------------------------------------- write allowlist ---
-- c-1/c-4: the report names the configured write allowlist verbatim, and an
-- omitted one reports as empty rather than erroring or dropping the line.

local write_line_cold = line_with(cold, "Write allowlist")
harness.expect(write_line_cold, "no Write allowlist line in the cold report:\n%s", cold)
harness.expect_not_contains(
  write_line_cold,
  "ERROR",
  "an omitted write_allow must report as an empty list, not an error"
)

require("codriver").setup({ write_allow = { "notes", "scratch/logs" } })
local with_write_allow = report()

local write_line_with_allow = line_with(with_write_allow, "Write allowlist")
harness.expect_contains(
  write_line_with_allow,
  "notes",
  "the write allowlist line does not include a prefix configured via write_allow"
)
harness.expect_contains(
  write_line_with_allow,
  "scratch/logs",
  "the write allowlist line does not include every prefix configured via write_allow"
)

-- ----------------------------------------------------------- test commands ---
-- c-8: the report names the test-commands file, each entry with its projects,
-- and whether it applies in the current project — the served one while a
-- session runs, never the cwd then — and follows a :CodriverStart reload.

local PROJECT_A = harness.sandbox_root .. "/project-a"
local PROJECT_B = harness.sandbox_root .. "/project-b"
vim.fn.mkdir(PROJECT_A, "p")
vim.fn.mkdir(PROJECT_B, "p")
local TC_FILE = harness.sandbox_root .. "/tc-config/codriver/test_commands.lua"
vim.fn.mkdir(vim.fn.fnamemodify(TC_FILE, ":h"), "p")

---@param extra string|nil one more entry line, verbatim
local function write_tc(extra)
  harness.write(
    TC_FILE,
    table.concat({
      "return {",
      '  "make plain-everywhere",',
      ('  { command = "make scoped-a", projects = { %q } },'):format(PROJECT_A),
      extra or "",
      "}",
    }, "\n")
  )
end
write_tc()

local tc_provider = {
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

vim.fn.chdir(PROJECT_B)
require("codriver").setup({ test_commands_file = TC_FILE, claudecode = { terminal = { provider = tc_provider } } })
local tc_cold = report()

-- Serving A while the cwd is B: A's entry applies.
vim.fn.chdir(PROJECT_A)
local tc_started = session.ensure_server()
vim.fn.chdir(PROJECT_B)
local tc_serving = report()

-- Notifies recorded, not echoed: under `-l` an ERROR echoed inside vim.cmd()
-- comes back out of it as a Lua error once the command has finished.
local real_notify = vim.notify
vim.notify = function() end

write_tc('  "make added-later",')
local tc_before_reload = report()
vim.cmd("CodriverStart")
local tc_reloaded = report()

harness.write(TC_FILE, 'return { ("x"):upper() }')
vim.cmd("CodriverStart")
local tc_broken = report()

vim.notify = real_notify
local tc_stopped = session.stop()

harness.expect(tc_started.started, "ensure_server() in project A did not start: %s", tostring(tc_started.error))
harness.expect(tc_stopped.stopped, "stop() after the test-commands reports failed: %s", tostring(tc_stopped.error))

harness.expect_contains(tc_cold, TC_FILE, "the report does not name the test-commands file")
local plain_line = line_with(tc_cold, "make plain-everywhere")
harness.expect(plain_line, "the plain entry is not reported:\n%s", tc_cold)
harness.expect_contains(plain_line, "every project", "the plain entry is not reported as applying everywhere")
local scoped_cold = line_with(tc_cold, "make scoped-a")
harness.expect(scoped_cold, "the scoped entry is not reported:\n%s", tc_cold)
harness.expect_contains(scoped_cold, PROJECT_A, "the scoped entry's projects are not reported")
harness.expect_contains(scoped_cold, "does not apply here", "a scoped-elsewhere entry is not marked as not applying")

local scoped_serving = line_with(tc_serving, "make scoped-a")
harness.expect(scoped_serving, "the scoped entry is not reported while serving A:\n%s", tc_serving)
harness.expect_contains(
  scoped_serving,
  "applies here",
  "an entry scoped to the served project is not reported as applying"
)
harness.expect_not_contains(
  scoped_serving,
  "does not apply",
  "health judged the entry against the cwd instead of the served project"
)

harness.expect_not_contains(tc_before_reload, "make added-later", "health showed an edit before :CodriverStart")
harness.expect_contains(tc_reloaded, "make added-later", "health does not show an entry reloaded by :CodriverStart")

local broken_line = line_with(tc_broken, "failed to load")
harness.expect(broken_line, "a malformed file's load error is not reported:\n%s", tc_broken)
harness.expect_contains(broken_line, "ERROR", "a malformed test-commands file is not reported as an error")
harness.expect_contains(broken_line, "string methods", "the load error does not say what is wrong")
harness.expect_not_contains(tc_broken, "make scoped-a", "health still lists entries from a file that failed to load")

-- -------------------------------------------------------- Claude opens in ---
-- c-7: the report says where Claude opens. With `tmux` configured, the tmux
-- version decides OK/ERROR and the line names the session, its server socket
-- and the attach command; otherwise the vendored provider, in-editor or not.

harness.require_tmux()
local REAL_PATH = vim.env.PATH

---`:checkhealth codriver` after setup(opts), with `path_prefix` first on PATH
---(or PATH replaced outright by `path`).
---@param opts table
---@param env { prefix: string|nil, path: string|nil }|nil
---@return string
local function report_with(opts, env)
  env = env or {}
  vim.env.PATH = env.path or (env.prefix and (env.prefix .. ":" .. REAL_PATH)) or REAL_PATH
  require("codriver").setup(opts)
  local text = report()
  vim.env.PATH = REAL_PATH
  return text
end

local function opens_line(text)
  return line_with(text, "Claude opens in")
end

-- In-editor providers name themselves and never mention tmux.
local native = report_with({ claudecode = { terminal = { provider = "native" } } })
local native_line = opens_line(native)
harness.expect(native_line, "no 'Claude opens in' line for provider native:\n%s", native)
harness.expect_contains(native_line, "in-editor", "provider native is not reported as in-editor")
harness.expect_contains(native_line, "native", "the in-editor line does not name the provider")
harness.expect_not_contains(native, "tmux", "a report with tmux unset mentions tmux")

-- snacks configured but not installed (--clean has no snacks): today's error
-- survives the rewrite.
local snacks = report_with({ claudecode = { terminal = { provider = "snacks" } } })
local snacks_line = opens_line(snacks)
harness.expect(snacks_line, "no 'Claude opens in' line for provider snacks:\n%s", snacks)
harness.expect_contains(snacks_line, "in-editor", "provider snacks is not reported as in-editor")
harness.expect_contains(snacks_line, "snacks.nvim is not installed", "a missing snacks.nvim is no longer reported")
harness.expect_contains(snacks_line, "ERROR", "a missing snacks.nvim is not an error")
harness.expect_not_contains(snacks, "tmux", "a report with tmux unset mentions tmux")

local external = report_with({ claudecode = { terminal = { provider = "external" } } })
local external_line = opens_line(external)
harness.expect(external_line, "no 'Claude opens in' line for provider external:\n%s", external)
harness.expect_contains(external_line, "external terminal", "provider external is not reported as external")
harness.expect_not_contains(external, "in-editor", "provider external is reported as in-editor")
-- No external_terminal_cmd: the vendored layer falls back to native, so it
-- cannot be OK.
harness.expect_contains(external_line, "WARNING", "external with no external_terminal_cmd is reported as OK")
harness.expect_contains(external_line, "external_terminal_cmd", "the external warning does not say what is missing")

local external_ok = report_with({
  claudecode = { terminal = { provider = "external", provider_opts = { external_terminal_cmd = "xterm -e %s" } } },
})
local external_ok_line = opens_line(external_ok) or ""
harness.expect_contains(external_ok_line, "external terminal", "a usable external provider is not reported")
harness.expect_contains(external_ok_line, "OK", "external with a valid external_terminal_cmd is not OK")

-- "none" opens nothing: never "in-editor", and says Claude is started by hand.
local none = report_with({ claudecode = { terminal = { provider = "none" } } })
local none_line = opens_line(none) or line_with(none, "provider 'none'")
harness.expect(none_line, "no line for provider none:\n%s", none)
harness.expect_not_contains(none, "in-editor", "provider none is reported as in-editor")
harness.expect_contains(none_line, ":CodriverAttachCmd", "the none line does not say how to start Claude")

-- tmux 3.4, session "w" running on the sandboxed server.
local made = harness.tmux({ "new-session", "-d", "-s", "w" })
harness.expect_eq(made.code, 0, "could not create session w on the sandboxed server: " .. tostring(made.stderr))
local socket = vim.trim(harness.tmux({ "display-message", "-p", "-t", "=w:", "#{socket_path}" }).stdout or "")
harness.expect(socket ~= "", "the sandboxed server reported no socket path")

local shim34 = harness.tmux_shim(harness.sandbox_root .. "/shim34", { version = "tmux 3.4" })
local w_report = report_with({ tmux = { session = "w" } }, { prefix = vim.fn.fnamemodify(shim34.path, ":h") })
local w_line = opens_line(w_report)
harness.expect(w_line, "no 'Claude opens in' line with tmux configured:\n%s", w_report)
harness.expect_contains(w_line, "OK", "tmux 3.4 with a running session is not OK")
for _, needle in ipairs({ "tmux", "3.4", "session w", socket, "attach -t", "=w" }) do
  harness.expect_contains(w_line, needle, "the tmux line does not carry " .. needle)
end

-- tmux = true: the default session name, here from the cwd (no session runs).
local cwd_base = vim.fn.fnamemodify(vim.fn.getcwd(), ":t")
local default_report = report_with({ tmux = true }, { prefix = vim.fn.fnamemodify(shim34.path, ":h") })
harness.expect_contains(
  opens_line(default_report) or "",
  "codriver-" .. cwd_base:gsub("[%.:]", "_"),
  "tmux = true does not name codriver-<basename>"
)

-- tmux = true with no such session: OK, not running yet.
harness.expect_contains(opens_line(default_report) or "", "OK", "a session not started yet is not OK")
harness.expect_contains(opens_line(default_report) or "", "not running yet", "a missing session is not named as such")

-- A server that answers -V but refuses to report the session: not OK.
local shim_denied = harness.tmux_shim(
  harness.sandbox_root .. "/shim-denied",
  { version = "tmux 3.4", fail = { cmd = "display-message", stderr = "permission denied\n" } }
)
local denied = report_with({ tmux = { session = "w" } }, { prefix = vim.fn.fnamemodify(shim_denied.path, ":h") })
local denied_line = opens_line(denied) or ""
harness.expect_contains(denied_line, "WARNING", "a tmux server fault on the session is reported as OK")
harness.expect_contains(denied_line, "permission denied", "the server fault is not shown as tmux said it")

local shim30 = harness.tmux_shim(harness.sandbox_root .. "/shim30", { version = "tmux 3.0" })
local r30 = report_with({ tmux = true }, { prefix = vim.fn.fnamemodify(shim30.path, ":h") })
harness.expect_contains(opens_line(r30) or "", "OK", "tmux 3.0 (the floor) is not OK")

local shim29 = harness.tmux_shim(harness.sandbox_root .. "/shim29", { version = "tmux 2.9a" })
local r29 = report_with({ tmux = true }, { prefix = vim.fn.fnamemodify(shim29.path, ":h") })
local line29 = opens_line(r29) or ""
harness.expect_contains(line29, "ERROR", "tmux 2.9a is not an ERROR")
harness.expect_contains(line29, "2.9a", "the too-old error does not name the found version")
harness.expect_contains(line29, "3.0", "the too-old error does not name the floor")

local empty_bin = harness.sandbox_root .. "/empty-bin"
vim.fn.mkdir(empty_bin, "p")
local no_tmux = report_with({ tmux = true }, { path = empty_bin })
local no_tmux_line = opens_line(no_tmux) or ""
harness.expect_contains(no_tmux_line, "ERROR", "no tmux on PATH is not an ERROR")
harness.expect_contains(no_tmux_line, "tmux", "the missing-tmux error does not name tmux")
harness.expect_contains(no_tmux_line, "PATH", "the missing-tmux error does not name PATH")

-- ------------------------------------------------------ scoped bash_allow ---
-- c-9: a scoped head renders with its projects instead of crashing the report
-- (sorted_keys used to table.sort a table among strings).

local scoped_report = report_with({ bash_allow = { heads = { "jq", { head = "make", projects = { "/p" } } } } })
harness.expect_not_contains(scoped_report, "Failed to run healthcheck", "a scoped bash_allow entry crashed the report")
local make_line = line_with(scoped_report, "`make`")
harness.expect(make_line, "the scoped head make is not listed:\n%s", scoped_report)
harness.expect_contains(make_line, "/p", "the scoped head is listed without its projects")
harness.expect_contains(
  line_with(scoped_report, "Bash allowlist heads") or "",
  "jq",
  "a plain head beside a scoped one is dropped"
)

harness.ok(
  "checkhealth codriver reports listening, lockfile and connected as three separate states, the effective "
    .. "Bash allowlist including any bash_allow additions and scoped entries with their projects, the configured "
    .. "write allowlist, the test-commands file with each entry and whether it applies in the served project, "
    .. "reloaded by :CodriverStart, and where Claude opens: in-editor with its provider, an external terminal, or "
    .. "tmux with its version, session, socket and attach command, an ERROR when tmux is missing or too old"
)
