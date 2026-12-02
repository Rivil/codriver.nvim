-- Navigator policy for `dross` CLI calls. Pure string work, no vim.* — it
-- runs inside the PreToolUse hook and is busted-tested like hook/bash.lua.
--
-- The hook sees CLI calls, never skill names, so the table below is built
-- from what the skill prompts in ~/.claude/dross/prompts/ actually invoke:
--
--   * driver-only: calls that only /dross-execute and /dross-quick make to
--     drive the code-writing loop (arm a task, move its status, record its
--     changes, end the quick, switch branches outside a phase).
--   * hook-owned: `dross gate` — its results gate commits; the navigator
--     must not be able to run or record one.
--   * consent: grants a human gives dross to run code (`trust`, `remote
--     grant`). The prompts themselves say never to run these on the user's
--     behalf.
--   * everything the planning skills call is allowed, including ship, pr,
--     issue, protect, test and verify (a human decision, 2026-11-30).
--
-- Anything not named here is refused: an allowlist, same as hook/bash.lua.

local M = {}

local DRIVER_ONLY = "driver-only"

-- Whole groups, verb not inspected.
local GROUP_ALLOW = {
  architecture = true,
  codex = true,
  debug = true,
  defaults = true,
  deferred = true,
  doctor = true,
  help = true,
  hooks = true,
  init = true,
  interaction = true,
  issue = true,
  ["local"] = true,
  milestone = true,
  mutation = true,
  onboard = true,
  pause = true,
  pr = true,
  profile = true,
  project = true,
  prompt = true,
  protect = true,
  quality = true,
  reentry = true,
  rule = true,
  security = true,
  ship = true,
  state = true,
  stats = true,
  status = true,
  survivor = true,
  techdebt = true,
  test = true,
  validate = true,
  verify = true,
  watch = true,
}

-- Whole groups refused, with the rule the refusal names.
local GROUP_DENY = {
  execute = "dross execute is driver-only",
  quick = "dross quick is driver-only",
  review = "dross review is driver-only (solo per-task review of the code being written)",
  checkout = "dross checkout is driver-only — the navigator switches branches only through "
    .. "dross phase create / dross phase checkout",
  ["base-branch"] = "dross base-branch is driver-only",
  install = "dross install is driver-only",
  update = "dross update is driver-only",
  gate = "dross gate is hook-owned — the navigator may not run or record a gate",
  trust = "dross trust is a human consent grant",
}

-- Groups decided per verb. `allow` lists the verbs the prompts call (plus
-- read-only show/list); `deny` names a reason; any other verb is refused as
-- not allowlisted.
local VERB_POLICY = {
  phase = {
    allow = {
      checkout = true,
      complete = true,
      confirm = true,
      create = true,
      edges = true,
      facts = true,
      list = true,
      ["mark-new"] = true,
      number = true,
      show = true,
    },
    deny = {},
  },
  task = {
    allow = { add = true, edit = true, show = true, list = true },
    deny = { status = DRIVER_ONLY, next = DRIVER_ONLY, dispatch = DRIVER_ONLY, check = DRIVER_ONLY },
  },
  changes = {
    allow = { show = true },
    deny = { record = DRIVER_ONLY },
  },
  stack = {
    allow = { detect = true, list = true, show = true },
    deny = { loadout = DRIVER_ONLY },
  },
  env = {
    allow = { list = true },
    deny = {
      set = "rewrites the env Claude Code hands its hooks, codriver's included",
      unset = "rewrites the env Claude Code hands its hooks, codriver's included",
    },
  },
  remote = {
    allow = { status = true, bootstrap = true },
    deny = { grant = "is a human consent grant", revoke = "is a human consent grant" },
  },
}

---@param set table<string, any>
---@return string[]
local function sorted_keys(set)
  local out = {}
  for key in pairs(set) do
    table.insert(out, key)
  end
  table.sort(out)
  return out
end

---What the navigator may run, built from the same tables evaluate() reads:
---`groups` are allowed whole (any verb), `verbs[group]` lists the exact
---verbs of a per-verb group. A per-verb group never appears in `groups` —
---listing `task` bare would present `dross task status` as runnable.
---@return { groups: string[], verbs: table<string, string[]> }
function M.allowed_calls()
  local verbs = {}
  for group, policy in pairs(VERB_POLICY) do
    verbs[group] = sorted_keys(policy.allow)
  end
  return { groups = sorted_keys(GROUP_ALLOW), verbs = verbs }
end

---What stays refused while navigator by name: whole groups, and the denied
---verbs of each per-verb group.
---@return { groups: string[], verbs: table<string, string[]> }
function M.driver_only()
  local verbs = {}
  for group, policy in pairs(VERB_POLICY) do
    local denied = sorted_keys(policy.deny)
    if #denied > 0 then
      verbs[group] = denied
    end
  end
  return { groups = sorted_keys(GROUP_DENY), verbs = verbs }
end

-- The brief's list, plus a lone `&` (background) and CR: either one
-- separates commands just as well as `;`.
local METACHARS = { ";", "&", "|", "`", "$(", ">", "<", "\n", "\r" }

local WORD = "^[a-z][a-z0-9-]*$"

---True when `command` contains any shell metacharacter that could chain,
---substitute or redirect.
---@param command string
---@return boolean
function M.has_metachar(command)
  for _, char in ipairs(METACHARS) do
    if command:find(char, 1, true) then
      return true
    end
  end
  return false
end

---@param command string
---@return string[]
local function words(command)
  local out = {}
  for word in command:gmatch("%S+") do
    table.insert(out, word)
  end
  return out
end

---Decide a command whose first word is `dross`.
---
---Group and verb must be bare lowercase words: anything quoted, escaped or
---expanded is refused rather than parsed, so the word the shell executes is
---always the word that was checked.
---@param command string
---@return { allow: boolean, rule: string? }
function M.evaluate(command)
  if M.has_metachar(command) then
    return {
      allow = false,
      rule = "a dross command must run alone — no ; & | ` $( > < or newline",
    }
  end

  local argv = words(command)
  if argv[1] ~= "dross" then
    return { allow = false, rule = "not a dross command" }
  end

  local group = argv[2]
  if type(group) ~= "string" or not group:match(WORD) then
    return { allow = false, rule = "a dross command must name its subcommand first, as a bare word" }
  end

  if GROUP_ALLOW[group] then
    return { allow = true }
  end
  if GROUP_DENY[group] then
    return { allow = false, rule = GROUP_DENY[group] }
  end

  local policy = VERB_POLICY[group]
  if not policy then
    return { allow = false, rule = ("dross %s is not on the navigator's dross allowlist"):format(group) }
  end

  local verb = argv[3]
  if type(verb) ~= "string" or not verb:match(WORD) then
    return {
      allow = false,
      rule = ("dross %s must name its subcommand first, as a bare word"):format(group),
    }
  end
  if policy.allow[verb] then
    return { allow = true }
  end
  local why = policy.deny[verb]
  if why == DRIVER_ONLY then
    return { allow = false, rule = ("dross %s %s is driver-only"):format(group, verb) }
  end
  if why then
    return { allow = false, rule = ("dross %s %s %s"):format(group, verb, why) }
  end
  return { allow = false, rule = ("dross %s %s is not on the navigator's dross allowlist"):format(group, verb) }
end

return M
