local dross_policy = require("codriver.hook.dross_policy")

local M = {}

local ALLOWED_HEADS = {
  rg = true,
  grep = true,
  find = true,
  git = true,
  ls = true,
  cat = true,
  head = true,
  wc = true,
}

local GIT_ALLOWED_SUBCOMMANDS = {
  status = true,
  log = true,
  diff = true,
  show = true,
  blame = true,
  ["ls-files"] = true,
  ["rev-parse"] = true,
  ["symbolic-ref"] = true,
}

-- Options that turn an otherwise read-only head into a writer or a runner.
-- Matched as substrings of the segment with quotes and backslashes stripped,
-- so `find . "-delete"` cannot hide one; a false positive (a -name pattern
-- that happens to contain "-delete") refuses, which is the safe direction.
local HEAD_FORBIDDEN_OPTIONS = {
  find = {
    { "-delete", "find -delete deletes files" },
    { "-exec", "find -exec/-execdir runs a command per file" },
    { "-ok", "find -ok/-okdir runs a command per file" },
    { "-fprint", "find -fprint/-fprint0/-fprintf writes a file" },
    { "-fls", "find -fls writes a file" },
  },
  rg = {
    { "--pre", "rg --pre runs a command per file" },
  },
  git = {
    { "--output", "git --output writes a file" },
  },
}

-- `git symbolic-ref` reads with one ref argument and writes with two (or
-- with -d/-m); only the read form is allowed.
local SYMBOLIC_REF_READ_FLAGS = {
  ["-q"] = true,
  ["--quiet"] = true,
  ["--short"] = true,
  ["--no-recurse"] = true,
  ["--recurse"] = true,
}

local function trimHelper(text)
  return text:match("^%s*(.-)%s*$")
end

local function splitHelper(text)
  local chunks = {}
  for chunk in text:gmatch("[^|;&]+") do
    table.insert(chunks, trimHelper(chunk))
  end
  return chunks
end

local function headToken(segment)
  local seg = trimHelper(segment):match("^(%S+)")
  if type(seg) == "string" then
    return seg
  end

  return nil
end

local function segmentToken(segment)
  local seg = trimHelper(segment):match("^%S+%s+(%S+)")
  return seg
end

local function hasRedirection(command)
  if command:find(">") then
    return true
  end

  return false
end

local function hasSubstitution(command)
  if command:find("$(", 1, true) then
    return true
  end
  if command:find("`", 1, true) then
    return true
  end
  if command:find("<(", 1, true) then
    return true
  end
  return false
end

---@param segment string
---@return string? rule the forbidden option found, if any
local function forbiddenOption(head, segment)
  local options = HEAD_FORBIDDEN_OPTIONS[head]
  if not options then
    return nil
  end
  local flat = segment:gsub("[\"'\\]", "")
  for _, entry in ipairs(options) do
    if flat:find(entry[1], 1, true) then
      return entry[2]
    end
  end
  return nil
end

---@param segment string
---@return boolean
local function symbolicRefReadOnly(segment)
  local positional = 0
  local seen_subcommand = false
  for word in segment:gmatch("%S+") do
    if not seen_subcommand then
      seen_subcommand = word == "symbolic-ref"
    elseif word:sub(1, 1) == "-" then
      if not SYMBOLIC_REF_READ_FLAGS[word] then
        return false
      end
    else
      positional = positional + 1
    end
  end
  return positional <= 1
end

---@return string? rule why the segment is refused, nil when allowed
local function segmentRefusal(segment, heads, git_subcommands)
  local head = headToken(segment)
  if type(head) ~= "string" or not heads[head] then
    return ("%s is not on the read-only shell allowlist"):format(tostring(head))
  end

  local forbidden = forbiddenOption(head, segment)
  if forbidden then
    return forbidden
  end

  if head == "git" then
    local second = segmentToken(segment)
    if type(second) ~= "string" or not git_subcommands[second] then
      return ("git %s is not a read-only git subcommand"):format(tostring(second))
    end
    if second == "symbolic-ref" and not symbolicRefReadOnly(segment) then
      return "git symbolic-ref may only read a ref (one argument, no -d/-m)"
    end
  end

  return nil
end

---Copy `defaults` into a new set and add every string in `additions`. Never
---mutates `defaults` — the hardcoded floor stays intact across calls.
---@param defaults table<string, true>
---@param additions string[]|nil
---@return table<string, true>
local function merge_set(defaults, additions)
  local merged = {}
  for key in pairs(defaults) do
    merged[key] = true
  end
  for _, item in ipairs(additions or {}) do
    merged[item] = true
  end
  return merged
end

---The hardcoded heads/git-subcommand defaults merged with a session's
---`bash_allow` additions — additive only, never replacing the defaults.
---@param bash_allow { heads: string[]|nil, git_subcommands: string[]|nil }|nil
---@return { heads: table<string, true>, git_subcommands: table<string, true> }
function M.effective_allowlist(bash_allow)
  bash_allow = bash_allow or {}
  return {
    heads = merge_set(ALLOWED_HEADS, bash_allow.heads),
    git_subcommands = merge_set(GIT_ALLOWED_SUBCOMMANDS, bash_allow.git_subcommands),
  }
