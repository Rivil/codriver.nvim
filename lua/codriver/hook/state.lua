local test_commands = require("codriver.test_commands")

local M = {}

local SCHEMA = 1
M.SCHEMA = SCHEMA

-- The fields a caller hands publish(). `schema`, `pid` and `project_dir` are
-- this module's to write, never the caller's.
--
-- test_command is opts.test_command, unchanged. test_commands lists every test
-- command runnable in the serving project, test_commands_elsewhere the scoped
-- ones pinned only to other projects (so a refusal can say so), and
-- test_commands_file the resolved path they were loaded from.
local FIELDS = {
  "role",
  "test_command",
  "test_commands",
  "test_commands_elsewhere",
  "test_commands_file",
  "bash_allow",
  "write_allow",
  "review_on_save",
  "address",
}

-- The fields read() turns from JSON null (vim.NIL, which is truthy) into nil.
local NULLABLE = {
  "test_command",
  "test_commands",
  "test_commands_elsewhere",
  "test_commands_file",
  "bash_allow",
  "write_allow",
  "review_on_save",
  "address",
  "project_dir",
}

-- The project directory the running :CodriverStart session armed, or nil while
-- no session is serving. Module state rather than a publish() argument so every
-- republish — the role flip on handover above all — carries it without each
-- caller having to remember it (c-1).
local serving = nil

-- The last record publish() was handed, so set_serving() can republish it in
-- full. Deliberately kept across clear(): a session restarted after :CodriverStop
-- republishes the in-memory role rather than waiting for the next role change.
local last = nil

-- The test-commands file's loaded entries and the path they came from, once
-- set_test_commands() has been told. While nil, publish() passes a caller's
-- own test_commands fields through untouched.
local scoped = nil

