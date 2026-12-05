---@brief Opening, closing and inspecting a codriver session.
---
--- Two entry points, deliberately distinct:
---
---   * `ensure_server()` brings the WebSocket server up and touches nothing
---     else. It is what the terminal-opening commands call as a pre-flight, so
---     that the vendored handler is still the one thing that owns the terminal.
---   * `start()` is `ensure_server()` plus one terminal — the `:CodriverStart`
---     path, where the user is asking for a session *and* somewhere to talk to
---     it.
---
--- Everything returns a structured result rather than printing. Who reports
--- what, and how loudly, belongs to the command layer; a session that notified
--- on its own would talk over `:checkhealth` and over the status line both.
---
--- Selection tracking is conspicuously absent. The vendored `start`/`stop` pair
--- already arm and clear it, both gated on `config.track_selection` — so arming
--- it here would make that opt-out inert and strand `ClaudeCodeSelection`
--- autocmds past `:CodriverStop`. The wrapper's whole job is to leave that
--- alone.
---
--- With `tmux` configured, Claude's terminal is codriver.tmux_provider's window
--- rather than an in-editor pane. `start()` and `stop()` are told so through
--- `opts.tmux`: the provider never raises, so its failure has to be read back
--- out of it (take_error) to reach the result, and its window outlives the
--- server unless `stop()` kills it (locked: window_lifetime). Without `tmux`
--- neither path makes a single tmux call (c-11).

local M = {}

---@class CodriverSessionOptions
---@field tmux boolean|nil Claude's terminal is codriver.tmux_provider's window.

---Reached at call time, never at module load, same as `vendor()` below: an
---eager top-level require would bind these before a spec's `before_each` can
---swap `package.loaded` with a fake, so busted would always be exercising the
---real module regardless of what a test tries to install in its place.
---@return table
local function claude_settings()
  return require("codriver.hook.claude_settings")
end

---Named `hook_state`, not `state`: `ensure_server()` and `stop()` below each
---already alias the vendored session table to a local `state` of their own.
---@return table
local function hook_state()
  return require("codriver.hook.state")
end

---Reached at call time, never at module load: requiring the vendored layer
---eagerly would spin up the protocol modules just because something asked
---about status, and it would put them beyond the reach of a fake.
---@return table
local function vendor()
  return require("codriver.vendor.claudecode")
end

---Reached at call time, like the others above, so a spec can fake them — and
---only ever reached with `tmux` configured.
---@return table
local function tmux_provider()
  return require("codriver.tmux_provider")
end

---@return table
local function tmux()
  return require("codriver.tmux")
end

---Absolute path to codriver's own plugin root — three levels up from this
---file (lua/codriver/session.lua). Derived from this module's own source
---rather than runtimepath scanning, so it resolves correctly regardless of
---how a plugin manager installs or symlinks codriver.
---@return string
local function plugin_root()
  local source = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(vim.fn.resolve(source), ":p:h:h:h")
end

---The command registered as codriver's PreToolUse hook — the same one
---scripts/codriver-hook.lua is: `nvim --clean -l`, so it runs with no user
---config and no runtimepath.
---@return string
local function hook_command()
  return ("nvim --clean -l %s/scripts/codriver-hook.lua"):format(plugin_root())
end

---The command registered as codriver's Stop hook — ambient review on save
---(c-4). Same `--clean -l` shape as the PreToolUse hook.
---@return string
local function review_hook_command()
  return ("nvim --clean -l %s/scripts/codriver-review-hook.lua"):format(plugin_root())
end

---The command registered as codriver's UserPromptSubmit hook — the per-prompt
---role context (c-4). Same `--clean -l` shape as the other two hooks.
---@return string
local function prompt_hook_command()
  return ("nvim --clean -l %s/scripts/codriver-prompt-hook.lua"):format(plugin_root())
end

---The command registered as codriver's SessionStart hook — the inbox
---instructions a linked Claude starts with (c-6). Same `--clean -l` shape.
---@return string
local function session_hook_command()
  return ("nvim --clean -l %s/scripts/codriver-session-hook.lua"):format(plugin_root())
end

---Fires at most once per session: a non-default terminal cwd is out of this
---phase's scope, and enforcement armed at `vim.fn.getcwd()` regardless would
---otherwise look installed while quietly watching the wrong directory.
local warned_cwd_scope = false

