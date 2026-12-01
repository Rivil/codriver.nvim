-- codriver's Claude Code PreToolUse hook. Registered by
-- codriver.hook.claude_settings.install() as:
--
--   nvim --clean -l scripts/codriver-hook.lua
--
-- `--clean` means no user config, no runtimepath, no mise/luarocks on PATH —
-- this script is the only thing that runs. codriver's own lua/ modules are
-- not reachable through the normal plugin runtimepath discovery, so
-- package.path is derived from this script's own location before anything
-- is required.
--
-- Contract with Claude Code: an allowed call prints nothing and exits 0. A
-- denied call prints exactly one JSON document on stdout and exits 0 — never
-- a bare non-zero exit, which Claude Code reads as a non-blocking hook error
-- and lets the tool call through regardless. Every internal failure inside a
-- live session (unparsable stdin, a decision core that raises, ...) becomes
-- that same deny document rather than a crash, so a bug here fails closed,
-- not open.
--
-- Two paths. A Claude carrying a live session of its own (CODRIVER_STATE_FILE
-- set, its Neovim alive and answering) is decided from that session's record
-- alone, exactly as before. Any other Claude — no env, an empty one, or one
-- pointing at a Neovim that is gone — is unlinked: it is held to every live
-- codriver session whose project contains it (unlinked_role, c-1), and allowed
-- only when there is none (c-4). There is deliberately no switch to skip that
-- (no_opt_out).

local script = vim.fn.resolve(debug.getinfo(1, "S").source:sub(2))
local plugin_root = vim.fn.fnamemodify(script, ":p:h:h")
package.path = plugin_root .. "/lua/?.lua;" .. plugin_root .. "/lua/?/init.lua;" .. package.path

-- Mirrors codriver.hook.decision's own indeterminate-role reason: an internal
-- error inside a live session is, from Claude's side, indistinguishable from
-- role state that could not be read, and the refusal_message lock allows no
-- third denial text.
local INDETERMINATE_REASON = "codriver: role could not be determined for this live session — "
  .. "denying by default. This is a harness-level refusal, not retryable."

-- Mirrors codriver.hook.decision.UNLINKED_NOTE verbatim, for the one refusal
-- this script composes itself: a decision core that raises after an unlinked
-- match. Kept on one line so a check can find decision.UNLINKED_NOTE in this
-- file's source text.
-- stylua: ignore
local UNLINKED_NOTE = "codriver: this Claude is not linked to the live codriver session for this project, so it is held to that session's role. To link it, start Claude from :CodriverStart in that Neovim."

---@param tool_input table|nil
---@return string|nil
local function target_path(tool_input)
  if type(tool_input) ~= "table" then
    return nil
  end
  return tool_input.file_path or tool_input.notebook_path or tool_input.command
end

---Fire-and-forget the refusal at the live Neovim instance over its RPC
---server address. Never blocks and never raises past this call: a dead or
---missing address must not change, delay, or crash the deny already decided.
---@param tool string|nil
---@param path string|nil
local function notify(tool, path)
  local address = os.getenv("CODRIVER_NVIM_ADDRESS")
  if type(address) ~= "string" or address == "" then
    return
  end
  local ok_chan, chan = pcall(vim.fn.sockconnect, "pipe", address, { rpc = true })
  if not ok_chan or type(chan) ~= "number" or chan == 0 then
    return
  end
  pcall(
    vim.rpcnotify,
    chan,
    "nvim_exec_lua",
    "require('codriver.hook.notify').refused(...)",
    { { tool = tool, path = path } }
  )
end

---Exactly one JSON object on stdout, nothing else — a stray print here would
---make the document unparsable and the deny silently degrades to an allow.
---@param reason string|nil
local function emit_deny(reason)
  io.write(vim.json.encode({
    hookSpecificOutput = {
      hookEventName = "PreToolUse",
      permissionDecision = "deny",
      permissionDecisionReason = reason,
    },
  }))
end

---An RPC channel to the Neovim listening at `address`, or nil when nothing
---answers there. `host:port` is a TCP listener (`nvim --listen
---127.0.0.1:6666`); anything else is a named pipe / socket.
---@param address any
---@return integer|nil
local function rpc_channel(address)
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
local function connectable(address)
  local chan = rpc_channel(address)
  if not chan then
    return false
  end
  -- The connect already answered the question. A close that fails changes
  -- nothing about it, and this process exits moments later, taking any channel
  -- still open with it.
  pcall(vim.fn.chanclose, chan)
  return true
end

-- Run inside the receiving Neovim. It may be running an older codriver whose
-- notify module has no unlinked(), so the call is guarded rather than made
-- blind: a failed notification there is invisible to everyone, this script
-- included, so the guard is the only thing that keeps it from failing.
local UNLINKED_NOTIFY_LUA = "local ok, n = pcall(require, 'codriver.hook.notify') "
  .. "if ok and type(n) == 'table' and type(n.unlinked) == 'function' then n.unlinked(...) end"

