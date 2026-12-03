---@brief Which directory Claude keeps this project's memory in (c-8).
---
---One answer, by precedence:
---
---  1. managed policy settings' `autoMemoryDirectory`
---  2. user settings' `autoMemoryDirectory` ($CLAUDE_CONFIG_DIR/settings.json,
---     or ~/.claude/settings.json when CLAUDE_CONFIG_DIR is unset)
---  3. git-root keying: Claude started in a subdirectory of a repo keeps memory
---     under the repo root's slug, `<projects>/<slug(git root)>/memory`
---  4. the `memory/` beside the session transcript (navigator-writes' rule)
---
---Whatever this returns becomes navigator-writable, so it trusts only sources a
---cloned repo cannot write (locked: memory_dir_trust): the project's own
---`.claude/settings.json` and `.claude/settings.local.json` are never read, not
---even to be ignored. A setting there therefore widens nothing; a memory write
---Claude makes under it fails closed.
---
---Pure: the filesystem, environment, platform and JSON decoder come in through
---`deps`. Never raises.

local M = {}

---Managed policy settings, by platform. Claude Code reads these with the
---highest precedence of any settings file.
M.MANAGED_SETTINGS = {
  darwin = "/Library/Application Support/ClaudeCode/managed-settings.json",
  linux = "/etc/claude-code/managed-settings.json",
}

---Longest slug codriver will compute. Claude truncates and hashes longer ones;
---rather than emulate that, codriver gives no answer (fail closed).
M.MAX_SLUG = 200

---@class CodriverMemoryDirDeps
---@field read fun(path: string): string|nil file contents, nil when unreadable
---@field kind fun(path: string): "file"|"directory"|nil what is at `path`; nil when nothing is
---@field getenv fun(name: string): string|nil
---@field platform string "darwin", "linux", ...
---@field decode fun(text: string): any JSON decoder; may raise or return nil

---@param path string
---@return string
local function dirname(path)
  local parent = path:match("^(.*)/[^/]*$")
  if parent == nil or parent == "" then
    return "/"
  end
  return parent
end

---@param path string
---@return string
local function strip_trailing(path)
  if path == "/" then
    return path
  end
  return (path:gsub("/+$", ""))
end

---Claude's project slug: every byte outside [A-Za-z0-9] becomes `-`.
---nil for a path with non-ASCII bytes or a slug longer than M.MAX_SLUG — the
---cases where Claude's own rule is not this simple one.
---@param path string
---@return string|nil
function M.slug(path)
  if path:find("[\128-\255]") then
    return nil
  end
  local slug = path:gsub("[^%w]", "-")
  if #slug > M.MAX_SLUG then
    return nil
  end
  return slug
end

---`autoMemoryDirectory` from one settings file, made absolute; nil when the
---file is missing, corrupt, or holds no usable value.
---@param path string
---@param deps CodriverMemoryDirDeps
---@return string|nil
local function setting_from(path, deps)
  local text = deps.read(path)
  if type(text) ~= "string" then
    return nil
  end
  local ok, decoded = pcall(deps.decode, text)
  if not ok or type(decoded) ~= "table" then
    return nil
  end
  local value = decoded.autoMemoryDirectory
  if type(value) ~= "string" or value == "" then
    return nil
  end
  if value == "~" or value:sub(1, 2) == "~/" then
    local home = deps.getenv("HOME")
    if type(home) ~= "string" or home:sub(1, 1) ~= "/" then
      return nil
    end
    value = strip_trailing(home) .. value:sub(2)
  end
  if value:sub(1, 1) ~= "/" then
    return nil
  end
  return strip_trailing(value)
end

---The user settings file: $CLAUDE_CONFIG_DIR/settings.json when set, else
---$HOME/.claude/settings.json.
---@param deps CodriverMemoryDirDeps
---@return string|nil
local function user_settings_path(deps)
  local config = deps.getenv("CLAUDE_CONFIG_DIR")
  if type(config) == "string" and config:sub(1, 1) == "/" then
    return strip_trailing(config) .. "/settings.json"
  end
  local home = deps.getenv("HOME")
  if type(home) == "string" and home:sub(1, 1) == "/" then
    return strip_trailing(home) .. "/.claude/settings.json"
  end
  return nil
end

---The nearest ancestor of `dir` (itself included) holding a `.git` — a
---directory, or a file for a worktree.
---@param dir string
---@param deps CodriverMemoryDirDeps
---@return string|nil
local function git_root(dir, deps)
  dir = strip_trailing(dir)
  while true do
    local marker = (dir == "/" and "" or dir) .. "/.git"
    local kind = deps.kind(marker)
    if kind == "directory" or kind == "file" then
      return dir
    end
    if dir == "/" then
      return nil
    end
    dir = dirname(dir)
  end
end

---@param ctx { project_root: string|nil, transcript_path: string|nil }
---@param deps CodriverMemoryDirDeps
---@return string|nil dir Claude's memory directory for this project, unresolved
---@return string|nil source "managed"|"user"|"git_root"|"transcript"
function M.resolve(ctx, deps)
  ctx = type(ctx) == "table" and ctx or {}

  local managed = M.MANAGED_SETTINGS[deps.platform]
  local value = managed and setting_from(managed, deps)
  if value then
    return value, "managed"
  end

  local user = user_settings_path(deps)
  value = user and setting_from(user, deps)
  if value then
    return value, "user"
  end

  local transcript = ctx.transcript_path
  if type(transcript) ~= "string" or transcript:sub(1, 1) ~= "/" then
    return nil, nil
  end
  local session_dir = dirname(transcript)
  local beside = (session_dir == "/" and "" or session_dir) .. "/memory"

  local root = ctx.project_root
  if type(root) ~= "string" or root:sub(1, 1) ~= "/" then
    return beside, "transcript"
  end
  root = strip_trailing(root)

  local repo = git_root(root, deps)
  if repo == nil or repo == root then
    -- Not in a repo, or started at its root: the transcript's own directory is
    -- the one Claude keyed this session on.
    return beside, "transcript"
  end

  -- Started in a subdirectory: Claude keys memory on the repo root. A root
  -- whose slug codriver cannot compute gives no answer at all — the
  -- beside-transcript directory is not where this Claude keeps memory.
  local slug = M.slug(repo)
  if not slug then
    return nil, nil
  end
  local projects = dirname(session_dir)
  return (projects == "/" and "" or projects) .. "/" .. slug .. "/memory", "git_root"
end

return M
