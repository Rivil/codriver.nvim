-- Which live codriver session, if any, governs a Claude hook call — shared by
-- every hook entrypoint so the PreToolUse decision and the prompt context are
-- resolved the same way.
--
-- Three outcomes. A Claude carrying a live session of its own
-- (CODRIVER_STATE_FILE set, its Neovim alive and answering) is "linked" to
-- that session alone. Any other Claude — no env, an empty one, or one pointing
-- at a Neovim that is gone — is "unlinked" when live sessions contain its
-- project, held to all of them (unlinked_role), and "none" when there are no
-- such sessions.
--
-- Finding sessions fails open: a state dir that cannot be listed or a matcher
-- that raises resolves "none", exactly as before the guard existed, rather than
-- blocking every tool call in every repo on a codriver bug. What a caller does
-- with a resolved session — and how it fails once one is found — stays the
-- caller's.
--
-- Runs under `nvim --clean -l`: vim.* is available, nothing else is.

local M = {}

---An RPC channel to the Neovim listening at `address`, or nil when nothing
---answers there. `host:port` is a TCP listener (`nvim --listen
---127.0.0.1:6666`); anything else is a named pipe / socket.
---@param address any
---@return integer|nil
function M.rpc_channel(address)
  if type(address) ~= "string" or address == "" then
    return nil
  end
  local mode = address:match("^[^/]+:%d+$") and "tcp" or "pipe"
  local ok_chan, chan = pcall(vim.fn.sockconnect, mode, address, { rpc = true })
  if not ok_chan or type(chan) ~= "number" or chan == 0 then
    return nil
  end
  return chan
end

---True when a Neovim RPC server is accepting connections at `address`: the
---address a crashed Neovim left behind refuses, even when its pid has since
---been reused by an unrelated process (c-9).
---The channel is closed again at once — this is a liveness check, not a call.
---@param address string
---@return boolean
function M.connectable(address)
  local chan = M.rpc_channel(address)
  if not chan then
    return false
  end
  -- The connect already answered the question. A close that fails changes
  -- nothing about it, and the hook process exits moments later, taking any
  -- channel still open with it.
  pcall(vim.fn.chanclose, chan)
  return true
end

---True when a process with this pid exists (signal 0 delivers nothing).
---A kill() that raises — a pid out of range for the platform, say, from a
---record's untrusted file name — reads as not alive: the session is skipped,
---the same deliberate fail-open as a scan or match that raises, never a
---refusal of every tool call on a bad record.
---@param pid integer
---@return boolean
function M.pid_alive(pid)
  local ok, result = pcall(vim.uv.kill, pid, 0)
  return ok and result == 0
end

---The filesystem half of decision.resolve_path: the resolved path, nil when
---`p` does not exist, or false when it exists but will not resolve (a
---dangling symlink), which the decision core treats as unresolvable.
---@param p string
---@return string|false|nil
function M.realpath(p)
  local real = vim.uv.fs_realpath(p)
  if real then
    return real
  end
  if vim.uv.fs_lstat(p) then
    return false
  end
  return nil
end

---@param value any
---@return string|nil
local function nonempty(value)
  if type(value) == "string" and value ~= "" then
    return value
  end
  return nil
end

---An environment value: from `env` when it carries one, else from this
---process's environment, which is Claude's.
---@param env table
---@param name string
---@return string|nil
local function getenv(env, name)
  return nonempty(env[name]) or nonempty(os.getenv(name))
end

---@param value string|nil
---@return string|nil
local function absolute(value)
  if value and value:sub(1, 1) == "/" then
    return value
  end
  return nil
end

---Claude's config dir as Claude picks it: $CLAUDE_CONFIG_DIR when absolute,
---else $HOME/.claude — the same rule memory_dir uses for the user settings.
---@param env table
---@return string|nil
local function claude_config_dir(env)
  local config = absolute(getenv(env, "CLAUDE_CONFIG_DIR"))
  if config then
    return config
  end
  local home = absolute(getenv(env, "HOME"))
  return home and (home:gsub("/+$", "") .. "/.claude") or nil
end

-- io.open's errno for a path that does not exist (POSIX ENOENT, 2 on Linux and
-- macOS alike).
local ENOENT = 2

---A settings file's contents; nil only when it does not exist.
---Only ENOENT is "absent": a file that exists but cannot be opened or read
---(mode 000, a directory, an I/O error) may hold a higher-precedence
---autoMemoryDirectory — managed policy above all — and reading it as absent
---would hand the answer to a lower rung. So every other failure raises;
---memory_dir.resolve does not catch it, and M.memory_dir's pcall turns it
---into false: no memory allowance at all (fail closed).
---@param path string
---@return string|nil
local function read_file(path)
  local fd, open_err, errno = io.open(path, "rb")
  if not fd then
    if errno == ENOENT then
      return nil
    end
    error(("cannot open %s: %s"):format(path, tostring(open_err)), 0)
  end
  local ok, text, read_err = pcall(fd.read, fd, "*a")
  fd:close()
  if not ok or type(text) ~= "string" then
    error(("cannot read %s: %s"):format(path, tostring(ok and read_err or text)), 0)
  end
  return text
end