---Register codriver's PreToolUse, Stop, UserPromptSubmit and SessionStart
---hooks against the current working directory.
---Called on every `ensure_server()`, including when a session is already
---running — that is the one call every `:Codriver*` preflight goes through,
---so it is the one place arming can be guaranteed.
---@return string dir The directory the hooks were registered in.
local function arm()
  local config = (vendor().state or {}).config or {}
  local term_cfg = config.terminal or {}

  if not warned_cwd_scope and (term_cfg.cwd or term_cfg.cwd_provider or term_cfg.git_repo_cwd) then
    warned_cwd_scope = true
    vim.notify(
      "codriver: a non-default terminal cwd (cwd / cwd_provider / git_repo_cwd) is configured — enforcement is "
        .. "armed against vim.fn.getcwd() only, which may not be where the CLI actually launches",
      vim.log.levels.WARN
    )
  end

  local dir = vim.fn.getcwd()
  local settings_path = dir .. "/.claude/settings.local.json"
  claude_settings().install(settings_path, hook_command())
  -- A separate install() call, not a single merged write: install() is what
  -- keeps this atomic (read-merge-write), and merge()'s hook_event param
  -- (t-7) means this second pass only ever touches hooks.Stop, leaving the
  -- hooks.PreToolUse entry the call above just wrote untouched.
  claude_settings().install(settings_path, review_hook_command(), "Stop")
  -- Likewise for hooks.UserPromptSubmit: merge() keeps the user's own prompt
  -- hooks there and replaces only codriver's entry (c-9).
  claude_settings().install(settings_path, prompt_hook_command(), "UserPromptSubmit")
  -- And hooks.SessionStart, matched on the sources a session starts from.
  claude_settings().install(
    settings_path,
    session_hook_command(),
    "SessionStart",
    claude_settings().SESSION_START_MATCHER
  )
  return dir
end

---Test-only: forget whether the cwd-scope warning already fired. "Once" means
---once per real session; busted needs a way back to a clean slate between
---specs, the same reason codriver.role carries its own `_reset()`.
function M._reset()
  warned_cwd_scope = false
end

---@return table|nil
local function vendor_module(name)
  local ok, module = pcall(require, "codriver.vendor.claudecode." .. name)
  if not ok then
    return nil
  end
  return module
end

---@class CodriverStartResult
---@field started boolean Whether this call brought the server up.
---@field already_running boolean Whether a session was already live.
---@field port integer|nil The port the server is listening on.
---@field error string|nil Why the server could not be started.
---@field terminal_error string|nil Why the terminal could not be opened, if it could not.
---@field tmux CodriverTmuxWindowInfo|nil Where Claude's tmux window is, when it opened in one.

---@class CodriverTmuxWindowInfo
---@field session string The tmux session Claude's window is in.
---@field attach_hint string|nil The command that attaches a terminal to it.
---@field err string|nil Why there is no attach_hint: tmux could not report its server.

---Bring the server up if it is not already, without opening a terminal.
---@return CodriverStartResult
function M.ensure_server()
  local claudecode = vendor()
  local state = claudecode.state or {}

  local dir = arm()

  if state.server then
    -- Not an error. Asking for a session you already have should tell you
    -- where it is, not fail (c-1) — and the vendored start() would answer
    -- `false, "Already running"`, which every caller would have to special-case.
    --
    -- Nor a new project directory: arm() above just re-registered the hooks
    -- in whatever the cwd is now, but the session's project stays the one it
    -- started in — the record moving with every :cd would hand an unlinked
    -- Claude's enforcement to wherever the editor happened to wander.
    return { started = false, already_running = true, port = state.port }
  end

  -- `false` suppresses the vendored startup notification: the command layer
  -- reports this in codriver's own words.
  local ok, result = claudecode.start(false)

  if not ok then
    return { started = false, already_running = false, error = tostring(result) }
  end

  -- Only here, on the stopped->started transition: the record names a project
  -- directory exactly while a session is serving it (liveness_means_session_running).
  -- set_serving() republishes the last full record, which is also what restores
  -- it — in-memory role and all — after a :CodriverStop deleted it.
  hook_state().set_serving(dir)

  return {
    started = true,
    already_running = false,
    port = tonumber(result) or (claudecode.state or {}).port,
  }
end

---Where this session's tmux Claude window is, for the user to attach to: the
---session it went in and the command that attaches a terminal there.
---@return CodriverTmuxWindowInfo|nil nil when no project is being served
local function tmux_window()
  local dir = hook_state().serving()
  if not dir then
    return nil
  end
  local session = tmux_provider().session_for(dir)
  local socket = tmux().new():socket_path(session)
  if not socket.ok then
    -- Claude did open; only the hint is missing. Said, not dropped.
    return { session = session, err = socket.err }
  end
  return { session = session, attach_hint = tmux().attach_hint(socket.socket, session) }
end

---Kill this Neovim's tmux Claude window, if it has one — only ever its own
---(codriver.tmux_provider looks it up by owner tag). Synchronous: called from
---VimLeavePre too, where nothing asynchronous would get to run.
---
---The provider has already notified any failure at ERROR; it is returned so a
---caller can carry it in a result rather than report it twice.
---@return string|nil err why the window could not be killed
function M.kill_tmux_window()
  local provider = tmux_provider()
  provider.close()
  return provider.take_error()
