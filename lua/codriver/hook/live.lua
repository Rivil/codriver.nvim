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

---What the decision core knows about the filesystem for this call.
---Claude Code sets CLAUDE_PROJECT_DIR for every hook command; the payload's
---cwd is the fallback, and follows Claude's own `cd`. There is deliberately no
---fallback to this process's own cwd: nothing promises it is Claude's.
---transcript_path is the main session's transcript, whose directory holds this
---project's Claude memory (locked: memory_dir_source).
---@param env table
---@param payload table
---@return { project_root: string?, cwd: string?, transcript_path: string?, realpath: function }
function M.ctx(env, payload)
  return {
    project_root = nonempty(env.CLAUDE_PROJECT_DIR) or nonempty(payload.cwd),
    cwd = nonempty(payload.cwd),
    transcript_path = nonempty(payload.transcript_path),
    realpath = M.realpath,
  }
end

---@class codriver.LiveResolution
---@field kind "linked"|"unlinked"|"none"
---@field sessions table[] probe-shaped sessions: exactly one when linked, at least one when unlinked, none otherwise
---@field ctx table the decision ctx (project_root, cwd, transcript_path, realpath)

---Resolve the live session(s) governing this hook call.
---@param env table|nil environment values: CODRIVER_STATE_FILE, CLAUDE_PROJECT_DIR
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
