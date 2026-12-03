---The test-commands file: a list of test commands a navigator may run, each
---either allowed in every project or scoped to the projects it belongs to.
---
---Pure: no vim.* here, so it stays busted-testable. The file is read with io,
---and everything else that touches the world — symlink resolution and the home
---directory — comes in through `deps`.
---
---The file is data, never a script (locked: file_evaluation). It is loaded
---text-only into an empty environment where any global read or write raises,
---with string methods switched off and an instruction cap on, so the only thing
---it can do is build and return a table of literals.

local M = {}

-- Instructions the chunk may execute before it is called a runaway. A list of
-- literals needs a few per entry; a million is generous without being a hang.
local INSTRUCTION_CAP = 1000000

-- Errno for "no such file or directory", the one read failure that means "no
-- file" rather than "a file we could not read". 2 on Linux and macOS alike.
local ENOENT = 2

---Where the test-commands file lives: `$XDG_CONFIG_HOME/codriver/`, or
---`$HOME/.config/codriver/` when XDG_CONFIG_HOME is unset, empty or relative
---(the XDG spec says a relative value is to be ignored). NVIM_APPNAME is
---deliberately not consulted: the file is codriver's, not one Neovim config's.
---@param env table<string, string|nil> environment variables
---@return string|nil path nil when neither variable gives an absolute base
function M.default_path(env)
  local base
  local xdg = env.XDG_CONFIG_HOME
  if type(xdg) == "string" and xdg:sub(1, 1) == "/" then
    base = xdg
  elseif type(env.HOME) == "string" and env.HOME:sub(1, 1) == "/" then
    base = env.HOME .. "/.config"
  else
    return nil
  end
  base = base:gsub("/+$", "")
  return base .. "/codriver/test_commands.lua"
end

---@param value any
---@return string|nil trimmed non-empty string
local function nonblank(value)
  if type(value) ~= "string" then
    return nil
  end
  local trimmed = value:match("^%s*(.-)%s*$")
  if trimmed == "" then
    return nil
  end
  return trimmed
end

---True when every key of `t` is 1..#t: a list, with nothing riding along.
---@param t table
---@return boolean
local function is_list(t)
  local n = 0
  for _ in pairs(t) do
    n = n + 1
  end
  return n == #t
end

---A projects element is a path we can place without guessing what it is
---relative to: absolute, bare `~`, or `~/…`. `~user/…` is refused — expanding
---another user's home is not something a permission list should need.
---@param p any
---@return boolean
local function valid_project(p)
  if type(p) ~= "string" or p == "" then
    return false
  end
  return p:sub(1, 1) == "/" or p == "~" or p:sub(1, 2) == "~/"
end

---Validate one entry and return its normalised copy, or nil and what is wrong.
---@param entry any
---@return (string|{command: string, projects: string[]})|nil
---@return string|nil err
local function validate_entry(entry)
  if type(entry) == "string" then
    local command = nonblank(entry)
    if not command then
      return nil, "command must be a non-empty string"
    end
    return command
  end
  if type(entry) ~= "table" then
    return nil, "must be a string or a { command = ..., projects = { ... } } table, got " .. type(entry)
  end
  for key in pairs(entry) do
    if key ~= "command" and key ~= "projects" then
      return nil, "unknown field " .. tostring(key) .. " (only command and projects are allowed)"
    end
  end
  local command = nonblank(entry.command)
  if not command then
    return nil, "command must be a non-empty string"
  end
  local projects = entry.projects
  if type(projects) ~= "table" or not is_list(projects) or #projects == 0 then
    return nil, "projects must be a non-empty list of paths"
  end
  local copy = {}
  for j, p in ipairs(projects) do
    if not valid_project(p) then
      return nil, "projects[" .. j .. "] must be an absolute path or start with ~/, got " .. tostring(p)
    end
    copy[j] = p
  end
  return { command = command, projects = copy }
end

---Run the compiled chunk under the sandbox's runtime limits and return what
---it returned, or nil and the error. The string metatable and the debug hook
---are process-wide, so both are restored before anything else happens — on
---success, on an error, and on the instruction cap alike.
---@param chunk function
---@param path string
---@return any value
---@return string|nil err
local function run_sandboxed(chunk, path)
  local string_mt = getmetatable("")
  local string_index = string_mt.__index
  local cap_message = path .. ": exceeded the instruction limit (a loop that never ends?)"
  local method_message = "test_commands.lua is data only: string methods are not available"
  local source = "@" .. path

  if jit then
    -- LuaJIT never fires count hooks inside compiled traces, so a hot loop
    -- would run straight past the cap with the JIT on.
    jit.off(chunk, true)
  end

  -- Order matters: whatever hook was installed (luacov's line hook, under
  -- coverage) is swapped out before string methods go away and comes back only
  -- after they return, or it would fire in between and hit the raising index.
  local saved_hook, saved_mask, saved_count = debug.gethook()
  -- The hook raises only while the file's own code is running. It stays
  -- installed for a few instructions after pcall returns, until the restore
  -- below; firing there must not throw outside the protected call and leave
  -- string methods switched off.
  debug.sethook(function()
    local running = debug.getinfo(2, "S")
    if running and running.source == source then
      error(cap_message, 0)
    end
  end, "", INSTRUCTION_CAP)
  string_mt.__index = function()
    error(method_message, 2)
  end

  local ok, value = pcall(chunk)

  string_mt.__index = string_index
  debug.sethook(saved_hook, saved_mask, saved_count)

  if not ok then
    return nil, tostring(value)
  end
  return value
