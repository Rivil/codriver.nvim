---@brief The detailed answer to "why isn't this working?" — `:checkhealth codriver`.
---
--- Health is where Neovim users already look when something is wrong, so this
--- is where the long form lives: toolchain, terminal provider, and the session
--- broken out into the things that can independently be false. `:CodriverStatus`
--- is the one-line, in-flow counterpart — different moment, different surface.
---
--- The session lines are built from `codriver.session.snapshot()`, not from the
--- vendored report. The vendored one asks `is_claude_connected()`, which falls
--- back to `client_count > 0` when it has no client detail — so a bare TCP
--- connection, or a stale count, reads as Claude. Listening and connected are
--- two questions and this file answers them on two lines (c-4).
---
--- Neovim resolves `:checkhealth <name>` by globbing `lua/**/<name>/health.lua`,
--- matching on the *directory*. So this file has to sit at exactly
--- `lua/codriver/health.lua` — and it is why the vendored tree's own health
--- module is renamed to `health_vendored.lua` by scripts/vendor-sync.sh, so that
--- installing codriver does not inject a section into a real claudecode.nvim's
--- report.

local M = {}

local bash = require("codriver.hook.bash")
local test_commands = require("codriver.test_commands")

local health = vim.health
local start = health.start
local ok = health.ok
local warn = health.warn
local error_ = health.error
local info = health.info

---Codriver's Neovim floor.
---
---Higher than the vendored layer's 0.8.0 on purpose: this file calls
---`vim.health.start` and friends without the pre-0.10 `report_*` fallback, and
---the pinned toolchain (see mise.toml) is 0.12.3.
local NVIM_FLOOR = "0.10.0"

---First token of a command string — the bit that has to be executable.
---@param cmd string
---@return string
local function executable_of(cmd)
  return cmd:match("^(%S+)") or cmd
end

local function check_neovim()
  if vim.fn.has("nvim-" .. NVIM_FLOOR) == 1 then
    ok("Neovim >= " .. NVIM_FLOOR)
  else
    error_("Neovim >= " .. NVIM_FLOOR .. " is required")
  end
end

---@param config table The resolved vendored config
local function check_cli(config)
  local terminal_cmd = config.terminal_cmd
  local cmd = (type(terminal_cmd) == "string" and terminal_cmd ~= "") and terminal_cmd or "claude"
  local exe = executable_of(cmd)

  if vim.fn.executable(exe) ~= 1 then
    error_(("Claude CLI not found: '%s' is not executable"):format(exe), {
      "Install Claude Code: https://docs.anthropic.com/en/docs/claude-code",
      "Or set `claudecode.terminal_cmd` in setup() to the full path of the CLI",
    })
    return
  end

  ok(("Claude CLI: %s (%s)"):format(exe, vim.fn.exepath(exe)))
end

---The project the test commands are judged against: the one the running
---session serves, else the cwd — what a session started here would serve.
---@return string dir
---@return string source
local function current_project()
  local serving = require("codriver.hook.state").serving()
  if serving then
    return serving, "the running session's project"
  end
  return vim.fn.getcwd(), "the cwd, no session running"
end

---What codriver.test_commands.resolve needs to place a scoped entry.
local function resolve_deps()
  return {
    realpath = function(p)
      return vim.uv.fs_realpath(p)
    end,
    home = os.getenv("HOME"),
  }
end

local ATTACH_ADVICE = "Or run :CodriverAttachCmd and paste the command into a terminal of your own"

---Whether a socket_path failure only means the session is not there yet: no
---such session, or no server at all (codriver.tmux's rule: only a missing
---socket is "no server"; a socket that refuses for any other reason is not).
---@param err string|nil
---@return boolean
local function not_started(err)
  if type(err) ~= "string" then
    return false
  end
  if err:find("can't find session", 1, true) or err:find("no server running", 1, true) then
    return true
  end
  return err:find("error connecting to", 1, true) ~= nil and err:find("No such file or directory", 1, true) ~= nil
end

