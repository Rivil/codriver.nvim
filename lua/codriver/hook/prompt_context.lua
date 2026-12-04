-- The context codriver adds to every prompt submitted in a live session: the
-- current role and, while navigator, exactly what may be written and run.
--
-- Pure: no vim.* here, busted-testable, and it must stay that way. Every
-- location and command it lists is first put through the same decision core
-- the PreToolUse hook enforces with (decide for a linked Claude, decide_unlinked
-- for an unlinked one), so the list cannot promise what the hook refuses (c-5,
-- c-10). Writable paths and runnable commands are backticked spans; the dross
-- lines are compact plain text, expanded by group and verb.

local bash = require("codriver.hook.bash")
local decision = require("codriver.hook.decision")
local dross_policy = require("codriver.hook.dross_policy")
local inbox = require("codriver.inbox")

local M = {}

local PROBE = "codriver-probe.md"

-- Section headings, exported so a test can find each section.
M.WRITES_HEADING = "Writable (Write/Edit/MultiEdit/NotebookEdit), and nothing else:"
M.REFUSED_HEADING = "Refused even inside those:"
M.SHELL_HEADING = "Runnable shell commands (Bash) — every command in a pipeline must be one of these; "
  .. "output redirection (>) and command substitution are refused:"
M.DROSS_GROUPS_PREFIX = "- dross, any verb: "
M.DROSS_VERBS_PREFIX = "- dross, these verbs only: "
M.DROSS_DRIVER_ONLY_PREFIX = "- dross, driver-only (refused while navigator): "

---The placeholder the inbox rm line names a file by; the probe stands in for
---it when the line is checked against the hook.
M.INBOX_FILE = "<file>"
M.INBOX_RM_TAIL = " (-f and several files allowed) — delete a file in codriver's message inbox or its "
  .. "replies/: plain paths only, nothing else on the line"
M.INBOX_WATCH_TAIL = " — codriver's inbox watch, exactly as written, started with the Bash tool's "
  .. "run_in_background option"

M.DRIVER_TEXT = "codriver: you are the driver in this live codriver session — the keyboard is yours. "
  .. "codriver places no write restrictions on you while you drive."

M.UNKNOWN_TEXT = "codriver: the role of this live codriver session could not be determined, so codriver "
  .. "refuses every tool call until it can be read. Ask the human to check :CodriverStatus."

M.NAVIGATOR_HEAD = "codriver: you are the navigator in this live codriver session — the human is driving and "
  .. "writes the code. codriver's hook refuses every write and shell command not listed here; to write code, "
  .. "ask the human to run :CodriverHandover."

---@param dst string[]
---@param src string[]
local function extend(dst, src)
  for _, item in ipairs(src) do
    table.insert(dst, item)
  end
end

---@param s string
---@return string
local function span(s)
  return "`" .. s .. "`"
end

---How a writable root is shown: memory as the directory Claude itself names
---(the one the decision core allows, unresolved — c-8), directories with a
---trailing slash.
---@param root codriver.WritableRoot
---@return string
local function shown_path(root)
  if root.kind == "memory" and type(root.shown) == "string" then
    return root.shown .. "/"
  end
  if root.descendants_only then
    return root.path .. "/"
  end
  return root.path
end

---@param root codriver.WritableRoot
---@return string
local function describe(root)
  if root.kind == "dross" then
    return "dross planning state"
  elseif root.kind == "memory" then
    return "this project's Claude memory directory"
  elseif root.kind == "inbox" then
    return "codriver's message inbox"
  end
  return "write_allow entry " .. root.label
end

---`shown` as a directory prefix, ending in exactly one "/".
---@param shown string
---@return string
local function as_dir(shown)
  return shown:sub(-1) == "/" and shown or shown .. "/"
end

---@param sessions table[]
---@param ctx table
---@param allows fun(payload: table): boolean
---@return string[]
local function write_lines(sessions, ctx, allows)
  local roots, seen = {}, {}
  for _, session in ipairs(sessions) do
    if session.role == "navigator" then
      for _, root in ipairs(decision.writable_roots(session, ctx)) do
        if not seen[root.path] then
          seen[root.path] = true
          table.insert(roots, root)
        end
      end
    end
  end

  local writable, refused = {}, {}
  for _, root in ipairs(roots) do
    local shown = shown_path(root)
    -- Unlinked: a root from one navigator is kept only when every matched
    -- session allows a write under it, so the list is their intersection.
    if allows({ tool = "Write", tool_input = { file_path = as_dir(shown) .. PROBE } }) then
      table.insert(writable, "- " .. span(shown) .. " — " .. describe(root))
      for _, exclude in ipairs(root.excludes or {}) do
        -- A bare name is a directory (gate/); local.toml is a file.
        local name = exclude:find(".", 1, true) and exclude or exclude .. "/"
        table.insert(refused, "- " .. span(as_dir(shown) .. name))
      end
    end
  end

  local lines = { M.WRITES_HEADING }
  if #writable == 0 then
    table.insert(lines, "- nothing")
  end
  extend(lines, writable)
  if #refused > 0 then
    table.insert(lines, M.REFUSED_HEADING)
    extend(lines, refused)
  end
  return lines
