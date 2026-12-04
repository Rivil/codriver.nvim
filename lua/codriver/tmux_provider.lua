---@brief The tmux terminal provider: Claude in a window of a tmux session.
---
---A custom provider in the vendored terminal's shape (the seven functions
---validate_and_enhance_provider requires). codriver injects it as
---claudecode.terminal.provider when `tmux` is configured.
---
---Ownership is never remembered. Every call looks the window up live, by the
---`@codriver_owner` tag carrying this Neovim's address and pid, across every
---session (codriver.tmux own_window). So a reloaded module, a renamed session,
---a recycled `@id` after a tmux restart or a second Neovim on the same session
---can never make this one reuse, focus or kill a window that is not its own
---(c-12) — and while its own window lives, nothing here opens another (c-3).
---
---Nothing raises. A failure is notified at ERROR and kept for take_error(),
---which :CodriverStart reads to put the cause in its result line (c-6). The
---provider always reports itself available: answering "no" would make the
---vendored get_provider() fall back to an in-editor native pane, which c-6
---forbids when tmux was asked for.

local tmux = require("codriver.tmux")

local M = {}

---@class CodriverTmuxProviderDeps
---@field client CodriverTmuxClient
---@field serving fun(): string|nil the served project directory
---@field owner fun(): string this Neovim's ownership token
---@field notify fun(message: string, level: integer)

---@type { session: string|nil }
local options = {}

---@type CodriverTmuxProviderDeps|nil
local injected = nil

---@type string|nil
local last_error = nil

---Real deps, built on demand (never at module load).
---@return CodriverTmuxProviderDeps
local function default_deps()
  return {
    client = tmux.new(),
    serving = function()
      return require("codriver.hook.state").serving()
    end,
    owner = function()
      return tmux.owner_token(vim.v.servername, vim.fn.getpid())
    end,
    notify = function(message, level)
      vim.notify(message, level)
    end,
  }
end

---@return CodriverTmuxProviderDeps
local function deps()
  if not injected then
    injected = default_deps()
  end
  return injected
end

---Set the provider's options: the configured session name (nil means the
---`codriver-<project basename>` default) and, for specs, injected deps.
---@param opts { session: string|nil, deps: CodriverTmuxProviderDeps|nil }|nil
function M.configure(opts)
  opts = opts or {}
  options = { session = opts.session }
  injected = opts.deps
  last_error = nil
end

---The last failure, cleared on read.
---@return string|nil
function M.take_error()
  local err = last_error
  last_error = nil
  return err
end

---Record and announce a failure. Never raises.
---@param cause string
local function fail(cause)
  last_error = cause .. " — run :CodriverAttachCmd to start Claude in a terminal of your own"
  deps().notify("codriver: Claude could not open in tmux: " .. last_error, vim.log.levels.ERROR)
end

---The live window this Neovim owns, or nil. A lookup that fails is a failure,
---not "no window": guessing "none" could open a second Claude (c-3).
---@return string|nil window
---@return boolean ok false when tmux could not be asked (already reported)
local function owned()
  local d = deps()
  local window, err = d.client:own_window(d.owner())
  if err then
    fail(err)
    return nil, false
  end
  return window, true
end

---Bring this Neovim's Claude window forward, or start one.
---@param cmd_string string vendored Claude command (shell text)
---@param env_table table<string, string> vendored Claude environment
local function show_or_launch(cmd_string, env_table)
  local d = deps()
  last_error = nil

  local version = d.client:version()
  if not version.ok then
    fail(version.err)
    return
  end

  local window, ok = owned()
  if not ok then
    return
  end
  if window then
    local selected = d.client:select_window(window, d.owner())
    if not selected.ok then
      fail(selected.err)
    end
    return
  end

  -- The project directory the session serves, never effective_config.cwd or
  -- getcwd(): the Claude that connects back has to be in the project the
  -- session's enforcement is keyed on.
  local dir = d.serving()
  if not dir then
    fail("no project directory is being served")
    return
  end

  local session = options.session or tmux.session_name(dir)
  local ensured = d.client:ensure_session(session, dir)
  if not ensured.ok then
    fail(ensured.err)
    return
  end

  local launched = d.client:launch_window({
    session = session,
    dir = dir,
    env = env_table or {},
    cmd = cmd_string,
    owner = d.owner(),
  })
  if not launched.ok then
    fail(launched.err)
  end
