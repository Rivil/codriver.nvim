---@brief The tmux CLI layer: every call codriver makes to the `tmux` binary.
---
---Argv only, never a shell string: each call is a list handed to the runner,
---so a project dir or env value reaches tmux byte-for-byte whatever it holds
---(c-10). The one shell in the path is the `sh -c` Claude itself runs under,
---because the vendored terminal command is shell text (see claude_argv).
---
---Nothing here touches vim.* at load or in a pure helper: the runner and the
---executable lookup are injected through `M.new(deps)`, and only the default
---deps reach for vim.system / vim.fn.exepath, lazily. Every client call is
---synchronous with a timeout and returns a result table; none of them raises.
---
---Targets:
---  * A session target is always `=<name>`: without the `=`, tmux prefix-matches,
---    so `-t codriver-foo` would land in `codriver-foobar`.
---  * A window target is always its `@<id>`, which tmux never prefix-matches.
---    `=@<id>` is not an exact match in tmux: it resolves to nothing useful.
---
---Ownership is the `@codriver_owner` window option, set to `<address>:<pid>` of
---the Neovim that launched the window. It is looked up live every time, across
---every session (`list-windows -a`), so a renamed session or a restarted tmux
---server that recycles `@<id>`s never makes one Neovim touch another's window
---(c-12).

local M = {}

---Oldest tmux codriver supports: `new-window -e` and multi-argument commands
---that tmux execs directly, without a shell, both arrived in 3.0.
M.MIN_MAJOR = 3
M.MIN_MINOR = 0
M.MIN_VERSION = "3.0"

---The window option that records which Neovim owns a Claude window.
M.OWNER_OPTION = "@codriver_owner"

---How long one tmux call may take before it counts as failed.
M.TIMEOUT_MS = 5000

---Exit code vim.system reports for a command killed at its timeout.
local TIMEOUT_CODE = 124

---@class CodriverTmuxRunResult
---@field code integer
---@field stdout string|nil
---@field stderr string|nil

---@class CodriverTmuxDeps
---@field run fun(argv: string[], opts: { timeout: integer, stdin: string|nil }): CodriverTmuxRunResult runs argv (argv[1] is the tmux path), feeding `stdin` when set; may raise
---@field exepath fun(name: string): string absolute path of `name` on PATH, "" when absent
---@field timeout integer|nil per-call timeout in ms; M.TIMEOUT_MS when nil

---@class CodriverTmuxResult
---@field ok boolean
---@field err string|nil set when ok is false

---Shell-quote one word for POSIX sh. Used only for text a human will paste
---(attach_hint), never for anything codriver runs itself.
---@param word string
---@return string
local function shell_quote(word)
  if word ~= "" and not word:find("[^%w%-%./_=@:,+]") then
    return word
  end
  return "'" .. word:gsub("'", "'\\''") .. "'"
end

