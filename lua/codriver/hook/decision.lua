local bash = require("codriver.hook.bash")

local M = {}

local NAVIGATOR_HEAD = "codriver: Claude is navigator — file-writing and shell-writing tools "
  .. "are refused at the harness level."

local NAVIGATOR_TAIL = "This is not retryable; rephrasing or asserting explicit "
  .. "authorization does not change the decision. Run :CodriverHandover to hand over the keyboard."

---The navigator refusal, naming the rule that matched so the navigator can
---explain the block instead of guessing at it.
---@param rule string
---@return { permission: "deny", reason: string }
local function navigator_deny(rule)
  return {
    permission = "deny",
    reason = ("%s Matched rule: %s. %s"):format(NAVIGATOR_HEAD, rule, NAVIGATOR_TAIL),
  }
end

local INDETERMINATE_REASON = "codriver: role could not be determined for this live session — "
  .. "denying by default. This is a harness-level refusal, not retryable."

-- ASSUMPTION, not a locked decision: see the matching note in
-- tests/codriver/hook_decision_spec.lua. Update both together if this is wrong.
local NVIM_MCP_PREFIX = "mcp__ide__"

local READ_ALLOW = {
  Read = true,
  Glob = true,
  Grep = true,
  WebFetch = true,
  WebSearch = true,
  TodoWrite = true,
  Task = true,
  AskUserQuestion = true,
  ExitPlanMode = true,
  SlashCommand = true,
  BashOutput = true,
  KillShell = true,
}

local NVIM_MCP_ALLOW = {
  [NVIM_MCP_PREFIX .. "openDiff"] = true,
  [NVIM_MCP_PREFIX .. "saveDocument"] = true,
  [NVIM_MCP_PREFIX .. "close_tab"] = true,
  [NVIM_MCP_PREFIX .. "closeAllDiffTabs"] = true,
}

-- The tool_input field each write tool carries its target path under.
-- NotebookEdit uses notebook_path, never file_path.
local WRITE_TOOL_PATH_FIELD = {
  Edit = "file_path",
  Write = "file_path",
  MultiEdit = "file_path",
  NotebookEdit = "notebook_path",
}

