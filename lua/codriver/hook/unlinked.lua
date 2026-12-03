---Which live codriver Neovims an unlinked Claude falls under.
---
---Pure: no vim.* here, so it stays busted-testable. Everything that touches the
---world — symlink resolution, pid liveness, whether a Neovim's address still
---accepts a connection — comes in through `deps`.

local decision = require("codriver.hook.decision")

local M = {}

-- The record schema codriver.hook.state writes. Mirrored rather than required:
-- hook.state reaches for vim.*, and this module must not.
local SCHEMA = 1

---Absolute, symlink-resolved, trailing-slash-free form of `dir`, or nil when it
---is not an absolute path or cannot be resolved (a dangling symlink on the way).
---A relative dir is refused rather than resolved against "/": nothing here
---knows what it was relative to.
---@param dir any
---@param realpath fun(path: string): string|false|nil
---@return string|nil
local function resolve(dir, realpath)
  if type(dir) ~= "string" or dir:sub(1, 1) ~= "/" then
    return nil
  end
  return decision.resolve_path(dir, "/", realpath)
end

---True when resolved `target` is `root` or lies under it, on a path-segment
---boundary: /code/app contains /code/app/sub, never /code/app-old.
---@param root string resolved
---@param target string resolved
---@return boolean
local function within(root, target)
  if root == "/" then
    return true
  end
  return target == root or target:sub(1, #root + 1) == root .. "/"
end

---True when Claude's directory `claude_dir` lies inside the Neovim session's
---project directory `nvim_dir`, both resolved through `realpath` first (c-7).
---@param nvim_dir string
---@param claude_dir string
---@param realpath fun(path: string): string|false|nil
---@return boolean
function M.contains(nvim_dir, claude_dir, realpath)
  local root, target = resolve(nvim_dir, realpath), resolve(claude_dir, realpath)
  if not root or not target then
    return false
  end
  return within(root, target)
end

---A record any further thought can be spent on: parseable, this schema, owned
---by the pid its file is named for, and carrying a project directory and an
---address. Anything else is never matched (c-8). The role is deliberately not
---checked — a matched record with an unknown role is the decision's to deny.
---@param entry table
---@return boolean
local function usable(entry)
  local record = entry.record
  return type(record) == "table"
    and record.schema == SCHEMA
    and type(entry.pid_from_name) == "number"
    and record.pid == entry.pid_from_name
    and type(record.project_dir) == "string"
    and record.project_dir ~= ""
    and type(record.address) == "string"
    and record.address ~= ""
end

---Every entry from codriver.hook.state.scan() whose record is usable, whose
---project directory contains `claude_dir`, whose pid is alive and whose
---address accepts a connection — each as a probe-shaped session. Checked in
---that order, cheapest first: connectable() is never asked about an entry that
---does not contain the project or whose pid is dead (c-4, c-9).
---@param entries table[] state.scan() output
---@param claude_dir string|nil Claude's project directory
---@param deps { realpath: fun(path: string): string|false|nil, pid_alive: fun(pid: integer): boolean, connectable: fun(address: string): boolean }
---@return table[] sessions
function M.match(entries, claude_dir, deps)
  local sessions = {}
  if type(entries) ~= "table" then
    return sessions
  end

  local target = resolve(claude_dir, deps.realpath)
  if not target then
    return sessions
  end

  for _, entry in ipairs(entries) do
    if type(entry) == "table" and usable(entry) then
      local record = entry.record
      local root = resolve(record.project_dir, deps.realpath)
      if root and within(root, target) and deps.pid_alive(entry.pid_from_name) and deps.connectable(record.address) then
        sessions[#sessions + 1] = {
          live = true,
          pid = entry.pid_from_name,
          role = record.role,
          test_command = record.test_command,
          test_commands = record.test_commands,
          test_commands_elsewhere = record.test_commands_elsewhere,
          test_commands_file = record.test_commands_file,
          bash_allow = record.bash_allow,
          write_allow = record.write_allow,
          review_on_save = record.review_on_save,
          address = record.address,
          project_dir = record.project_dir,
        }
      end
    end
  end
  return sessions
end

return M