---What codriver.test_commands.resolve needs to place a scoped entry.
local function resolve_deps()
  return {
    -- Fails closed: with no fs_realpath to ask (busted's vim stub) nothing
    -- resolves, so every scoped entry is elsewhere and plain ones still apply.
    realpath = function(p)
      local uv = vim.uv
      if not (uv and uv.fs_realpath) then
        return nil
      end
      return uv.fs_realpath(p)
    end,
    home = os.getenv("HOME"),
  }
end

---The record's test-command fields, resolved against the project dir being
---served at the moment of writing (nil before :CodriverStart, so every scoped
---entry is elsewhere). Resolved here rather than frozen into `last`: the
---set_serving() republish on start must see the project it is about to serve.
---@param record table
---@return string[]|nil here
---@return string[]|nil elsewhere
---@return string|nil file
local function test_command_fields(record)
  if not scoped then
    return record.test_commands, record.test_commands_elsewhere, record.test_commands_file
  end
  local resolved = test_commands.resolve(scoped.entries, serving, resolve_deps())
  return resolved.here, resolved.elsewhere, scoped.file
end

-- bash_allow lists whose entries may be scoped, and the key each scoped entry
-- names its value under (locked: bash_allow_scope).
local SCOPED_BASH_ALLOW = { heads = "head", git_subcommands = "subcommand" }

---bash_allow as the hook reads it: each scoped `{ head|subcommand, projects }`
---entry resolved against the project being served at the moment of writing,
---so the published lists are flat strings that apply here. bash.lua, the hook
---and the prompt context therefore never see a scoped entry, and an entry
---pinned to another project — or any scoped one before :CodriverStart — is
---simply absent. Resolved on every write, the role-flip republish included,
---through the same resolver as the test-commands file.
---@param bash_allow table|nil
---@return table|nil
local function bash_allow_field(bash_allow)
  if type(bash_allow) ~= "table" then
    return bash_allow
  end
  local out = {}
  for key, value in pairs(bash_allow) do
    out[key] = value
  end
  for key, name_key in pairs(SCOPED_BASH_ALLOW) do
    local list = bash_allow[key]
    if type(list) == "table" then
      local entries = {}
      for _, entry in ipairs(list) do
        if type(entry) == "table" then
          entries[#entries + 1] = { command = entry[name_key], projects = entry.projects }
        else
          entries[#entries + 1] = entry
        end
      end
      out[key] = test_commands.resolve(entries, serving, resolve_deps()).here
    end
  end
  return out
end

---The directory every codriver Neovim publishes its record into, and the one
---the hook scans. Built from $XDG_STATE_HOME (or ~/.local/state) rather than
---stdpath("state"), which carries NVIM_APPNAME: a codriver Neovim run under
---any NVIM_APPNAME must land where a hook running without one looks (c-10).
---A relative $XDG_STATE_HOME is ignored, as the XDG spec requires — honouring
---it would put the record wherever the process happens to stand, possibly
---inside the working tree.
---
---Read through os.getenv rather than vim.env: inside Neovim a `vim.env.X = …`
---assignment reaches the process environment os.getenv reads, and outside it
---(busted's bare LuaJIT) os.getenv is the only one there is.
---@return string
function M.dir()
  local base = os.getenv("XDG_STATE_HOME")
  if type(base) ~= "string" or base:sub(1, 1) ~= "/" then
    base = (os.getenv("HOME") or vim.uv.os_homedir()) .. "/.local/state"
  end
  return base .. "/codriver"
end

function M.path()
  return ("%s/%d.json"):format(M.dir(), vim.uv.os_getpid())
end

local function write(record)
  local target = M.path()
  vim.fn.mkdir(vim.fn.fnamemodify(target, ":h"), "p", tonumber("700", 8))

  local tmp = target .. ".tmp"
  local here, elsewhere, file = test_command_fields(record)
  vim.fn.writefile({
    vim.json.encode({
      schema = SCHEMA,
      pid = vim.uv.os_getpid(),
      role = record.role,
      test_command = record.test_command,
      test_commands = here,
      test_commands_elsewhere = elsewhere,
      test_commands_file = file,
      bash_allow = bash_allow_field(record.bash_allow),
      write_allow = record.write_allow,
      review_on_save = record.review_on_save,
      address = record.address,
      project_dir = serving,
    }),
  }, tmp)

  assert(vim.uv.fs_rename(tmp, target))
end

function M.publish(record)
  local copy = {}
  for _, field in ipairs(FIELDS) do
    copy[field] = record[field]
  end
  last = copy
  write(copy)
end

---Record the project directory this Neovim's codriver session serves (nil when
---it stops serving) and republish the last record with it, so the on-disk
---record never carries a project_dir from a session that is not running.
---@param dir string|nil
function M.set_serving(dir)
  serving = dir
  if last then
    write(last)
  end
end

---Hand over the test-commands file's loaded entries (codriver.test_commands
---load() output, opts.test_command merged in) and the path they came from.
---Every write from here on resolves them against the project being served,
---and the last record is republished now so a reload takes effect at once.
---@param entries table[]
---@param file string|nil
function M.set_test_commands(entries, file)
  scoped = { entries = entries or {}, file = file }
  if last then
    write(last)
  end
end

---The project directory set_serving() last armed, or nil while no session is
---serving.
---@return string|nil
function M.serving()
  return serving
end

function M.read(path)
  if vim.fn.filereadable(path) ~= 1 then
    return nil, "missing"
  end

  local ok, decoded = pcall(vim.json.decode, table.concat(vim.fn.readfile(path), "\n"))
  if not ok or type(decoded) ~= "table" then
    return nil, "corrupt"
  end

  for _, field in ipairs(NULLABLE) do
    if decoded[field] == vim.NIL then
      decoded[field] = nil
    end
  end
  return decoded
end

---Every `<pid>.json` record in dir(), live or not, each as
---`{ path, pid_from_name, record|nil, err|nil }`. Anything else in the
---directory (a `<pid>.json.tmp` mid-publish, `notes.json`) is skipped, and a
---record that cannot be read or parsed comes back with `record = nil` beside
---the valid ones rather than raising. Liveness is the caller's question.
---
---Only a missing directory is an empty list: no codriver Neovim has ever
---published here. Any other failure to list it (permission denied, not a
---directory) raises, so the caller decides what an unscannable state dir means
---rather than mistaking it for "no sessions".
---@return table[]
function M.scan()
  local dir = M.dir()
  local handle, err, code = vim.uv.fs_scandir(dir)
  if not handle then
    if code == "ENOENT" then
      return {}
    end
    error(("codriver: cannot scan %s: %s"):format(dir, tostring(err)))
  end

  local entries = {}
  while true do
    local name = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end

    local pid = name:match("^(%d+)%.json$")
    if pid then
      local path = dir .. "/" .. name
      local ok, record, err = pcall(M.read, path)
      -- The directory listing just named this file, so "missing" from read()
      -- means it exists but cannot be read (mode 000, say), or was removed
      -- in between — either way, not a record anyone can match.
      if not ok or err == "missing" then
        record, err = nil, "unreadable"
      end
      entries[#entries + 1] = { path = path, pid_from_name = tonumber(pid), record = record, err = err }
    end
  end
  return entries
end

---@param env table|nil carries CODRIVER_STATE_FILE
---@param deps table|nil `connectable(address) -> boolean`: when given, a record
---whose address refuses a connection is no session, so a crashed Neovim whose
---pid has been reused cannot keep a linked session alive (c-9). A record with
---no address (written before addresses were published) skips the check.
function M.probe(env, deps)
  local path = env and env.CODRIVER_STATE_FILE
  if type(path) ~= "string" or path == "" then
    return { live = false }
  end

  local pid = tonumber(vim.fn.fnamemodify(path, ":t:r"))
  if not pid or not vim.uv.kill(pid, 0) then
    return { live = false }
  end

  local record = M.read(path)
  if not record or record.schema ~= SCHEMA or record.pid ~= pid then
    return { live = true }
  end

  local connectable = deps and deps.connectable
  if connectable and type(record.address) == "string" and record.address ~= "" then
    if not connectable(record.address) then
      return { live = false }
    end
  end

  return {
    live = true,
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

function M.clear()
  serving = nil
  vim.fn.delete(M.path())
end

return M