end

---Whether `command`, trimmed, is exactly one of `commands`, each trimmed.
---Whole-string equality only, never a prefix: a test command is a
---deliberate write-capable hole and must not widen to anything sharing its
---leading tokens. Non-string entries and a non-table list never match.
---@param command any
---@param commands any
---@return boolean
function M.matches_any(command, commands)
  if type(command) ~= "string" or type(commands) ~= "table" then
    return false
  end
  local wanted = trimHelper(command)
  if wanted == "" then
    return false
  end
  for _, candidate in ipairs(commands) do
    if type(candidate) == "string" and trimHelper(candidate) == wanted then
      return true
    end
  end
  return false
end

---Full verdict for a navigator Bash command, naming the rule that refused it.
---`test_command` (opts.test_command) and every entry of `test_commands` (the
---session's test commands runnable in this project) are allowed on an exact
---trimmed match.
---@param command any
---@param test_command string?
---@param bash_allow table?
---@param test_commands string[]?
---@return { allow: boolean, rule: string? }
function M.evaluate(command, test_command, bash_allow, test_commands)
  if type(command) ~= "string" or trimHelper(command) == "" then
    return { allow = false, rule = "an empty command" }
  end
  if M.matches_any(command, { test_command }) or M.matches_any(command, test_commands) then
    return { allow = true }
  end
  -- A newline ends a command as surely as `;` does, and the segment splitter
  -- below does not split on it — so it is refused outright.
  if command:find("[\n\r]") then
    return { allow = false, rule = "a newline chains commands" }
  end

  -- Any `dross` anywhere in a chain sends the whole command to the dross
  -- policy, which refuses every metacharacter: a dross call must run alone.
  local segs = splitHelper(command)
  for _, seg in ipairs(segs) do
    if headToken(seg) == "dross" then
      return dross_policy.evaluate(trimHelper(command))
    end
  end

  if hasRedirection(command) then
    return { allow = false, rule = "output redirection (>) writes a file" }
  end
  if hasSubstitution(command) then
    return { allow = false, rule = "command substitution runs a command the allowlist never saw" }
  end
  if #segs == 0 then
    return { allow = false, rule = "an empty command" }
  end
  local allowlist = M.effective_allowlist(bash_allow)
  for _, seg in ipairs(segs) do
    local refusal = segmentRefusal(seg, allowlist.heads, allowlist.git_subcommands)
    if refusal then
      return { allow = false, rule = refusal }
    end
  end

  return { allow = true }
end

---The forbidden options of a read-only head, as `{ option, rule }` pairs —
---a copy of the table segmentRefusal() checks, nil when the head has none.
---@param head string
---@return { [1]: string, [2]: string }[]?
function M.forbidden_options(head)
  local options = HEAD_FORBIDDEN_OPTIONS[head]
  if not options then
    return nil
  end
  local copy = {}
  for i, entry in ipairs(options) do
    copy[i] = { entry[1], entry[2] }
  end
  return copy
end

---@param set table<string, true>
---@return string[]
local function sorted_keys(set)
  local out = {}
  for key in pairs(set) do
    table.insert(out, key)
  end
  table.sort(out)
  return out
end

---One runnable example per allowance: each allowed head on its own, one
---`git <sub>` per allowed git subcommand (bare `git` is refused), then the
---exact test command, then each of `test_commands` not already listed. Every
---allowlist example is passed through evaluate(), so a bash_allow entry the
---matcher would split or refuse ("a;b") is dropped. Test commands scoped to
---other projects are never passed in, so never listed. Enumeration only: this
---never widens what evaluate() allows.
---@param test_command string?
---@param bash_allow table?
---@param test_commands string[]?
---@return string[]
function M.runnable_examples(test_command, bash_allow, test_commands)
  local allowlist = M.effective_allowlist(bash_allow)
  local candidates = {}
  for _, head in ipairs(sorted_keys(allowlist.heads)) do
    if head ~= "git" then
      table.insert(candidates, head)
    end
  end
  if allowlist.heads.git then
    for _, sub in ipairs(sorted_keys(allowlist.git_subcommands)) do
      table.insert(candidates, "git " .. sub)
    end
  end

  local out, seen = {}, {}
  for _, candidate in ipairs(candidates) do
    if not seen[candidate] and M.evaluate(candidate, nil, bash_allow).allow then
      seen[candidate] = true
      table.insert(out, candidate)
    end
  end
  -- opts.test_command is usually also among test_commands (merged in as a
  -- plain entry), so each is listed once, keyed on its trimmed form.
  local function add_test(command)
    if type(command) ~= "string" then
      return
    end
    local key = trimHelper(command)
    if key ~= "" and not seen[key] then
      seen[key] = true
      table.insert(out, command)
    end
  end
  add_test(test_command)
  if type(test_commands) == "table" then
    for _, command in ipairs(test_commands) do
      add_test(command)
    end
  end
  return out
end

---Boolean form of evaluate(), kept for existing callers.
function M.allows(command, test_command, bash_allow, test_commands)
  return M.evaluate(command, test_command, bash_allow, test_commands).allow
end

return M
