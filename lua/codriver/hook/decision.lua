local bash = require("codriver.hook.bash")
local inbox = require("codriver.inbox")
local inbox_bash = require("codriver.hook.inbox_bash")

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

-- A test command test_commands.lua pins only to other projects: refused here
-- like any unlisted command, but named as scoped so the navigator (and the
-- user reading the refusal) knows the allowance exists, just not in this project.
local SCOPED_ELSEWHERE_RULE = "this test command is scoped to other projects in test_commands.lua "
  .. "and is not runnable in this one"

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

local OUTSIDE_RULE = "Write/Edit is navigator-allowed only under .dross/, "
  .. "this project's Claude memory directory, codriver's "
  .. inbox.DIR
  .. "/ message inbox, "
  .. "or a write_allow entry"

---The directory holding `path`: everything before its last "/". Plain byte
---scan, never a pattern, so no character in the path can be read as magic.
---@param path string
---@return string
local function dirname(path)
  local last = nil
  local from = 1
  while true do
    local at = path:find("/", from, true)
    if not at then
      break
    end
    last = at
    from = at + 1
  end
  if not last or last == 1 then
    return "/"
  end
  return path:sub(1, last - 1)
end

---The `memory/` beside the session transcript Claude itself chose — the last
---rung of the memory-directory precedence (c-8, see ctx_memory_dir).
---Verbatim and unresolved; nil when there is no absolute transcript path,
---which fails closed.
---@param transcript_path any
---@return string?
function M.memory_dir(transcript_path)
  if type(transcript_path) ~= "string" or transcript_path:sub(1, 1) ~= "/" then
    return nil
  end
  local parent = dirname(transcript_path)
  return (parent == "/" and "" or parent) .. "/memory"
end

---This project's Claude memory directory for a call, verbatim and unresolved.
---
---`ctx.memory_dir` is what codriver.hook.memory_dir resolved at the entrypoint
---(c-8), by precedence: managed policy's autoMemoryDirectory, then the user
---settings' one, then git-root keying when Claude started in a subdirectory of
---a repo, then the `memory/` beside the transcript. false means the resolver
---gave no answer, which fails closed. A ctx carrying no memory_dir at all — a
---caller that never ran the resolver — gets only that last rung. Anything not
---an absolute path is no memory directory.
---@param ctx table
---@return string?
local function ctx_memory_dir(ctx)
  local dir = ctx.memory_dir
  if dir == false then
    return nil
  end
  if dir == nil then
    return M.memory_dir(ctx.transcript_path)
  end
  if type(dir) ~= "string" or dir:sub(1, 1) ~= "/" then
    return nil
  end
  return dir
end

---True when `dir` is `inner` or one of its ancestors, by path segment.
---Case-insensitive: on a case-insensitive filesystem /Users/Me is /Users/me,
---and folding case only ever refuses more.
---@param dir string
---@param inner string
---@return boolean
local function contains(dir, inner)
  dir, inner = dir:lower(), inner:lower()
  if dir == "/" then
    return true
  end
  return inner == dir or inner:sub(1, #dir + 1) == dir .. "/"
end

---Whether a resolved memory directory equals or contains a directory no
---memory allowance may cover (c-8): the project root (.dross/ gate results
---and consent grants live there), Claude's config dir (its settings.json
---holds the hooks that enforce codriver) or HOME (which holds both). Before
---c-8 the memory dir always sat under <config>/projects/<slug>/; a user's
---autoMemoryDirectory can now name any of these.
---
---Each is resolved exactly as the memory dir is. A ctx without one of these
---fields — a caller that never ran live.ctx — skips only that comparison. A
---field that is set but will not resolve (a dangling link) refuses, since
---containment cannot then be ruled out.
---@param memory string the resolved memory directory
---@param ctx table
---@return boolean
local function memory_too_broad(memory, ctx)
  for _, dir in ipairs({ ctx.project_root or false, ctx.claude_config_dir or false, ctx.home or false }) do
    if type(dir) == "string" and dir ~= "" then
      local resolved = M.resolve_path(dir, "/", ctx.realpath)
      if not resolved or contains(memory, resolved) then
        return true
      end
    end
  end
  return false
end

---@class codriver.WritableRoot
---@field path string resolved absolute path
---@field label string how the root is named to the navigator
---@field kind "dross"|"memory"|"inbox"|"write_allow"
---@field excludes string[]? sub-paths of `path` that stay refused (case-insensitive)
---@field descendants_only boolean? true: `path` itself is not writable, only what is under it
---@field shown string? memory root only: the directory as Claude names it, unresolved