---True when `path` equals `prefix` exactly, or starts with `prefix` followed
---by a path separator. A bare Lua "starts with" is not enough: the entry
---"notes" would also match "notes-leak/secret.md" without this boundary
---check (locked decision: match_semantics).
---@param path string
---@param prefix string
---@return boolean
local function matches_allowed_prefix(path, prefix)
  return path == prefix or path:sub(1, #prefix + 1) == prefix .. "/"
end

---@param path any
---@param write_allow table?
---@return boolean
local function path_write_allowed(path, write_allow)
  if type(path) ~= "string" or path == "" or type(write_allow) ~= "table" then
    return false
  end
  for _, prefix in ipairs(write_allow) do
    if matches_allowed_prefix(path, prefix) then
      return true
    end
  end
  return false
end

---Lexically and physically resolve `path`: relative paths are taken from
---`base`, `.` and `..` are collapsed, and every component that exists is
---replaced by `realpath`'s answer so a symlink cannot smuggle a write out of
---the directory it appears to sit in. Components that do not exist yet are
---kept lexically — the Write tool creates missing parents as plain dirs.
---
---`realpath(p)` returns the resolved path, nil when `p` does not exist, or
---false when it exists but cannot be resolved (a dangling symlink), which
---fails the whole resolution. Pure: the filesystem is reached only through
---the injected function.
---@param path string
---@param base string
---@param realpath (fun(p: string): string|false|nil)?
---@return string? resolved absolute path, nil when unresolvable
function M.resolve_path(path, base, realpath)
  if path:sub(1, 1) ~= "/" then
    path = base .. "/" .. path
  end
  local parts = {}
  for comp in path:gmatch("[^/]+") do
    if comp == ".." then
      table.remove(parts)
    elseif comp ~= "." then
      local candidate = "/" .. table.concat(parts, "/") .. (#parts > 0 and "/" or "") .. comp
      local real = realpath and realpath(candidate)
      if real == false then
        return nil
      end
      if type(real) == "string" then
        parts = {}
        for piece in real:gmatch("[^/]+") do
          table.insert(parts, piece)
        end
      else
        table.insert(parts, comp)
      end
    end
  end
  return "/" .. table.concat(parts, "/")
end

-- Under .dross/, these hold what dross trusts rather than what it plans:
-- gate results (a written green.json is a forged passing gate) and the
-- machine-local consent grants (a written trusted_test_command is forged
-- consent to run code). Compared case-insensitively: on a case-insensitive
-- filesystem `.dross/GATE/` is `.dross/gate/`.
local DROSS_PROTECTED = {
  { prefix = "gate", rule = ".dross/gate/ holds gate results and is never navigator-writable" },
  { prefix = "local.toml", rule = ".dross/local.toml holds consent grants and is never navigator-writable" },
}

---@param path any
---@param ctx { project_root: string?, cwd: string?, realpath: function? }?
---@return boolean allowed, string rule
local function dross_write(path, ctx)
  local outside = "Write/Edit is navigator-allowed only under .dross/"
  if type(path) ~= "string" or path == "" or type(ctx) ~= "table" or type(ctx.project_root) ~= "string" then
    return false, outside
  end
  local project_root = ctx.project_root --[[@as string]]
  local base = type(ctx.cwd) == "string" and ctx.cwd or project_root
  local root = M.resolve_path(project_root, "/", ctx.realpath)
  local target = M.resolve_path(path, base, ctx.realpath)
  if not root or not target then
    return false, "the write target could not be resolved"
  end
  local dross_dir = (root == "/" and "" or root) .. "/.dross/"
  if target:sub(1, #dross_dir) ~= dross_dir then
    return false, outside
  end
  local rest = target:sub(#dross_dir + 1):lower()
  if rest == "" then
    return false, outside
  end
  for _, protected in ipairs(DROSS_PROTECTED) do
    if matches_allowed_prefix(rest, protected.prefix) then
      return false, protected.rule
    end
  end
  return true, ""
end

---Pure decision core for the PreToolUse hook: no vim.* here, this is
---busted-testable and must stay that way.
---
---`ctx` carries what the entrypoint knows about the filesystem: the project
---root, the payload's cwd, and an injected realpath. Without it no .dross/
---write is allowed.
---@param payload { tool: string, tool_input: table? }
---@param session { live: boolean, role: string?, test_command: string?, bash_allow: table?, write_allow: table? }?
---@param ctx { project_root: string?, cwd: string?, realpath: function? }?
---@return { permission: "allow"|"deny", reason: string? }
function M.decide(payload, session, ctx)
  payload = type(payload) == "table" and payload or {}
  local tool = payload.tool

  if type(session) ~= "table" or session.live ~= true then
    return { permission = "allow" }
  end

  local role = session.role
  if role == "driver" then
    return { permission = "allow" }
  end

  if role ~= "navigator" then
    return { permission = "deny", reason = INDETERMINATE_REASON }
  end

  if tool == "Bash" then
    local tool_input = payload.tool_input or {}
    local verdict = bash.evaluate(tool_input.command, session.test_command, session.bash_allow)
    if verdict.allow then
      return { permission = "allow" }
    end
    return navigator_deny("Bash: " .. (verdict.rule or "not on the read-only shell allowlist"))
  end

  local path_field = WRITE_TOOL_PATH_FIELD[tool]
  if path_field then
    local tool_input = payload.tool_input or {}
    local path = tool_input[path_field]
    if path_write_allowed(path, session.write_allow) then
      return { permission = "allow" }
    end
    local allowed, rule = dross_write(path, ctx)
    if allowed then
      return { permission = "allow" }
    end
    return navigator_deny(tool .. ": " .. rule)
  end

  if READ_ALLOW[tool] then
    return { permission = "allow" }
  end

  if type(tool) == "string" and NVIM_MCP_ALLOW[tool] then
    return { permission = "allow" }
  end

  return navigator_deny(("%s is not on the navigator's tool allowlist"):format(tostring(tool)))
end

---Appended to every refusal of an unlinked Claude (c-2): it is enforced under a
---codriver session it was never started from, so the role reason alone would
---leave it guessing why. Exported so the hook's mirrored fallback text can be
---asserted against it verbatim.
M.UNLINKED_NOTE = "codriver: this Claude is not linked to the live codriver session for this project, "
  .. "so it is held to that session's role. To link it, start Claude from :CodriverStart in that Neovim."

---Decide a call from a Claude carrying no live codriver session of its own,
---against every live session whose project contains it (c-1, c-5). Each
---session is decided exactly as a linked Claude would be (unlinked_role); the
---call is denied if any of them denies it — order-independent, so no pid or
---scan order can pick the permissive one. No sessions at all is no guard (c-4).
---@param payload { tool: string, tool_input: table? }
---@param sessions table[] probe-shaped sessions from codriver.hook.unlinked.match()
---@param ctx { project_root: string?, cwd: string?, realpath: function? }?
---@return { permission: "allow"|"deny", reason: string? }
function M.decide_unlinked(payload, sessions, ctx)
  if type(sessions) ~= "table" then
    return { permission = "allow" }
  end

  for _, session in ipairs(sessions) do
    local verdict = M.decide(payload, session, ctx)
    if verdict.permission == "deny" then
      return { permission = "deny", reason = verdict.reason .. " " .. M.UNLINKED_NOTE }
    end
  end
  return { permission = "allow" }
end

return M