---Where Claude opens with `tmux` configured (c-7): the tmux version decides
---OK/ERROR, then the session — its server socket and attach command when it
---is running, or that it starts with Claude when it is not.
---@param tmux_cfg { session: string|nil }
local function check_tmux(tmux_cfg)
  local tmux = require("codriver.tmux")
  local client = tmux.new()
  local version = client:version()

  if version.reason == "missing" then
    error_("Claude opens in tmux, but tmux is not on PATH", {
      "Install tmux >= " .. tmux.MIN_VERSION .. " and make sure Neovim's PATH reaches it",
      ATTACH_ADVICE,
    })
    return
  end
  if version.reason == "too_old" then
    error_(("Claude opens in tmux, but tmux %s is older than %s"):format(version.version, tmux.MIN_VERSION), {
      "Upgrade tmux to " .. tmux.MIN_VERSION .. " or newer",
      ATTACH_ADVICE,
    })
    return
  end
  if not version.ok then
    error_("Claude opens in tmux, but tmux could not be asked its version: " .. tostring(version.err), {
      ATTACH_ADVICE,
    })
    return
  end

  local dir = current_project()
  local session = tmux_cfg.session or tmux.session_name(dir)
  -- has-session first: display-message prints the server's socket path and
  -- exits 0 even for a session that does not exist, so socket_path alone
  -- would offer an attach command for a session tmux cannot find.
  local socket = client:run({ "has-session", "-t", "=" .. session })
  if socket.ok then
    socket = client:socket_path(session)
  end
  if socket.ok then
    ok(
      ("Claude opens in tmux %s, session %s on server %s — attach with: %s"):format(
        version.version,
        session,
        socket.socket,
        tmux.attach_hint(socket.socket, session)
      )
    )
  elseif not_started(socket.err) then
    -- Not an error: the session is created when Claude first opens. Why it
    -- could not be read is shown as tmux said it, never dropped.
    ok(
      ("Claude opens in tmux %s, session %s — not running yet, :Codriver starts it (tmux: %s)"):format(
        version.version,
        session,
        tostring(socket.err)
      )
    )
  else
    -- A server or session that is there but cannot be read (permission
    -- denied, a timeout): Claude's window may not open, so not OK.
    warn(
      ("Claude opens in tmux %s, session %s, but tmux could not report its server: %s"):format(
        version.version,
        session,
        tostring(socket.err)
      ),
      { ATTACH_ADVICE }
    )
  end
end

---Where Claude opens (c-7): a tmux window when `tmux` is configured, else
---whatever the vendored terminal provider does — in-editor for native, snacks
---and auto, an external terminal for "external". The provider-availability
---checks stay: a configured snacks without snacks.nvim is still an ERROR.
---@param config table The resolved vendored config
---@param cfg table|nil the resolved codriver config
local function check_claude_opens_in(config, cfg)
  if cfg and cfg.tmux then
    check_tmux(cfg.tmux)
    return
  end

  local provider = config.terminal and config.terminal.provider or "auto"

  if type(provider) == "table" then
    info("Claude opens in a custom terminal provider (table)")
    return
  end

  if provider == "external" then
    -- The vendored get_provider()'s own test: a function, or a string with %s.
    -- Anything else and it falls back to native, so this cannot be OK.
    local opts = config.terminal and config.terminal.provider_opts
    local cmd = type(opts) == "table" and opts.external_terminal_cmd or nil
    if type(cmd) == "function" or (type(cmd) == "string" and cmd ~= "" and cmd:find("%%s")) then
      ok("Claude opens in an external terminal (provider 'external')")
    else
      warn(
        "Claude opens in the native terminal instead of an external terminal: provider 'external' needs "
          .. "provider_opts.external_terminal_cmd to be a function or a string with %s",
        { 'Set claudecode.terminal.provider_opts.external_terminal_cmd, e.g. "alacritty -e %s"' }
      )
    end
    return
  end

  if provider == "none" then
    info(
      "Claude does not open from Neovim (provider 'none'): start it yourself — :CodriverAttachCmd copies the command"
    )
    return
  end

  if provider == "auto" or provider == "snacks" then
    if pcall(require, "snacks") then
      ok(("Claude opens in-editor (provider '%s': snacks.nvim available)"):format(provider))
    elseif provider == "snacks" then
      error_("Claude opens in-editor (provider 'snacks'), but snacks.nvim is not installed")
    else
      ok("Claude opens in-editor (provider 'auto': snacks.nvim not installed, falling back to native)")
    end
    return
  end

  if provider == "native" then
    ok("Claude opens in-editor (provider 'native')")
    return
  end

  -- Not one the vendored terminal.setup() accepts: it warns and uses native.
  warn(
    ("Claude opens in-editor: provider '%s' is not one codriver knows, so the native terminal is used"):format(
      tostring(provider)
    ),
    { "Use one of: auto, snacks, native, external, none — or set `tmux`" }
  )