---What is at `path`: "file", "directory", or nil when nothing is there or it
---is neither. Only ENOENT is "nothing is there": a stat that fails any other
---way (EACCES, ENOTDIR, ...) cannot show there is no `.git` on the walk to
---the git root, and treating it as absent would key memory on the wrong
---directory. So it raises, and M.memory_dir's pcall turns that into false:
---no memory allowance at all (fail closed).
---@param path string
---@return "file"|"directory"|nil
local function kind(path)
  local stat, stat_err, err_name = vim.uv.fs_stat(path)
  if not stat then
    if err_name == "ENOENT" then
      return nil
    end
    error(("cannot stat %s: %s"):format(path, tostring(stat_err)), 0)
  end
  local t = stat.type
  if t == "file" or t == "directory" then
    return t
  end
  return nil
end

---This project's Claude memory directory, through codriver.hook.memory_dir
---with the real filesystem (c-8): managed policy's autoMemoryDirectory, then
---the user settings' one, then git-root keying, then the `memory/` beside the
---transcript — never the project's own .claude settings. HOME and
---CLAUDE_CONFIG_DIR are taken from `env` when it carries them, else from this
---process's environment, which is Claude's.
---
---false when the resolver gives no answer or anything in it raises: the
---decision core then grants no memory allowance at all (fail closed), and a
---raise here can never turn into the whole resolution failing open.
---@param ctx { project_root: string?, transcript_path: string? }
---@param env table
---@return string|false
function M.memory_dir(ctx, env)
  local ok, dir = pcall(function()
    local uname = vim.uv.os_uname()
    return require("codriver.hook.memory_dir").resolve(ctx, {
      read = read_file,
      kind = kind,
      getenv = function(name)
        return getenv(env, name)
      end,
      platform = type(uname) == "table" and type(uname.sysname) == "string" and uname.sysname:lower() or "",
      decode = vim.json.decode,
    })
  end)
  if ok and type(dir) == "string" then
    return dir
  end
  return false
end

---What the decision core knows about the filesystem for this call.
---Claude Code sets CLAUDE_PROJECT_DIR for every hook command; the payload's
---cwd is the fallback, and follows Claude's own `cd`. There is deliberately no
---fallback to this process's own cwd: nothing promises it is Claude's.
---transcript_path is the main session's transcript. memory_dir is resolved
---here, with the filesystem, so the decision core stays pure; it follows c-8's
---precedence (see M.memory_dir) rather than only the transcript's directory.
---claude_config_dir and home are what the decision core refuses to let a
---memory dir take in (a memory dir equal to or above either would make
---Claude's settings.json navigator-writable); read here for the same reason.
---@param env table
---@param payload table
---@return { project_root: string?, cwd: string?, transcript_path: string?, memory_dir: string|false, claude_config_dir: string?, home: string?, realpath: function }
function M.ctx(env, payload)
  local ctx = {
    project_root = nonempty(env.CLAUDE_PROJECT_DIR) or nonempty(payload.cwd),
    cwd = nonempty(payload.cwd),
    transcript_path = nonempty(payload.transcript_path),
    claude_config_dir = claude_config_dir(env),
    home = absolute(getenv(env, "HOME")),
    realpath = M.realpath,
  }
  ctx.memory_dir = M.memory_dir(ctx, env)
  return ctx
end

---@class codriver.LiveResolution
---@field kind "linked"|"unlinked"|"none"
---@field sessions table[] probe-shaped sessions: exactly one when linked, at least one when unlinked, none otherwise
---@field ctx table the decision ctx (project_root, cwd, transcript_path, memory_dir, claude_config_dir, home, realpath)

---Resolve the live session(s) governing this hook call.
---@param env table|nil environment values: CODRIVER_STATE_FILE, CLAUDE_PROJECT_DIR; HOME and CLAUDE_CONFIG_DIR optionally
---@param payload table|nil the decoded hook payload
---@return codriver.LiveResolution
function M.resolve(env, payload)
  env = type(env) == "table" and env or {}
  payload = type(payload) == "table" and payload or {}
  local ctx = M.ctx(env, payload)

  local ok_state, state = pcall(require, "codriver.hook.state")
  if not ok_state then
    return { kind = "none", sessions = {}, ctx = ctx }
  end

  -- The linked probe: only a session whose Neovim still answers on its address
  -- is this Claude's own. A dead one — pid gone, or reused with the address
  -- refusing — falls through to the unlinked match rather than leaving the
  -- call unenforced (c-6).
  local ok_probe, probe = pcall(
    state.probe,
    { CODRIVER_STATE_FILE = env.CODRIVER_STATE_FILE },
    { connectable = M.connectable }
  )
  if ok_probe and type(probe) == "table" and probe.live then
    return { kind = "linked", sessions = { probe }, ctx = ctx }
  end

  local ok_match, sessions = pcall(function()
    return require("codriver.hook.unlinked").match(state.scan(), ctx.project_root, {
      realpath = M.realpath,
      pid_alive = M.pid_alive,
      connectable = M.connectable,
    })
  end)
  if not ok_match or type(sessions) ~= "table" or #sessions == 0 then
    return { kind = "none", sessions = {}, ctx = ctx }
  end
  return { kind = "unlinked", sessions = sessions, ctx = ctx }
end

return M
