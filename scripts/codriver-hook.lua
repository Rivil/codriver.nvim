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
-- (no_opt_out). Which of the two applies is resolved by codriver.hook.live,
-- shared with the prompt hook so both read sessions the same way.

local script = vim.fn.resolve(debug.getinfo(1, "S").source:sub(2))
local plugin_root = vim.fn.fnamemodify(script, ":p:h:h")
package.path = plugin_root .. "/lua/?.lua;" .. plugin_root .. "/lua/?/init.lua;" .. package.path

-- A live.lua that will not load resolves no session: fail open, as a state dir
-- that cannot be read always has. The stub keeps every later call well-formed.
local ok_live, live = pcall(require, "codriver.hook.live")
if not ok_live or type(live) ~= "table" then
  live = {
    rpc_channel = function()
      return nil
    end,
    resolve = function()
      return { kind = "none", sessions = {}, ctx = {} }
    end,
  }
end

-- Mirrors codriver.hook.decision's own indeterminate-role reason: an internal
-- error inside a live session is, from Claude's side, indistinguishable from
-- role state that could not be read, and the refusal_message lock allows no
-- third denial text.
local INDETERMINATE_REASON = "codriver: role could not be determined for this live session — "
  .. "denying by default. This is a harness-level refusal, not retryable."

-- Mirrors codriver.hook.decision.UNLINKED_NOTE verbatim, for the one refusal
-- this script composes itself: a decision core that raises after an unlinked
-- match. Kept on one escape-free line so a check can lift the literal from this
-- file's source text and compare it to decision.UNLINKED_NOTE byte-for-byte.
-- stylua: ignore
local UNLINKED_NOTE = "codriver: this Claude is not linked to the live codriver session for this project, so it is held to that session's role. To link it, start Claude from :CodriverStart in that Neovim, or run the command :CodriverAttachCmd copies there in any terminal."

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
    local chan = live.rpc_channel(session.address)
    if chan then
      pcall(vim.rpcnotify, chan, "nvim_exec_lua", UNLINKED_NOTIFY_LUA, { { session_id = id } })
    end
  end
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

-- Resolving sessions fails open (see codriver.hook.live): a live.lua that
-- cannot load leaves this Claude exactly as it was before the guard existed.
local resolution = { kind = "none", sessions = {}, ctx = {} }
local ok_resolve, resolved = pcall(live.resolve, {
  CODRIVER_STATE_FILE = os.getenv("CODRIVER_STATE_FILE"),
  CLAUDE_PROJECT_DIR = os.getenv("CLAUDE_PROJECT_DIR"),
}, payload)
if ok_resolve and type(resolved) == "table" then
  resolution = resolved
end
local ctx = resolution.ctx

if resolution.kind == "linked" then
  local ok, result = pcall(function()
    return require("codriver.hook.decision").decide(
      { tool = tool_name, tool_input = tool_input },
      resolution.sessions[1],
      ctx
    )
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

-- Unlinked, or no session at all: none is no guard (c-4).
if resolution.kind ~= "unlinked" then
  os.exit(0, true)
end
local sessions = resolution.sessions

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