---Tell every matched Neovim that an unlinked Claude is working in its project
---(c-3) — on every matched call, allowed or denied: this is detection, not a
---refusal, and the receiving side keeps it to one notification per Claude
---session. Fire-and-forget: a dead or slow address changes nothing here.
---@param sessions table[]
---@param session_id any
local function notify_unlinked(sessions, session_id)
  local id = type(session_id) == "string" and session_id or nil
  for _, session in ipairs(sessions) do
    local chan = rpc_channel(session.address)
    if chan then
      pcall(vim.rpcnotify, chan, "nvim_exec_lua", UNLINKED_NOTIFY_LUA, { { session_id = id } })
    end
  end
end

---True when a process with this pid exists (signal 0 delivers nothing).
---A kill() that raises — a pid out of range for the platform, say, from a
---record's untrusted file name — reads as not alive: the session is skipped,
---the same deliberate fail-open as a scan or match that raises (see the
---unlinked path below), never a refusal of every tool call on a bad record.
---@param pid integer
---@return boolean
local function pid_alive(pid)
  local ok, result = pcall(vim.uv.kill, pid, 0)
  return ok and result == 0
end

local ok_state, state = pcall(require, "codriver.hook.state")

-- The linked probe: only a session whose Neovim still answers on its address
-- is this Claude's own. A dead one — pid gone, or reused with the address
-- refusing — falls through to the unlinked guard rather than leaving the call
-- unenforced (c-6).
local probe = { live = false }
if ok_state then
  local ok_probe, probed = pcall(
    state.probe,
    { CODRIVER_STATE_FILE = os.getenv("CODRIVER_STATE_FILE") },
    { connectable = connectable }
  )
  if ok_probe and type(probed) == "table" then
    probe = probed
  end
end

---@param value any
---@return string|nil
local function nonempty(value)
  if type(value) == "string" and value ~= "" then
    return value
  end
  return nil
end

---The filesystem half of decision.resolve_path: the resolved path, nil when
---`p` does not exist, or false when it exists but will not resolve (a
---dangling symlink), which the decision core treats as unresolvable.
---@param p string
---@return string|false|nil
local function realpath(p)
  local real = vim.uv.fs_realpath(p)
  if real then
    return real
  end
  if vim.uv.fs_lstat(p) then
    return false
  end
  return nil
end

---Read stdin and decode Claude Code's hook payload. Anything unreadable is an
---empty payload, decided like any other (a nil tool is not on any allowlist).
---@return table
local function read_payload()
  local raw = io.read("*a") or ""
  local ok_decode, decoded = pcall(vim.json.decode, raw)
  if ok_decode and type(decoded) == "table" then
    return decoded
  end
  return {}
end

local ok_read, payload = pcall(read_payload)
if not ok_read or type(payload) ~= "table" then
  payload = {}
end
local tool_name, tool_input = payload.tool_name, payload.tool_input

-- Claude Code sets CLAUDE_PROJECT_DIR for every hook command; the payload's cwd
-- is the fallback, and follows Claude's own `cd`. There is deliberately no
-- fallback to this process's own cwd: nothing promises it is Claude's.
local claude_dir = nonempty(os.getenv("CLAUDE_PROJECT_DIR")) or nonempty(payload.cwd)
local ctx = { project_root = claude_dir, cwd = nonempty(payload.cwd), realpath = realpath }

if probe.live then
  local ok, result = pcall(function()
    return require("codriver.hook.decision").decide({ tool = tool_name, tool_input = tool_input }, probe, ctx)
  end)
  if not ok or type(result) ~= "table" then
    result = { permission = "deny", reason = INDETERMINATE_REASON }
  end

  if result.permission == "deny" then
    emit_deny(result.reason)
    notify(tool_name, target_path(tool_input))
  end

  os.exit(0, true)
end

-- Unlinked. Finding the sessions to enforce is allowed to fail open: a state
-- dir that cannot be listed, or a matcher that raises, leaves this Claude
-- exactly as it was before the guard existed rather than blocking every tool
-- call in every repo on a codriver bug.
local ok_match, sessions = pcall(function()
  return require("codriver.hook.unlinked").match(state.scan(), claude_dir, {
    realpath = realpath,
    pid_alive = pid_alive,
    connectable = connectable,
  })
end)
if not ok_state or not ok_match or type(sessions) ~= "table" or #sessions == 0 then
  os.exit(0, true)
end

-- A live session matched. From here on the guard is armed and fails closed.
local ok_decide, result = pcall(function()
  return require("codriver.hook.decision").decide_unlinked({ tool = tool_name, tool_input = tool_input }, sessions, ctx)
end)
if not ok_decide or type(result) ~= "table" then
  result = { permission = "deny", reason = INDETERMINATE_REASON .. " " .. UNLINKED_NOTE }
end

-- The decision is written first, so nothing on the notification side can delay
-- or change it. No per-call refused() notification here: the unlinked notice
-- below already tells the editor, once per Claude session rather than once
-- per blocked call.
if result.permission == "deny" then
  emit_deny(result.reason)
end
pcall(notify_unlinked, sessions, payload.session_id)

os.exit(0, true)