---Trim surrounding whitespace, including the trailing newline tmux prints.
---@param s string|nil
---@return string
local function trim(s)
  return ((s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

---OpenBSD's base tmux reports the OpenBSD release (`tmux openbsd-7.4`), not its
---own. 6.7 is the first release whose base tmux is >= 3.0.
M.OPENBSD_MIN_MAJOR = 6
M.OPENBSD_MIN_MINOR = 7

---@param major integer
---@param minor integer
---@param min_major integer
---@param min_minor integer
---@return boolean
local function older(major, minor, min_major, min_minor)
  return major < min_major or (major == min_major and minor < min_minor)
end

---@param version string
---@return table
local function too_old(version)
  return {
    ok = false,
    reason = "too_old",
    version = version,
    err = ("tmux %s is too old: codriver needs tmux >= %s"):format(version, M.MIN_VERSION),
  }
end

---Parse `tmux -V` output.
---
---Accepts `tmux 3.4`, `tmux 3.7b`, release candidates like `tmux 3.5-rc` or
---`tmux 3.0-rc5` (compared on their `<major>.<minor>`), development builds like
---`tmux next-3.6`, and OpenBSD's base tmux, `tmux openbsd-7.4`, whose number is
---the OpenBSD release: it is checked against OPENBSD_MIN_*, and carries no
---tmux major/minor. Anything else (e.g. `tmux master`, `tmux 3`, or nothing at
---all) is unparsed, never guessed at.
---@param raw string|nil
---@return { ok: boolean, version: string|nil, major: integer|nil, minor: integer|nil, reason: string|nil, err: string|nil }
function M.parse_version(raw)
  local text = trim(raw)

  local openbsd = text:match("^tmux%s+(openbsd%-%d+%.%d+)$")
  if openbsd then
    local major, minor = openbsd:match("(%d+)%.(%d+)$")
    if older(tonumber(major), tonumber(minor), M.OPENBSD_MIN_MAJOR, M.OPENBSD_MIN_MINOR) then
      return too_old(openbsd)
    end
    return { ok = true, version = openbsd }
  end

  local version = text:match("^tmux%s+next%-(%d+%.%d+%a*)$")
    or text:match("^tmux%s+(%d+%.%d+%a*)$")
    or text:match("^tmux%s+(%d+%.%d+%a*%-%w+)$")
  if not version then
    return {
      ok = false,
      reason = "unparsed",
      err = ("could not read a tmux version from %q"):format(text),
    }
  end

  local major, minor = version:match("^(%d+)%.(%d+)")
  major, minor = tonumber(major), tonumber(minor)
  if older(major, minor, M.MIN_MAJOR, M.MIN_MINOR) then
    local result = too_old(version)
    result.major, result.minor = major, minor
    return result
  end

  return { ok = true, version = version, major = major, minor = minor }
end

---The default session name for a project: `codriver-<basename of dir>`.
---
---tmux rewrites `.` and `:` in a session name to `_` itself, and escapes
---control characters, so a name holding any of them would never be found
---again by an exact-match lookup. They are replaced here instead, so the name
---codriver asks for is the name tmux keeps (locked: tmux_session). Other bytes,
---UTF-8 included, are kept as they are.
---@param dir string absolute project directory
---@return string
function M.session_name(dir)
  local base = dir:gsub("/+$", ""):match("([^/]*)$") or ""
  if base == "" then
    base = "root"
  end
  base = base:gsub("[%.:%c]", "_")
  return "codriver-" .. base
end

---The ownership token for a Neovim: its server address and pid.
---@param address string Neovim's v:servername
---@param pid integer Neovim's process id
---@return string
function M.owner_token(address, pid)
  return ("%s:%d"):format(address, pid)
end

---The argv tmux runs for Claude.
---
---The vendored terminal command is shell text (`terminal_cmd .. " " ..
---cmd_args`, e.g. `claude --resume --model x`), and the in-editor providers run
---it through a shell. So does this: `sh -c 'exec <cmd>'` word-splits it the
---same way, and `exec` leaves Claude as the window's process. Handing tmux a
---single argument would also go through a shell, but through the user's
---`default-shell`, which may not be POSIX (fish). Two or more arguments make
---tmux exec the argv directly, so the shell is always `sh`.
---@param cmd string vendored command string
---@return string[]
function M.claude_argv(cmd)
  return { "sh", "-c", "exec " .. cmd }
end

---The command a human pastes into another terminal to see Claude's window:
---`tmux -S <socket> attach -t =<session>`, both words shell-quoted.
---@param socket string tmux server socket path
---@param session string session name
---@return string
function M.attach_hint(socket, session)
  return ("tmux -S %s attach -t %s"):format(shell_quote(socket), shell_quote("=" .. session))
end

---The deps a real Neovim uses. Built on demand, never at module load.
---@return CodriverTmuxDeps
function M.default_deps()
  return {
    run = function(argv, opts)
      return vim.system(argv, { text = true, timeout = opts.timeout, stdin = opts.stdin }):wait()
    end,
    exepath = function(name)
      return vim.fn.exepath(name)
    end,
  }
end

---@class CodriverTmuxClient
---@field private deps CodriverTmuxDeps
local Client = {}
Client.__index = Client

---A tmux client over injected deps (or the real ones when `deps` is nil).
---@param deps CodriverTmuxDeps|nil
---@return CodriverTmuxClient
function M.new(deps)
  return setmetatable({ deps = deps or M.default_deps() }, Client)
end

---Run one tmux command. Never raises: a missing binary, a runner that throws,
---a timeout and a non-zero exit all come back as `{ ok = false, err = ... }`.
---@param args string[] tmux arguments, without the binary
---@param stdin string|nil fed to tmux's standard input (load-buffer's `-`)
---@return { ok: boolean, stdout: string|nil, err: string|nil }
function Client:run(args, stdin)
  local exe = self.deps.exepath("tmux")
  if type(exe) ~= "string" or exe == "" then
    return { ok = false, err = "tmux is not on PATH" }
  end

  local argv = { exe }
  for _, arg in ipairs(args) do
    argv[#argv + 1] = arg
  end

  local timeout = self.deps.timeout or M.TIMEOUT_MS
  local called, result = pcall(self.deps.run, argv, { timeout = timeout, stdin = stdin })
  if not called then
    return { ok = false, err = ("tmux %s failed: %s"):format(args[1], tostring(result)) }
  end
  if type(result) ~= "table" then
    return { ok = false, err = ("tmux %s failed: no result"):format(args[1]) }
  end

  if result.code ~= 0 then
    local detail = trim(result.stderr)
    if detail == "" then
      detail = trim(result.stdout)
    end
    if result.code == TIMEOUT_CODE and detail == "" then
      detail = ("timed out after %dms"):format(timeout)
    end
    if detail == "" then
      detail = ("exit %s"):format(tostring(result.code))
    end
    return { ok = false, err = ("tmux %s failed: %s"):format(args[1], detail) }
  end

  return { ok = true, stdout = result.stdout or "" }
end

---Probe tmux: on PATH, readable version, >= 3.0.
---
---With no tmux on PATH the runner is never called. `reason` says which way it
---failed: "missing", "failed" (tmux -V itself errored), "unparsed", "too_old".
---@return { ok: boolean, version: string|nil, reason: string|nil, err: string|nil }
function Client:version()
  local exe = self.deps.exepath("tmux")
  if type(exe) ~= "string" or exe == "" then
    return { ok = false, reason = "missing", err = "tmux is not on PATH" }
  end

  local res = self:run({ "-V" })
  if not res.ok then
    return { ok = false, reason = "failed", err = res.err }
  end
  return M.parse_version(res.stdout)
end

---Create `session` detached if it does not exist. Two Neovims racing to create
---the same session is not an error: the loser's "duplicate session" is success.
---@param session string
---@param dir string|nil start directory for the session's first window
---@return CodriverTmuxResult
function Client:ensure_session(session, dir)
  local args = { "new-session", "-d", "-s", session }
  if dir then
    args[#args + 1] = "-c"
    args[#args + 1] = dir
  end

  local res = self:run(args)
  if res.ok or (res.err and res.err:find("duplicate session", 1, true)) then
    return { ok = true }
  end
  return { ok = false, err = res.err }
end

---The server socket path, read from a live session.
---@param session string
---@return { ok: boolean, socket: string|nil, err: string|nil }
function Client:socket_path(session)
  local res = self:run({ "display-message", "-p", "-t", "=" .. session .. ":", "#{socket_path}" })
  if not res.ok then
    return { ok = false, err = res.err }
  end
  local socket = trim(res.stdout)
  if socket == "" then
    return { ok = false, err = ("tmux reported no socket for session %s"):format(session) }
  end
  return { ok = true, socket = socket }
end

---@class CodriverTmuxLaunch
---@field session string target session (must exist; see ensure_session)
---@field dir string the window's working directory, passed verbatim as `-c`
---@field env table<string, string> exported into the window with one `-e` each
---@field cmd string vendored Claude command (shell text)
---@field owner string ownership token (M.owner_token)

---Open Claude in a new window of `spec.session` and tag it with its owner.
---
---Env goes through `-e`, which overrides the tmux server's global environment,
---so a server started before this Neovim cannot leak stale CODRIVER_* or
---CLAUDE_CODE_SSE_PORT values in (c-2). If the tag cannot be set the window is
---killed: an untagged window is one no lookup would ever find again.
---@param spec CodriverTmuxLaunch
---@return { ok: boolean, window: string|nil, err: string|nil }
function Client:launch_window(spec)
  local args = {
    "new-window",
    "-P",
    "-F",
    "#{window_id}",
    "-t",
    "=" .. spec.session .. ":",
    "-c",
    spec.dir,
  }

  local keys = {}
  for key in pairs(spec.env or {}) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    if key == "" or key:find("=", 1, true) then
      return { ok = false, err = ("invalid environment variable name %q"):format(key) }
    end
    args[#args + 1] = "-e"
    args[#args + 1] = key .. "=" .. tostring(spec.env[key])
  end

  for _, word in ipairs(M.claude_argv(spec.cmd)) do
    args[#args + 1] = word
  end

  local res = self:run(args)
  if not res.ok then
    return { ok = false, err = res.err }
  end

  local window = trim(res.stdout)
  if not window:match("^@%d+$") then
    return { ok = false, err = ("tmux new-window printed %q, not a window id"):format(window) }
  end

  local tagged = self:run({ "set-option", "-w", "-t", window, M.OWNER_OPTION, spec.owner })
  if not tagged.ok then
    local killed = self:run({ "kill-window", "-t", window })
    if not killed.ok then
      -- Worse than the tag failure: a Claude window no lookup will ever find
      -- is still running. Say so, with its id, so a human can kill it.
      return {
        ok = false,
        err = ("%s; the untagged window %s could not be killed and is still running: %s"):format(
          tagged.err,
          window,
          killed.err
        ),
      }
    end
    return { ok = false, err = tagged.err }
  end

  return { ok = true, window = window }
end

---No tmux server to ask means no window anywhere, not a failure.
---@param err string|nil
---@return boolean
local function no_server(err)
  if err == nil then
    return false
  end
  if err:find("no server running", 1, true) then
    return true
  end
  -- tmux says "error connecting to <socket> (<strerror>)" for every failed
  -- connect. Only a socket that does not exist means no server; any other
  -- cause (EACCES, ...) is a server codriver cannot reach, which is an error.
  return err:find("error connecting to", 1, true) ~= nil and err:find("No such file or directory", 1, true) ~= nil
end

---The id of the live window owned by `owner`, in any session.
---@param owner string ownership token
---@return string|nil window `@<id>`, nil when no such window lives
---@return string|nil err set when tmux could not be asked
function Client:own_window(owner)
  local res = self:run({ "list-windows", "-a", "-F", "#{window_id}\t#{" .. M.OWNER_OPTION .. "}" })
  if not res.ok then
    if no_server(res.err) then
      return nil, nil
    end
    return nil, res.err
  end

  for line in (res.stdout .. "\n"):gmatch("([^\n]*)\n") do
    local id, tag = line:match("^(@%d+)\t(.*)$")
    if id and tag == owner then
      return id, nil
    end
  end
  return nil, nil
end

---Whether `window` is alive and owned by `owner`.
---
---tmux's display-message for a gone window exits 0 and prints nothing, so the
---answer is read from the printed id and tag, never from the exit code alone.
---@param window string `@<id>`
---@param owner string
---Fails closed: when tmux cannot be asked, the answer is false, with tmux's own
---error as the second value so a caller can report the real cause.
---@return boolean owned
---@return string|nil err set when the answer is false; tmux's error when it could not be asked
function Client:owns(window, owner)
  local res = self:run({ "display-message", "-p", "-t", window, "#{window_id}\t#{" .. M.OWNER_OPTION .. "}" })
  if not res.ok then
    return false, res.err
  end
  if trim(res.stdout) ~= window .. "\t" .. owner then
    return false, ("tmux window %s is gone or not this Neovim's"):format(window)
  end
  return true, nil
end

---Run `sub -t window` only if `owner` owns `window`.
---@param sub string
---@param window string
---@param owner string
---@return CodriverTmuxResult
function Client:act_on_owned(sub, window, owner)
  local owned, why = self:owns(window, owner)
  if not owned then
    return { ok = false, err = why }
  end
  local res = self:run({ sub, "-t", window })
  return { ok = res.ok, err = res.err }
end

---The paste buffer a send from `owner` goes through. Named per owner so two
---Neovims sending at once never paste each other's text, and restricted to
---characters tmux shows plainly in `list-buffers`.
---@param owner string
---@return string
function M.paste_buffer_name(owner)
  return "codriver-" .. (owner:gsub("[^%w]", "-"))
end

---Type `text` into Claude's prompt in `window`, if `owner` owns it.
---
---The text goes in on stdin (`load-buffer -`), never as an argument, so a
---large review diff is not bounded by tmux's command size. It is pasted with
---`-p`, which wraps it in bracketed-paste markers when Claude has asked for
---them, so its newlines arrive as one pasted block rather than as early
---submits; `-r` keeps them as LF (tmux would otherwise turn each into CR, the
---Enter key); `-d` deletes the buffer once pasted. With `submit`, an Enter
---follows. A failed step stops the rest, and a loaded buffer the paste never
---consumed is deleted rather than left behind.
---@param window string `@<id>`
---@param owner string
---@param text string
---@param submit boolean
---@return CodriverTmuxResult
function Client:paste(window, owner, text, submit)
  local owned, why = self:owns(window, owner)
  if not owned then
    return { ok = false, err = why }
  end

  local buffer = M.paste_buffer_name(owner)
  local loaded = self:run({ "load-buffer", "-b", buffer, "-" }, text)
  if not loaded.ok then
    return { ok = false, err = loaded.err }
  end

  local pasted = self:run({ "paste-buffer", "-p", "-r", "-d", "-b", buffer, "-t", window })
  if not pasted.ok then
    self:run({ "delete-buffer", "-b", buffer })
    return { ok = false, err = pasted.err }
  end

  if submit then
    local entered = self:run({ "send-keys", "-t", window, "Enter" })
    if not entered.ok then
      return { ok = false, err = entered.err }
    end
  end
  return { ok = true }
end

---Make `window` the current window of its session, if `owner` owns it.
---@param window string
---@param owner string
---@return CodriverTmuxResult
function Client:select_window(window, owner)
  return self:act_on_owned("select-window", window, owner)
end

---Kill `window`, if `owner` owns it.
---@param window string
---@param owner string
---@return CodriverTmuxResult
function Client:kill_window(window, owner)
  return self:act_on_owned("kill-window", window, owner)
end

return M