end

---Open a session and a terminal to talk to it.
---@param opts CodriverSessionOptions|nil
---@return CodriverStartResult
function M.start(opts)
  opts = opts or {}
  local result = M.ensure_server()

  -- Server first, terminal second. The vendored terminal builds the CLI's
  -- environment when it opens, and with no server listening there is no
  -- CLAUDE_CODE_SSE_PORT to put in it — the terminal would come up running a
  -- Claude that can never connect back (c-2).
  if result.error then
    return result
  end

  local terminal = vendor_module("terminal")
  if not terminal or type(terminal.open) ~= "function" then
    result.terminal_error = "the vendored terminal module is unavailable"
    return result
  end

  local ok, err = pcall(terminal.open, {})
  if not ok then
    -- The server is up and the session is real; the user just has no terminal.
    -- Reported, not raised.
    result.terminal_error = tostring(err)
  end

  if opts.tmux then
    -- The tmux provider never raises: a missing or too-old tmux, or a launch
    -- that failed, is kept for take_error() instead. Read either way, so a
    -- failure is never left behind for a later call to pick up (c-6).
    local failure = tmux_provider().take_error()
    if not result.terminal_error and failure then
      result.terminal_error = failure
    end
    if not result.terminal_error then
      result.tmux = tmux_window()
    end
  end

  return result
end

---@class CodriverStopResult
---@field stopped boolean Whether this call tore a session down.
---@field already_stopped boolean Whether there was nothing to stop.
---@field port integer|nil The port that was torn down.
---@field error string|nil Why the session could not be stopped.
---@field terminal_error string|nil Why the tmux Claude window could not be killed.

---Shut the session down.
---@param opts CodriverSessionOptions|nil
---@return CodriverStopResult
function M.stop(opts)
  opts = opts or {}
  local claudecode = vendor()
  local state = claudecode.state or {}

  if not state.server then
    return { stopped = false, already_stopped = true }
  end

  local port = state.port
  local ok, err = claudecode.stop()

  if not ok then
    return { stopped = false, already_stopped = false, port = port, error = tostring(err) }
  end

  -- The settings registration deliberately survives — settings_delivery's
  -- accepted cost, inert without a state file. Clearing the state file itself
  -- is what disarms: no_session_behaviour means a plain `claude` run in this
  -- repo must not still be refused now that Neovim is not behind it. clear()
  -- also forgets the served project directory, so nothing republished before
  -- the next start can carry one.
  hook_state().clear()

  -- Deliberately not checked against the lockfile. The vendored stop() warns
  -- and carries on when the lockfile has already gone, and so should this: a
  -- session torn down is torn down, whoever removed the file (c-5).
  local result = { stopped = true, already_stopped = false, port = port }

  -- After the server is down, never before a failed stop: a session that is
  -- still up keeps its Claude. The in-editor pane is left as it always was —
  -- only a tmux window would outlive the session unseen (window_lifetime).
  if opts.tmux then
    result.terminal_error = M.kill_tmux_window()
  end

  return result
end

---Where the lockfile for `port` would be, according to the vendored layer.
---@param port integer|nil
---@return string|nil
local function lockfile_path(port)
  if not port then
    return nil
  end
  local lockfile = vendor_module("lockfile")
  if not lockfile or not lockfile.lock_dir then
    return nil
  end
  return ("%s/%d.lock"):format(lockfile.lock_dir, port)
end

---What the session looks like right now.
---@return CodriverStatusSnapshot|table
function M.snapshot()
  local claudecode = vendor()
  local server = (claudecode.state or {}).server

  if not server or type(server.get_status) ~= "function" then
    return { listening = false, connected = false, client_count = 0 }
  end

  local status = server.get_status() or {}
  local port = status.port or (claudecode.state or {}).port

  -- Computed here rather than delegated to the vendored is_claude_connected(),
  -- which falls back to `client_count > 0` when it has no client info. That
  -- fallback reports a bare TCP connection — or a stale count — as Claude, and
  -- reporting listening as connected is the one thing the status surface must
  -- never do (c-4). A client counts only once it has completed the WebSocket
  -- upgrade.
  local connected = false
  for _, info in ipairs(status.clients or {}) do
    if info.handshake_complete == true then
      connected = true
      break
    end
  end

  local path = lockfile_path(port)
  local present = path ~= nil and vim.fn.filereadable(path) == 1

  return {
    listening = status.running == true,
    port = port,
    connected = connected,
    client_count = status.client_count or 0,
    -- `lockfile` is the file that is actually there; `lockfile_path` is where
    -- it should be either way. A listening server whose lockfile has been
    -- unlinked is invisible to Claude, and naming the absent path is the only
    -- useful thing to say about it.
    lockfile = present and path or nil,
    lockfile_path = path,
  }
end

return M