end

---An environment with nothing in it, where reaching for anything is an error
---rather than a silent nil: `os.execute` should fail loudly, not as "attempt
---to index nil".
---@return table
local function empty_env()
  return setmetatable({}, {
    __index = function(_, key)
      error("test_commands.lua is data only: global " .. tostring(key) .. " is not available", 2)
    end,
    __newindex = function(_, key)
      error("test_commands.lua is data only: cannot set global " .. tostring(key), 2)
    end,
  })
end

---`message` prefixed with `path` unless it already leads with it, as Lua's own
---"path:line: …" errors do: every error this module returns names the file.
---@param path string
---@param message any
---@return string
local function naming(path, message)
  message = tostring(message)
  if message:sub(1, #path) == path then
    return message
  end
  return path .. ": " .. message
end

---Read and validate the test-commands file at `path`.
---
---A missing file is not an error: it returns no entries. Anything else that
---stops the file being read or understood — unreadable, a directory, a syntax
---error, a forbidden operation, a malformed entry — returns no entries and an
---error naming the file and what is wrong (c-6, c-9).
---@param path string
---@return (string|{command: string, projects: string[]})[] entries
---@return string|nil err
function M.load(path)
  local file, open_err, errno = io.open(path, "r")
  if not file then
    if errno == ENOENT then
      return {}, nil
    end
    return {}, naming(path, open_err)
  end
  local text, read_err = file:read("*a")
  -- The handle was only read from: a failed close loses nothing, and the read
  -- result below already says whether the contents arrived.
  file:close()
  if not text then
    return {}, naming(path, read_err)
  end

  local chunk, load_err = load(text, "@" .. path, "t", empty_env())
  if not chunk then
    return {}, naming(path, load_err)
  end

  local value, run_err = run_sandboxed(chunk, path)
  if run_err then
    return {}, naming(path, run_err)
  end
  if type(value) ~= "table" then
    return {}, path .. ": must return a list of entries, got " .. type(value)
  end
  if not is_list(value) then
    return {}, path .. ": must return a list of entries, not a table with named keys"
  end

  local entries = {}
  for i, entry in ipairs(value) do
    local normalised, err = validate_entry(entry)
    if not normalised then
      return {}, path .. ": entry " .. i .. ": " .. err
    end
    entries[i] = normalised
  end
  return entries, nil
end

---`~` and `~/…` against `home`; anything else unchanged. nil when the path
---needs a home and there is none.
---@param p string
---@param home string|nil
---@return string|nil
local function expand(p, home)
  if p == "~" or p:sub(1, 2) == "~/" then
    if type(home) ~= "string" or home == "" then
      return nil
    end
    return home .. p:sub(2)
  end
  return p
end

---The fully resolved form of an existing absolute path, or nil. A path that
---does not resolve — not on this machine, or a dangling symlink — is nil, and
---a nil never matches anything.
---@param p string|nil
---@param realpath fun(path: string): string|false|nil
---@return string|nil
local function real(p, realpath)
  if type(p) ~= "string" or p:sub(1, 1) ~= "/" then
    return nil
  end
  local resolved = realpath(p)
  if type(resolved) ~= "string" then
    return nil
  end
  return resolved
end

---True when resolved `target` is `root` or lies under it, on a path-segment
---boundary: ~/dev/foo contains ~/dev/foo/sub, never ~/dev/foo-bar (c-4).
---@param root string
---@param target string
---@return boolean
local function within(root, target)
  if root == "/" then
    return true
  end
  return target == root or target:sub(1, #root + 1) == root .. "/"
end

---Split loaded entries by whether they apply in `project_dir`.
---
---A command is in `here` if any entry naming it permits it in this project —
---a plain string, or a scoped entry one of whose projects contains it — in
---whatever order the entries come (c-11). It is in `elsewhere` only when every
---entry naming it is scoped away. With no project dir, or one that does not
---resolve, every scoped entry is elsewhere (c-10).
---@param entries (string|{command: string, projects: string[]})[]
---@param project_dir string|nil
---@param deps { realpath: fun(path: string): string|false|nil, home: string|nil }
---@return { here: string[], elsewhere: string[] }
function M.resolve(entries, project_dir, deps)
  local project = real(project_dir, deps.realpath)
  local permitted, order = {}, {}

  for _, entry in ipairs(entries or {}) do
    local command, allowed
    if type(entry) == "string" then
      command, allowed = entry, true
    elseif type(entry) == "table" and type(entry.command) == "string" then
      command, allowed = entry.command, false
      if project then
        for _, p in ipairs(entry.projects or {}) do
          local root = real(expand(p, deps.home), deps.realpath)
          if root and within(root, project) then
            allowed = true
            break
          end
        end
      end
    end
    -- Anything else was refused by load(); an entry that never went through it
    -- grants nothing rather than raising here.
    if command then
      if permitted[command] == nil then
        order[#order + 1] = command
      end
      permitted[command] = permitted[command] or allowed
    end
  end

  local result = { here = {}, elsewhere = {} }
  for _, command in ipairs(order) do
    local list = permitted[command] and result.here or result.elsewhere
    list[#list + 1] = command
  end
  return result
end

return M
