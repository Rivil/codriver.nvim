---@brief :CodriverAttachCmd — one shell line that starts a linked Claude anywhere.
---
---The line is `cd -- <dir> && env K=V … <claude command>`: the session's
---project directory, the exact environment the vendored terminal would hand an
---in-editor Claude, and the configured Claude command. Pasted into any terminal
---on this host it starts a Claude that connects back to this Neovim (c-4).
---
---Quoting has to survive sh, bash, zsh and fish alike, byte-for-byte (c-10).
---Single quotes are literal in all four except for two characters fish still
---escapes inside them: `\'` and `\\`. So a quoted word is single-quoted runs
---with every `'` and `\` kept outside them as `\'` / `\\`, which every one of
---those shells reads as the bare character. A newline has no single-line
---spelling that all of them share (`$'\n'` is bash/zsh only), so a dir or env
---value holding one is refused rather than emitted across two lines.
---
---Pure except run(): env() and command() take everything as arguments, and
---run()'s world (server, registers, messages) comes in through `deps`.

local M = {}

---Hosts an IDE WebSocket on loopback must never be proxied to.
local LOOPBACK = { "localhost", "127.0.0.1", "::1" }

---Merge comma-separated no_proxy lists, order-preserving and de-duplicated,
---with the loopback hosts guaranteed last. A copy of the vendored terminal's
---no_proxy_with_loopback (local there, and vendor/ is not edited).
---@param ... string|nil
---@return string
local function no_proxy_with_loopback(...)
  local entries, seen = {}, {}
  local function add(entry)
    entry = entry:gsub("^%s+", ""):gsub("%s+$", "")
    if entry ~= "" and not seen[entry] then
      seen[entry] = true
      entries[#entries + 1] = entry
    end
  end
  for i = 1, select("#", ...) do
    local value = select(i, ...)
    if type(value) == "string" then
      for entry in value:gmatch("[^,]+") do
        add(entry)
      end
    end
  end
  for _, host in ipairs(LOOPBACK) do
    add(host)
  end
  return table.concat(entries, ",")
end

---The environment a Claude started from the attach command gets: the same
---table the vendored get_claude_command_and_env builds for an in-editor one.
---@param port integer|nil the server's port
---@param config_env table<string, string>|nil claudecode.env (CODRIVER_* included)
---@param getenv fun(name: string): string|nil Neovim's own environment
---@return table<string, string>
function M.env(port, config_env, getenv)
  local env = {
    ENABLE_IDE_INTEGRATION = "true",
    FORCE_CODE_TERMINAL = "true",
  }
  if port then
    env.CLAUDE_CODE_SSE_PORT = tostring(port)
  end
  for key, value in pairs(config_env or {}) do
    env[key] = value
  end
  local no_proxy = no_proxy_with_loopback(getenv("no_proxy"), getenv("NO_PROXY"), env.no_proxy, env.NO_PROXY)
  env.no_proxy = no_proxy
  env.NO_PROXY = no_proxy
  return env
end

---Quote one word so sh, bash, zsh and fish all read it back byte-equal.
---@param word string
---@return string
function M.quote(word)
  if word == "" then
    return "''"
  end
  if not word:find("[^%w%-%./_=@:,+]") then
    return word
  end
  local out = {}
  local run_start = 1
  for i = 1, #word + 1 do
    local c = word:sub(i, i)
    if c == "'" or c == "\\" or c == "" then
      if i > run_start then
        out[#out + 1] = "'" .. word:sub(run_start, i - 1) .. "'"
      end
      if c ~= "" then
        out[#out + 1] = "\\" .. c
      end
      run_start = i + 1
    end
  end
  return table.concat(out)
end

---The attach command for `dir`, `env` and the vendored Claude command.
---
---`claude_cmd` is shell text — the vendored `terminal_cmd`, e.g.
---`claude --resume` — so it is emitted as shell words, exactly as the
---in-editor providers run it, never quoted into one program name.
---@param dir string the project directory
---@param env table<string, string>
---@param claude_cmd string|nil nil or "" means `claude`
---@return string|nil command
---@return string|nil err names the dir or env key that cannot be carried
function M.command(dir, env, claude_cmd)
  if dir:find("\n", 1, true) then
    return nil,
      ("the project directory %s contains a newline, which one shell line cannot carry"):format((dir:gsub("\n", "\\n")))
  end

  local keys = {}
  for key in pairs(env) do
    keys[#keys + 1] = key
  end
  table.sort(keys)

  local words = { "cd", "--", M.quote(dir), "&&", "env" }
  for _, key in ipairs(keys) do
    local value = tostring(env[key])
    if key:find("\n", 1, true) or value:find("\n", 1, true) then
      return nil, ("environment variable %s contains a newline, which one shell line cannot carry"):format(key)
    end
    words[#words + 1] = M.quote(key .. "=" .. value)
  end

  if claude_cmd == nil or claude_cmd == "" then
    claude_cmd = "claude"
  end
  if claude_cmd:find("\n", 1, true) then
    return nil, "terminal_cmd contains a newline, which one shell line cannot carry"
  end
  words[#words + 1] = claude_cmd

  return table.concat(words, " ")
end

---@class CodriverAttachDeps
---@field ensure_server fun(): CodriverStartResult
---@field serving fun(): string|nil the served project directory
---@field claude_config fun(): { terminal_cmd: string|nil, env: table|nil } the vendored config
---@field getenv fun(name: string): string|nil
---@field has_clipboard fun(): boolean
---@field setreg fun(register: string, text: string)
---@field notify fun(message: string, level: integer)
---@field echo fun(message: string)

---The deps a real Neovim uses, built on demand.
---@return CodriverAttachDeps
function M.default_deps()
  return {
    ensure_server = function()
      return require("codriver.session").ensure_server()
    end,
    serving = function()
      return require("codriver.hook.state").serving()
    end,
    claude_config = function()
      local claudecode = require("codriver.vendor.claudecode")
      return (claudecode.state or {}).config or {}
    end,
    getenv = os.getenv,
    has_clipboard = function()
      return vim.fn.has("clipboard") == 1
    end,
    setreg = function(register, text)
      vim.fn.setreg(register, text)
    end,
    notify = function(message, level)
      vim.notify(message, level)
    end,
    echo = function(message)
      vim.api.nvim_echo({ { message } }, true, {})
    end,
  }
end

---:CodriverAttachCmd. Brings the server up if needed, builds the command,
---copies it to `+` (the unnamed register when there is no clipboard) and
---echoes it. Any failure is one ERROR and nothing copied.
---@param deps CodriverAttachDeps|nil
---@return string|nil command what was copied
---@return string|nil err why nothing was
function M.run(deps)
  deps = deps or M.default_deps()

  local function fail(err)
    deps.notify("codriver: no attach command — " .. err, vim.log.levels.ERROR)
    return nil, err
  end

  local server = deps.ensure_server()
  if server.error then
    return fail("the server could not be started: " .. server.error)
  end

  local dir = deps.serving()
  if not dir then
    return fail("no project directory is being served")
  end

  local config = deps.claude_config() or {}
  local command, err = M.command(dir, M.env(server.port, config.env, deps.getenv), config.terminal_cmd)
  if not command then
    return fail(err)
  end

  local register = deps.has_clipboard() and "+" or '"'
  deps.setreg(register, command)
  deps.echo(("codriver: attach command copied to the %s register: %s"):format(register, command))
  return command, nil
end

return M