end

---The session name Claude's window goes in for `dir`.
---@param dir string
---@return string
function M.session_for(dir)
  return options.session or tmux.session_name(dir)
end

---Type `text` into this Neovim's Claude window: the tmux counterpart of the
---vendored send_to_terminal, which needs a buffer the tmux provider never has.
---Never launches a window — a send with no Claude to receive it is reported,
---not answered by starting one. Line endings are normalised to LF first, as
---the vendored send does, so the only submit is the Enter `submit` adds.
---@param text string
---@param opts { submit: boolean|nil }|nil `submit` defaults to true
---@return boolean sent
function M.send(text, opts)
  local d = deps()
  if type(text) ~= "string" or text == "" then
    d.notify("codriver: nothing to send", vim.log.levels.WARN)
    return false
  end
  local submit = not (opts and opts.submit == false)

  local owner = d.owner()
  local window, err = d.client:own_window(owner)
  if err then
    d.notify("codriver: could not send to Claude in tmux: " .. err, vim.log.levels.ERROR)
    return false
  end
  if not window then
    d.notify("codriver: no Claude window in tmux for this Neovim — run :CodriverStart", vim.log.levels.WARN)
    return false
  end

  local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")
  local res = d.client:paste(window, owner, normalized, submit)
  if not res.ok then
    d.notify("codriver: could not send to Claude in tmux: " .. tostring(res.err), vim.log.levels.ERROR)
    return false
  end
  return true
end

-- --------------------------------------------- the vendored provider shape ---

---@param _ table vendored terminal config (split side etc.), which tmux has no use for
function M.setup(_) end

---@param cmd_string string
---@param env_table table<string, string>
function M.open(cmd_string, env_table)
  show_or_launch(cmd_string, env_table)
end

---Kill this Neovim's Claude window, if it has one. Only ever its own.
function M.close()
  local d = deps()
  last_error = nil
  local version = d.client:version()
  if version.reason == "missing" or version.reason == "too_old" then
    -- No usable tmux: codriver never launched anything into one.
    return
  end
  if not version.ok then
    -- tmux is there but could not be asked (a timeout, say): this Neovim's
    -- Claude may still be running, and :CodriverStop promised to end it.
    fail(version.err)
    return
  end
  local window, ok = owned()
  if not ok or not window then
    return
  end
  local killed = d.client:kill_window(window, d.owner())
  if not killed.ok then
    fail(killed.err)
  end
end

---Never kills: the vendored external provider's toggle closes a running
---Claude, which here would end a conversation the user can only see in
---another terminal. Brings the window forward, or starts one.
---@param cmd_string string
---@param env_table table<string, string>
function M.simple_toggle(cmd_string, env_table)
  show_or_launch(cmd_string, env_table)
end

---Selects this Neovim's window in its tmux session (an attached client shows
---it); it cannot raise the terminal application itself. Starts one if none.
---@param cmd_string string
---@param env_table table<string, string>
function M.focus_toggle(cmd_string, env_table)
  show_or_launch(cmd_string, env_table)
end

---Called by the vendored layer to make Claude visible without taking focus.
---A tmux window is as visible as the user's terminal makes it, and selecting
---it would switch an attached client's view: nothing to do, and never a launch.
function M.ensure_visible() end

---Claude runs outside Neovim: there is no buffer.
---@return nil
function M.get_active_bufnr()
  return nil
end

---Always true — see the module comment.
---@return boolean
function M.is_available()
  return true
end

---@return nil
function M._get_terminal_for_test()
  return nil
end

return M