end

---Sorted keys of a set table, so the rendered line is stable across runs.
---@param set table<string, true>
---@return string[]
local function sorted_keys(set)
  local keys = {}
  for key in pairs(set) do
    table.insert(keys, key)
  end
  table.sort(keys)
  return keys
end

---The effective read-only Bash allowlist: hardcoded defaults plus any
---bash_allow additions (c-5). Read from the codriver module rather than the
---state file — this runs inside the editor process that already has it.
---
---A scoped `{ head|subcommand, projects }` entry (c-9) is not merged into
---the every-project list: it gets its own line naming its projects and
---whether it applies in the current project: the served one while a session
---runs, which is what the state writer resolves against. With no session the
---writer publishes no scoped entry at all; the line judges against the cwd,
---what a session started here would serve, and says so.
---@param bash_allow { heads: table|nil, git_subcommands: table|nil }|nil
local function check_bash_allowlist(bash_allow)
  bash_allow = type(bash_allow) == "table" and bash_allow or {}
  local plain, scoped = {}, {}
  for _, spec in ipairs({ { "heads", "head", "head" }, { "git_subcommands", "subcommand", "git subcommand" } }) do
    local key, name_key, label = spec[1], spec[2], spec[3]
    plain[key] = {}
    for _, entry in ipairs(type(bash_allow[key]) == "table" and bash_allow[key] or {}) do
      if type(entry) == "table" then
        scoped[#scoped + 1] = { label = label, name = entry[name_key], projects = entry.projects or {} }
      else
        table.insert(plain[key], entry)
      end
    end
  end

  local allowlist = bash.effective_allowlist(plain)
  info("Bash allowlist heads: " .. table.concat(sorted_keys(allowlist.heads), ", "))
  info("Bash allowlist git subcommands: " .. table.concat(sorted_keys(allowlist.git_subcommands), ", "))

  if #scoped == 0 then
    return
  end
  local dir, source = current_project()
  info(("Scoped Bash allowlist entries judged against %s (%s)"):format(dir, source))
  for _, entry in ipairs(scoped) do
    local here = #test_commands.resolve({ { command = entry.name, projects = entry.projects } }, dir, resolve_deps()).here
      > 0
    info(
      ("Bash allowlist %s `%s`: projects %s — %s"):format(
        entry.label,
        tostring(entry.name),
        table.concat(entry.projects, ", "),
        here and "applies here" or "does not apply here"
      )
    )
  end
end

---The configured write allowlist, reported verbatim. Unlike bash_allow, there
---is no hardcoded floor to merge in: an empty or omitted write_allow means
---nothing is writable while navigator (c-4), so an empty list here is the
---correct report, not a missing one.
---@param write_allow string[]|nil
local function check_write_allowlist(write_allow)
  info("Write allowlist: " .. table.concat(write_allow or {}, ", "))
end

---The test-commands file and every entry loaded from it (c-8): its path, or
---that it is missing or failed to load, then each entry with its projects and
---whether it applies in the current project. Read from codriver.config, which
---setup() and every :CodriverStart reload, so an edit shows here once
---:CodriverStart has picked it up — the same moment enforcement does.
---@param cfg table|nil the resolved codriver config
local function check_test_commands(cfg)
  cfg = cfg or {}
  local path = cfg.test_commands_file
  if type(path) ~= "string" then
    warn("Test commands file: none — neither $XDG_CONFIG_HOME nor $HOME gives a place for it")
  elseif cfg.test_commands_error then
    error_("Test commands file failed to load, none of its entries apply: " .. cfg.test_commands_error, {
      "Fix " .. path .. ", then run :CodriverStart to reload it",
    })
  elseif vim.uv.fs_stat(path) then
    ok("Test commands file: " .. path)
  else
    info("Test commands file: " .. path .. " (not found — no entries from it)")
  end

  local dir, source = current_project()
  info(("Test commands judged against %s (%s)"):format(dir, source))

  local deps = resolve_deps()
  for _, entry in ipairs(cfg.test_commands or {}) do
    if type(entry) == "string" then
      local origin = entry == cfg.test_command and " (opts.test_command)" or ""
      info(("Test command `%s`%s: every project — applies here"):format(entry, origin))
    elseif type(entry) == "table" then
      local here = #test_commands.resolve({ entry }, dir, deps).here > 0
      info(
        ("Test command `%s`: projects %s — %s"):format(
          entry.command,
          table.concat(entry.projects or {}, ", "),
          here and "applies here" or "does not apply here"
        )
      )
    end
  end
end

---The three things that can independently be false about a session.
---@param snapshot CodriverStatusSnapshot|table
local function check_session(snapshot)
  if not snapshot.listening then
    warn("No session: the WebSocket server is not listening", {
      "Open one with :CodriverStart",
      "Nothing listens until you ask it to — see the `auto_start` option to open a session on launch",
    })
    return
  end

  ok(("Listening on port %d"):format(snapshot.port))

  -- Separate from the port line because it fails separately: the server can be
  -- perfectly healthy while Claude has nothing to discover it by.
  if snapshot.lockfile then
    ok("Lockfile: " .. snapshot.lockfile)
  else
    error_("Lockfile missing: " .. tostring(snapshot.lockfile_path), {
      "Claude discovers this Neovim instance through the lockfile",
      "Restart the session with :CodriverStop then :CodriverStart",
    })
  end

  -- And this is the line the vendored report cannot give you. A listening
  -- server with nobody attached is the state you are in when a send silently
  -- queues, and it must never render as OK (c-4).
  if snapshot.connected then
    local count = snapshot.client_count or 1
    ok(("Claude attached (%d client%s)"):format(count, count == 1 and "" or "s"))
  else
    warn("Waiting for Claude: no client has completed the WebSocket handshake", {
      "Launch one with :Codriver",
      "A client that has connected but not upgraded is not counted here — listening is not attached",
    })
  end
end

---Render `:checkhealth codriver`.
function M.check()
  start("codriver.nvim")

  check_neovim()

  local codriver_ok, codriver = pcall(require, "codriver")
  if not codriver_ok then
    error_("Could not load the codriver module: " .. tostring(codriver))
    return
  end
  ok("codriver.nvim " .. codriver.version:string())

  local vendor_ok, vendor = pcall(require, "codriver.vendor.claudecode")
  if not vendor_ok then
    error_("Could not load the vendored protocol layer: " .. tostring(vendor))
    return
  end

  if not (vendor.state and vendor.state.initialized) then
    error_("setup() has not been called", {
      'Call require("codriver").setup({}) — or hand the same table to your plugin manager\'s `opts`',
    })
    return
  end

  local config = vendor.state.config or {}
  check_cli(config)
  check_claude_opens_in(config, codriver.config)
  check_bash_allowlist(codriver.config and codriver.config.bash_allow)
  check_write_allowlist(codriver.config and codriver.config.write_allow)
  check_test_commands(codriver.config)

  check_session(require("codriver.session").snapshot())
end

return M