end

---@param command string
---@return string
local function head_of(command)
  return command:match("^(%S+)") or command
end

---@param head string
---@return string
local function caveat(head)
  local options = bash.forbidden_options(head)
  if not options or #options == 0 then
    return ""
  end
  local names = {}
  for i, entry in ipairs(options) do
    names[i] = entry[1]
  end
  return " — never with " .. table.concat(names, ", ")
end

---The inbox's own shell commands (codriver.hook.inbox_bash) for each served
---folder: the rm form and the exact watch command, each listed only when the
---hook allows it — the rm form checked with a probe file in the folder.
---@param sessions table[]
---@param allows fun(payload: table): boolean
---@return string[]
local function inbox_shell_lines(sessions, allows)
  local lines, seen = {}, {}
  for _, session in ipairs(sessions) do
    local project_dir = session.role == "navigator" and session.project_dir or nil
    if type(project_dir) == "string" and project_dir:sub(1, 1) == "/" and not seen[project_dir] then
      seen[project_dir] = true
      local dir = inbox.dir(project_dir)
      if allows({ tool = "Bash", tool_input = { command = "rm " .. dir .. "/" .. PROBE } }) then
        table.insert(lines, "- " .. span("rm " .. dir .. "/" .. M.INBOX_FILE) .. M.INBOX_RM_TAIL)
      end
      local watch = inbox.watch_command(project_dir)
      if allows({ tool = "Bash", tool_input = { command = watch } }) then
        table.insert(lines, "- " .. span(watch) .. M.INBOX_WATCH_TAIL)
      end
    end
  end
  return lines
end

---@param sessions table[]
---@param allows fun(payload: table): boolean
---@return string[]
local function shell_lines(sessions, allows)
  local candidates, seen = {}, {}
  local test_commands = {}
  for _, session in ipairs(sessions) do
    if session.role == "navigator" then
      if type(session.test_command) == "string" then
        test_commands[session.test_command] = true
      end
      -- Only the commands runnable in this project; test_commands_elsewhere is
      -- deliberately never read here, so a command scoped away is not listed (c-5).
      if type(session.test_commands) == "table" then
        for _, command in ipairs(session.test_commands) do
          if type(command) == "string" then
            test_commands[command] = true
          end
        end
      end
      for _, command in ipairs(bash.runnable_examples(session.test_command, session.bash_allow, session.test_commands)) do
        if not seen[command] then
          seen[command] = true
          table.insert(candidates, command)
        end
      end
    end
  end

  local heads, git, tests = {}, {}, {}
  for _, command in ipairs(candidates) do
    if allows({ tool = "Bash", tool_input = { command = command } }) then
      if test_commands[command] then
        table.insert(tests, command)
      elseif command:sub(1, 4) == "git " then
        table.insert(git, command)
      else
        table.insert(heads, command)
      end
    end
  end

  local lines = { M.SHELL_HEADING }
  for _, command in ipairs(heads) do
    table.insert(lines, "- " .. span(command) .. caveat(head_of(command)))
  end
  if #git > 0 then
    local shown = {}
    for i, command in ipairs(git) do
      shown[i] = span(command)
    end
    table.insert(lines, "- " .. table.concat(shown, ", ") .. caveat("git"))
  end
  for _, command in ipairs(tests) do
    table.insert(lines, "- " .. span(command) .. " — the configured test command, exactly as written")
  end
  extend(lines, inbox_shell_lines(sessions, allows))
  return lines
end

---@param allows fun(payload: table): boolean
---@return string[]
local function dross_lines(allows)
  local function runnable(command)
    return allows({ tool = "Bash", tool_input = { command = command } })
  end

  local calls = dross_policy.allowed_calls()
  local groups = {}
  for _, group in ipairs(calls.groups) do
    if runnable("dross " .. group) then
      table.insert(groups, group)
    end
  end

  local verb_groups = {}
  for group in pairs(calls.verbs) do
    table.insert(verb_groups, group)
  end
  table.sort(verb_groups)
  local verbs = {}
  for _, group in ipairs(verb_groups) do
    local kept = {}
    for _, verb in ipairs(calls.verbs[group]) do
      if runnable("dross " .. group .. " " .. verb) then
        table.insert(kept, verb)
      end
    end
    if #kept > 0 then
      table.insert(verbs, group .. " " .. table.concat(kept, "|"))
    end
  end

  local denied = dross_policy.driver_only()
  local driver_only = { table.concat(denied.groups, ", ") }
  local denied_groups = {}
  for group in pairs(denied.verbs) do
    table.insert(denied_groups, group)
  end
  table.sort(denied_groups)
  for _, group in ipairs(denied_groups) do
    table.insert(driver_only, group .. " " .. table.concat(denied.verbs[group], "|"))
  end

  local lines = {}
  if #groups > 0 then
    table.insert(lines, M.DROSS_GROUPS_PREFIX .. table.concat(groups, ", "))
  end
  if #verbs > 0 then
    table.insert(lines, M.DROSS_VERBS_PREFIX .. table.concat(verbs, "; "))
  end
  table.insert(lines, M.DROSS_DRIVER_ONLY_PREFIX .. table.concat(driver_only, "; "))
  return lines