---The message inbox of the folder the session's Neovim serves, resolved as a
---write target is, or nil when it gets no allowance (c-3, c-4).
---
---Keyed to `session.project_dir`, never Claude's cwd or project root: the
---inbox is the one Neovim reads, wherever Claude was started. The project is
---resolved through `realpath` (so /tmp -> /private/tmp still matches), then the
---folder's own name is resolved and must land exactly where it was named. A
---folder that is itself a symlink — out of the project, or onto another
---directory inside it — or that dangles is not the inbox codriver created: no
---allowance. A relative or empty project_dir fails closed.
---@param session table?
---@param realpath function?
---@return string?
local function inbox_root(session, realpath)
  local project_dir = type(session) == "table" and session.project_dir or nil
  if type(project_dir) ~= "string" or project_dir:sub(1, 1) ~= "/" then
    return nil
  end
  local project = M.resolve_path(project_dir, "/", realpath)
  if not project then
    return nil
  end
  local expected = inbox.dir(project)
  local resolved = M.resolve_path(inbox.dir(project_dir), "/", realpath)
  if resolved ~= expected then
    return nil
  end
  return resolved
end

---Every location a navigator may write, each resolved exactly as a write
---target is (relative to `ctx.project_root`, through `ctx.realpath`), so the
---write branch compares like with like. This is the only allowance source for
---navigator writes; the prompt context renders the same list.
---@param session { write_allow: table?, project_dir: string? }?
---@param ctx { project_root: string?, transcript_path: string?, memory_dir: string|false|nil, claude_config_dir: string?, home: string?, realpath: function? }?
---@return codriver.WritableRoot[]
function M.writable_roots(session, ctx)
  local roots = {}
  if type(ctx) ~= "table" then
    return roots
  end
  local realpath = ctx.realpath

  local root = type(ctx.project_root) == "string"
    and ctx.project_root ~= ""
    and M.resolve_path(ctx.project_root, "/", realpath)
  if root then
    local prefix = root == "/" and "" or root
    local excludes = {}
    for _, protected in ipairs(DROSS_PROTECTED) do
      table.insert(excludes, protected.prefix)
    end
    table.insert(roots, {
      path = prefix .. "/.dross",
      label = ".dross/",
      kind = "dross",
      excludes = excludes,
      descendants_only = true,
    })
  end

  local memory = ctx_memory_dir(ctx)
  memory = memory and memory:gsub("/+$", "")
  -- The directory's own name, kept as it is: only its parent is resolved. No
  -- name ("/"), or "." / "..", names no directory of its own: no allowance.
  local name = memory and memory:match("([^/]*)$")
  if name and name ~= "" and name ~= "." and name ~= ".." then
    local parent = M.resolve_path(dirname(memory), "/", realpath)
    if parent then
      local resolved = (parent == "/" and "" or parent) .. "/" .. name
      local real = realpath and realpath(resolved)
      -- A memory directory that is itself a symlink out of its parent, or
      -- dangles, is not one codriver can show is Claude's: no allowance.
      -- Nor is one that takes in the project, Claude's config dir or HOME.
      if (real == nil or real == resolved) and not memory_too_broad(resolved, ctx) then
        table.insert(roots, {
          path = resolved,
          label = "Claude memory directory",
          kind = "memory",
          descendants_only = true,
          shown = memory,
        })
      end
    end
  end

  local write_allow = type(session) == "table" and session.write_allow or nil
  if root and type(write_allow) == "table" then
    for _, entry in ipairs(write_allow) do
      if type(entry) == "string" and entry ~= "" then
        local resolved = M.resolve_path(entry, root, realpath)
        if resolved then
          table.insert(roots, { path = resolved, label = entry, kind = "write_allow" })
        end
      end
    end
  end

  -- Last, so every root listed before the inbox existed keeps its order.
  local messages = inbox_root(session, realpath)
  if messages then
    table.insert(roots, {
      path = messages,
      label = inbox.DIR .. "/",
      kind = "inbox",
      descendants_only = true,
    })
  end

  return roots
end

