---@brief The navigator's two shell commands for the message inbox (c-3, c-4,
---c-5, c-15), checked ahead of the read-only shell allowlist.
---
---  * The watch command, exactly as inbox.watch_command() builds it for the
---    folder the session's Neovim serves: the whole string, trimmed, and
---    nothing else — no `&`, no `&& …`, no other folder or plugin root
---    (locked: watch_command).
---  * `rm [-f] <path>...`, only when every argument is a plain path
---    ([A-Za-z0-9._/-]) whose resolved target lies inside the inbox root.
---    The folder itself, a recursive flag, any other path, a glob, a quote,
---    an expansion, a separator or another rm binary all fall through to the
---    allowlist, which refuses them.
---
---This only ever answers "allowed" or "not mine": a command it does not allow
---is decided by codriver.hook.bash as before.
---
---Pure: path resolution and root coverage come in from codriver.hook.decision,
---so the inbox rm is resolved exactly as a Write to the same path would be.

local M = {}

---@class CodriverInboxBashOpts
---@field watch string|nil the exact watch command for this session, or nil when it has none
---@field root codriver.WritableRoot|nil the inbox root, or nil when the inbox gets no allowance
---@field resolve fun(path: string): string|nil the resolved target of an rm argument, or nil when refused
---@field covers fun(root: codriver.WritableRoot, target: string): boolean

-- Everything an allowed rm may contain: plain path bytes, `-` and spaces.
local RM_CHARSET = "^[A-Za-z0-9._/ %-]+$"

---Whether `command` is an inbox rm the root covers.
---@param trimmed string
---@param opts CodriverInboxBashOpts
---@return boolean
local function inbox_rm(trimmed, opts)
  if not opts.root or not trimmed:match(RM_CHARSET) then
    return false
  end
  local args = {}
  for arg in trimmed:gmatch("[^ ]+") do
    args[#args + 1] = arg
  end
  -- The bare name only: /bin/rm, sudo rm and `command rm` are not this.
  if args[1] ~= "rm" then
    return false
  end
  local paths = 0
  for i = 2, #args do
    local arg = args[i]
    -- `-f` is the one flag (no prompt for a file whose mode Claude may not
    -- own); -r, -R, -rf, -d, --recursive, -- and every other flag refuse.
    if arg ~= "-f" and arg:sub(1, 1) == "-" then
      return false
    elseif arg ~= "-f" then
      local target = opts.resolve(arg)
      if not target or not opts.covers(opts.root, target) then
        return false
      end
      paths = paths + 1
    end
  end
  return paths > 0
end

---Whether the navigator may run `command` as an inbox command.
---@param command any
---@param opts CodriverInboxBashOpts
---@return boolean
function M.allows(command, opts)
  if type(command) ~= "string" or command:find("[\r\n]") then
    return false
  end
  local trimmed = command:match("^[ \t]*(.-)[ \t]*$")
  if opts.watch and opts.watch ~= "" and trimmed == opts.watch then
    return true
  end
  return inbox_rm(trimmed, opts)
end

return M