end

---@param sessions table[]
---@param ctx table
---@param allows fun(payload: table): boolean
---@return string
local function navigator_text(sessions, ctx, allows)
  local lines = { M.NAVIGATOR_HEAD, "" }
  extend(lines, write_lines(sessions, ctx, allows))
  table.insert(lines, "")
  extend(lines, shell_lines(sessions, allows))
  extend(lines, dross_lines(allows))
  return table.concat(lines, "\n")
end

---@param sessions table[]
---@return "navigator"|"driver"|"unknown"
local function effective_role(sessions)
  local navigator = false
  for _, session in ipairs(sessions) do
    if type(session) ~= "table" then
      return "unknown"
    elseif session.role == "navigator" then
      navigator = true
    elseif session.role ~= "driver" then
      return "unknown"
    end
  end
  if #sessions == 0 then
    return "unknown"
  end
  return navigator and "navigator" or "driver"
end

---The line naming a linked Claude's unanswered inbox messages (c-7), then a
---line saying the inbox could not be read when the lister returned a reason
---as its second value — or nil when there is neither. A lister that raises
---adds nothing: the role context must reach Claude whatever the inbox does.
---@param pending (string[]|fun(): string[], string|nil)|nil
---@return string|nil
local function inbox_line(pending)
  local names, err = pending, nil
  if type(pending) == "function" then
    local ok, listed, reason = pcall(pending)
    names = ok and listed or nil
    err = ok and reason or nil
  end
  local lines = {}

  local sorted = {}
  for _, name in ipairs(type(names) == "table" and names or {}) do
    if type(name) == "string" then
      table.insert(sorted, name)
    end
  end
  if #sorted > 0 then
    -- Every codriver name has a fixed-width stem: a byte sort is send order.
    table.sort(sorted)
    local shown = {}
    for i, name in ipairs(sorted) do
      shown[i] = span(name)
    end
    lines[#lines + 1] = (
      "codriver: %d unanswered message%s in codriver's inbox, oldest first: %s. "
      .. "Answer them as codriver's session-start instructions say."
    ):format(#sorted, #sorted == 1 and "" or "s", table.concat(shown, ", "))
  end

  -- Silence here would read as "nothing pending" when the inbox is unreadable.
  if type(err) == "string" and err ~= "" then
    lines[#lines + 1] = ("codriver: could not read codriver's inbox (%s) — messages may be waiting there unlisted."):format(
      span(err)
    )
  end

  return #lines > 0 and table.concat(lines, "\n") or nil
end

---The prompt context for a live-session resolution (codriver.hook.live), or
---nil when no live session governs this Claude (c-7).
---@param resolution codriver.LiveResolution|nil
---@param ctx table|nil the decision ctx; defaults to resolution.ctx
---@param opts { pending: (string[]|fun(): string[])|nil }|nil a linked Claude's pending inbox messages, or a lister for them
---@return string|nil
function M.build(resolution, ctx, opts)
  if type(resolution) ~= "table" then
    return nil
  end
  local kind = resolution.kind
  if kind ~= "linked" and kind ~= "unlinked" then
    return nil
  end
  ctx = type(ctx) == "table" and ctx or (type(resolution.ctx) == "table" and resolution.ctx or {})
  local sessions = type(resolution.sessions) == "table" and resolution.sessions or {}
  if kind == "linked" then
    sessions = { sessions[1] }
  end

  local allows
  if kind == "linked" then
    allows = function(payload)
      return decision.decide(payload, sessions[1], ctx).permission == "allow"
    end
  else
    allows = function(payload)
      return decision.decide_unlinked(payload, sessions, ctx).permission == "allow"
    end
  end

  local role = effective_role(sessions)
  local text
  if role == "driver" then
    text = M.DRIVER_TEXT
  elseif role == "navigator" then
    text = navigator_text(sessions, ctx, allows)
  else
    text = M.UNKNOWN_TEXT
  end

  if kind == "unlinked" then
    text = text .. "\n\n" .. decision.UNLINKED_NOTE
  else
    local line = inbox_line(type(opts) == "table" and opts.pending or nil)
    if line then
      text = text .. "\n\n" .. line
    end
  end
  return text
end

return M