---Whether resolved `target` lies in `root`, by path segment. Returns the
---refusal rule when it falls in one of the root's exclusions.
---@param root codriver.WritableRoot
---@param target string
---@return boolean inside, string? excluded_rule
function M.covers(root, target)
  if target == root.path then
    return not root.descendants_only
  end
  local base = root.path == "/" and "/" or root.path .. "/"
  if target:sub(1, #base) ~= base then
    return false
  end
  local rest = target:sub(#base + 1):lower()
  for _, exclude in ipairs(root.excludes or {}) do
    if matches_allowed_prefix(rest, exclude) then
      for _, protected in ipairs(DROSS_PROTECTED) do
        if protected.prefix == exclude then
          return false, protected.rule
        end
      end
      return false, root.label .. exclude .. " is never navigator-writable"
    end
  end
  return true
end

---The refusal for a write that reaches the session's test-commands file (c-7),
---or nil when it does not or the session names no such file. The file is what
---allowlists test commands, so a navigator that could write it could grant
---itself any command: checked ahead of every writable root, so no write_allow
---entry can cover it.
---
---The file is resolved exactly as the target is, through `realpath`, so a
---symlink to it and a not-yet-existing file (parent resolved) both match.
---Compared case-insensitively, as .dross/gate and .dross/local.toml are: on a
---case-insensitive filesystem a new TEST_COMMANDS.lua is the file the loader
---later opens. A file that will not resolve (a dangling link) could be created
---through its link's destination, which nothing here can see, so it refuses
---every write rather than guess.
---@param target string the resolved write target
---@param session table
---@param realpath function?
---@return string? rule
local function test_commands_file_rule(target, session, realpath)
  local file = session.test_commands_file
  if type(file) ~= "string" or file == "" then
    return nil
  end
  local rule = ("%s is the test-commands file, which allowlists test commands, " .. "and is never navigator-writable"):format(
    file
  )
  local resolved = M.resolve_path(file, "/", realpath)
  if not resolved then
    return rule .. "; it could not be resolved, so no write can be shown not to reach it"
  end
  if target:lower() == resolved:lower() then
    return rule
  end
  return nil
end

---The refusal for a write into the project's .dross/gate/ or .dross/local.toml,
---or nil. Checked ahead of every writable root, as the test-commands file is:
---their rule says never navigator-writable, so no root — a memory dir set to
---.dross/, a broad write_allow — may cover them. The project root is resolved
---as the target is; compared case-insensitively, as covers() compares the
---dross root's excludes.
---@param target string the resolved write target
---@param ctx table
---@return string? rule
local function dross_protected_rule(target, ctx)
  local project = type(ctx.project_root) == "string"
    and ctx.project_root ~= ""
    and M.resolve_path(ctx.project_root, "/", ctx.realpath)
  if not project then
    return nil
  end
  local base = ((project == "/" and "" or project) .. "/.dross/"):lower()
  local lowered = target:lower()
  if lowered:sub(1, #base) ~= base then
    return nil
  end
  local rest = lowered:sub(#base + 1)
  for _, protected in ipairs(DROSS_PROTECTED) do
    if matches_allowed_prefix(rest, protected.prefix) then
      return protected.rule
    end
  end
  return nil
end

---@param path any
---@param session table
---@param ctx { project_root: string?, cwd: string?, transcript_path: string?, memory_dir: string|false|nil, claude_config_dir: string?, home: string?, realpath: function? }?
---@return boolean allowed, string rule
local function navigator_write(path, session, ctx)
  if type(path) ~= "string" or path == "" or type(ctx) ~= "table" then
    return false, OUTSIDE_RULE
  end
  local base = type(ctx.cwd) == "string" and ctx.cwd ~= "" and ctx.cwd or ctx.project_root
  if path:sub(1, 1) ~= "/" and type(base) ~= "string" then
    return false, OUTSIDE_RULE
  end
  local target = M.resolve_path(path, base or "/", ctx.realpath)
  if not target then
    return false, "the write target could not be resolved"
  end
  local protected_rule = test_commands_file_rule(target, session, ctx.realpath) or dross_protected_rule(target, ctx)
  if protected_rule then
    return false, protected_rule
  end
  local excluded_rule = nil
  for _, root in ipairs(M.writable_roots(session, ctx)) do
    local inside, rule = M.covers(root, target)
    if inside then
      return true, ""
    end
    excluded_rule = excluded_rule or rule
  end
  return false, excluded_rule or OUTSIDE_RULE
end

---Whether a navigator Bash command is one of the inbox's own: the exact watch
---command for the folder the session serves, or an rm of paths the inbox root
---covers (codriver.hook.inbox_bash). An rm argument is resolved exactly as a
---Write target is — from the payload's cwd, through realpath — and one that
---reaches the test-commands file or a protected .dross/ path is refused here
---too, whatever covers it.
---@param command any
---@param session table
---@param ctx table?
---@return boolean
local function inbox_bash_allows(command, session, ctx)
  local project_dir = session.project_dir
  if type(project_dir) ~= "string" or project_dir:sub(1, 1) ~= "/" then
    return false
  end

  local root = nil
  local resolve = function()
    return nil
  end
  if type(ctx) == "table" then
    for _, candidate in ipairs(M.writable_roots(session, ctx)) do
      if candidate.kind == "inbox" then
        root = candidate
      end
    end
    local base = type(ctx.cwd) == "string" and ctx.cwd ~= "" and ctx.cwd or ctx.project_root
    resolve = function(path)
      if path:sub(1, 1) ~= "/" and type(base) ~= "string" then
        return nil
      end
      local target = M.resolve_path(path, base or "/", ctx.realpath)
      if not target or test_commands_file_rule(target, session, ctx.realpath) or dross_protected_rule(target, ctx) then
        return nil
      end
      return target
    end
  end

  return inbox_bash.allows(command, {
    watch = inbox.watch_command(project_dir),
    root = root,
    resolve = resolve,
    covers = M.covers,
  })
end

---Pure decision core for the PreToolUse hook: no vim.* here, this is
---busted-testable and must stay that way.
---
---`ctx` carries what the entrypoint knows about the filesystem: the project
---root, the payload's cwd and transcript_path, the memory directory it
---resolved (c-8), and an injected realpath. Without it no navigator write is
---allowed.
---@param payload { tool: string, tool_input: table? }
---`session.test_commands` are allowed alongside `session.test_command`; a
---refused command that is one of `session.test_commands_elsewhere` is named
---as scoped to other projects rather than as off the allowlist.
---`session.test_commands_file` is never navigator-writable, whatever covers it.
---`session.project_dir` is the folder that session's Neovim serves; its
---message inbox is navigator-writable (c-3).
---@param session { live: boolean, role: string?, test_command: string?, test_commands: string[]?, test_commands_elsewhere: string[]?, test_commands_file: string?, bash_allow: table?, write_allow: table?, project_dir: string? }?
---@param ctx { project_root: string?, cwd: string?, transcript_path: string?, memory_dir: string|false|nil, claude_config_dir: string?, home: string?, realpath: function? }?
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
    if inbox_bash_allows(tool_input.command, session, ctx) then
      return { permission = "allow" }
    end
    local verdict = bash.evaluate(tool_input.command, session.test_command, session.bash_allow, session.test_commands)
    if verdict.allow then
      return { permission = "allow" }
    end
    if bash.matches_any(tool_input.command, session.test_commands_elsewhere) then
      return navigator_deny("Bash: " .. SCOPED_ELSEWHERE_RULE)
    end
    return navigator_deny("Bash: " .. (verdict.rule or "not on the read-only shell allowlist"))
  end

  local path_field = WRITE_TOOL_PATH_FIELD[tool]
  if path_field then
    local tool_input = payload.tool_input or {}
    local allowed, rule = navigator_write(tool_input[path_field], session, ctx)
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
---leave it guessing why. Names both ways to link one — :CodriverStart and the
---shell line :CodriverAttachCmd yields. Exported so the hook's mirrored
---fallback text can be asserted against it verbatim.
M.UNLINKED_NOTE = "codriver: this Claude is not linked to the live codriver session for this project, "
  .. "so it is held to that session's role. To link it, start Claude from :CodriverStart in that Neovim, "
  .. "or run the command :CodriverAttachCmd copies there in any terminal."

---Decide a call from a Claude carrying no live codriver session of its own,
---against every live session whose project contains it (c-1, c-5). Each
---session is decided exactly as a linked Claude would be (unlinked_role); the
---call is denied if any of them denies it — order-independent, so no pid or
---scan order can pick the permissive one. No sessions at all is no guard (c-4).
---@param payload { tool: string, tool_input: table? }
---@param sessions table[] probe-shaped sessions from codriver.hook.unlinked.match()
---@param ctx { project_root: string?, cwd: string?, transcript_path: string?, memory_dir: string|false|nil, claude_config_dir: string?, home: string?, realpath: function? }?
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
