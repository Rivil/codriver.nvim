require("tests.busted_setup")

local MODULE = "codriver.hook.state"
local state

-- hook.state's filesystem/process boundary (vim.fn.stdpath/mkdir/writefile/
-- filereadable/readfile/delete/fnamemodify, vim.uv.os_getpid/fs_rename/kill,
-- vim.json.encode/decode) is faked locally per-spec, the same way
-- ownership_spec.lua fakes it for codriver.ownership — see that file's note
-- on why busted_setup.lua's shared stub stays deliberately minimal. This is
-- the first busted-level spec for hook.state: everything else lives in
-- tests/nvim/hook_state_check.lua against the real filesystem/pid contract.
--
-- vim.json here is not a real JSON codec, just enough of one (string/number
-- scalars, flat string arrays, one level of nesting for bash_allow) to prove
-- a real publish()/read() round-trip without pulling in a JSON library.

local STATE_ROOT = "/tmp/hook-state-spec"
local PID = 4242
local HOME = "/home/hook-state-spec"
local real_getenv = os.getenv

local function encode_string(s)
  return '"' .. s:gsub('"', '\\"') .. '"'
end

local function encode_string_array(arr)
  local parts = {}
  for _, item in ipairs(arr) do
    table.insert(parts, encode_string(item))
  end
  return "[" .. table.concat(parts, ",") .. "]"
end

local function encode(record)
  local parts = { ('"schema":%d'):format(record.schema), ('"pid":%d'):format(record.pid) }
  if record.role then
    table.insert(parts, ('"role":%s'):format(encode_string(record.role)))
  end
  if record.test_command then
    table.insert(parts, ('"test_command":%s'):format(encode_string(record.test_command)))
  end
  if record.test_commands then
    table.insert(parts, ('"test_commands":%s'):format(encode_string_array(record.test_commands)))
  end
  if record.test_commands_elsewhere then
    table.insert(parts, ('"test_commands_elsewhere":%s'):format(encode_string_array(record.test_commands_elsewhere)))
  end
  if record.test_commands_file then
    table.insert(parts, ('"test_commands_file":%s'):format(encode_string(record.test_commands_file)))
  end
  if record.bash_allow then
    local inner = {}
    if record.bash_allow.heads then
      table.insert(inner, ('"heads":%s'):format(encode_string_array(record.bash_allow.heads)))
    end
    if record.bash_allow.git_subcommands then
      table.insert(inner, ('"git_subcommands":%s'):format(encode_string_array(record.bash_allow.git_subcommands)))
    end
    table.insert(parts, ('"bash_allow":{%s}'):format(table.concat(inner, ",")))
  end
  if record.write_allow then
    table.insert(parts, ('"write_allow":%s'):format(encode_string_array(record.write_allow)))
  end
  if record.review_on_save ~= nil then
    table.insert(parts, ('"review_on_save":%s'):format(tostring(record.review_on_save)))
  end
  if record.address then
    table.insert(parts, ('"address":%s'):format(encode_string(record.address)))
  end
  if record.project_dir then
    table.insert(parts, ('"project_dir":%s'):format(encode_string(record.project_dir)))
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function decode_string_array(text)
  local arr = {}
  for item in text:gmatch('"([^"]*)"') do
    table.insert(arr, item)
  end
  return arr
end

local function decode(text)
  local record = {}
  record.schema = tonumber(text:match('"schema":(%d+)'))
  record.pid = tonumber(text:match('"pid":(%d+)'))
  record.role = text:match('"role":"([^"]*)"')
  record.test_command = text:match('"test_command":"([^"]*)"')
  record.test_commands_file = text:match('"test_commands_file":"([^"]*)"')
  for _, field in ipairs({ "test_commands", "test_commands_elsewhere" }) do
    local block = text:match('"' .. field .. '":(%[[^%]]*%])')
    if block then
      record[field] = decode_string_array(block)
    end
  end
  record.address = text:match('"address":"([^"]*)"')
  record.project_dir = text:match('"project_dir":"([^"]*)"')

  local bash_block = text:match('"bash_allow":{(.-)}')
  if bash_block then
    record.bash_allow = {}
    local heads_block = bash_block:match('"heads":(%[[^%]]*%])')
    if heads_block then
      record.bash_allow.heads = decode_string_array(heads_block)
    end
    local git_block = bash_block:match('"git_subcommands":(%[[^%]]*%])')
    if git_block then
      record.bash_allow.git_subcommands = decode_string_array(git_block)
    end
  end

  local write_block = text:match('"write_allow":(%[[^%]]*%])')
  if write_block then
    record.write_allow = decode_string_array(write_block)
  end

  local review_on_save = text:match('"review_on_save":(%a+)')
  if review_on_save then
    record.review_on_save = review_on_save == "true"
  end

  return record
end

---An in-memory stand-in for the state file on disk, keyed by path. Returned
---so a test can plant or inspect a path directly, the same way ownership_spec
---reaches into its own fake store.
local function set_fs()
  local files = {}

  -- dir() reads the environment through os.getenv, so the fake environment is
  -- served from there; vim.env is the same table, for the tests to write to.
  local env = { HOME = HOME }
  _G.vim.env = env
  os.getenv = function(name) -- luacheck: ignore 122
    return env[name]
  end
  _G.vim.fn = {
    -- Carries NVIM_APPNAME the way the real stdpath("state") does, so a
    -- regression from M.dir() back to stdpath shows up as a moved path.
    stdpath = function()
      return STATE_ROOT .. "/" .. (_G.vim.env.NVIM_APPNAME or "nvim")
    end,
    mkdir = function()
      return 1
    end,
    fnamemodify = function(path, modifier)
      if modifier == ":h" then
        return path:match("^(.*)/[^/]+$") or path
      elseif modifier == ":t:r" then
        local tail = path:match("([^/]+)$") or path
        return (tail:gsub("%.[^.]*$", ""))
      end
      return path
    end,
    writefile = function(lines, path)
      files[path] = lines[1]
    end,
    filereadable = function(path)
      return files[path] and 1 or 0
    end,
    readfile = function(path)
      return { files[path] }
    end,
    delete = function(path)
      files[path] = nil
      return 0
    end,
  }
  _G.vim.uv = {
    os_getpid = function()
      return PID
    end,
    fs_rename = function(from, to)
      files[to] = files[from]
      files[from] = nil
      return true
    end,
    kill = function(pid)
      return pid == PID
    end,
  }
  _G.vim.json = { encode = encode, decode = decode }

  return files
end

describe("codriver.hook.state", function()
  local files

  before_each(function()
    _G.reset_vim_stub()
    files = set_fs()
    -- A fresh module per test: set_serving()'s dir and the last published
    -- record are module state, and must not leak from one case into the next.
    package.loaded[MODULE] = nil
    state = require(MODULE)
  end)

  after_each(function()
    _G.vim.NIL = nil
    _G.vim.env = nil
    os.getenv = real_getenv -- luacheck: ignore 122
    _G.vim.fn = nil
    _G.vim.uv = nil
    _G.vim.json = nil
  end)

  it("round-trips a write_allow value through publish/read unchanged, the same as bash_allow", function()
    state.publish({
      role = "navigator",
      bash_allow = { heads = { "gh" }, git_subcommands = { "stash" } },
      write_allow = { "notes", "scratch/logs" },
    })

    local record = state.read(state.path())

    assert.are.same({ heads = { "gh" }, git_subcommands = { "stash" } }, record.bash_allow)
    assert.are.same({ "notes", "scratch/logs" }, record.write_allow)
  end)

  it("includes write_allow in probe()'s live-session table, exactly as it already includes bash_allow", function()
    state.publish({ role = "navigator", write_allow = { "notes" } })

    local live = state.probe({ CODRIVER_STATE_FILE = state.path() })

    assert.is_true(live.live)
    assert.are.same({ "notes" }, live.write_allow)
  end)

  it("round-trips review_on_save through publish/read/probe", function()
    state.publish({ role = "navigator", review_on_save = true })

    local record = state.read(state.path())
    assert.is_true(record.review_on_save)

    local live = state.probe({ CODRIVER_STATE_FILE = state.path() })
    assert.is_true(live.review_on_save)
  end)

  it("normalizes an absent review_on_save to nil, the same as bash_allow/write_allow", function()
    state.publish({ role = "navigator" })

    local record = state.read(state.path())

    assert.is_nil(record.review_on_save)
  end)

  it("leaves an unrelated file on disk untouched by state.clear()", function()
    state.publish({ role = "navigator", write_allow = { "notes" } })
    files["/some/allowed/path.md"] = "hello"

    state.clear()

    assert.is_nil(files[state.path()], "the state file itself must be removed")
    assert.are.equal("hello", files["/some/allowed/path.md"], "clear() must not touch any other file")
  end)

  describe("the NVIM_APPNAME-independent directory (c-10)", function()
    it("is $XDG_STATE_HOME/codriver whatever NVIM_APPNAME says", function()
      _G.vim.env.XDG_STATE_HOME = "/xdg/state"
      local unset = state.path()

      _G.vim.env.NVIM_APPNAME = "foo"
      local foo = state.path()

      assert.are.equal("/xdg/state/codriver/4242.json", unset)
      assert.are.equal(unset, foo, 'path() moved with NVIM_APPNAME — it is built from stdpath("state") again')
      assert.are.equal("/xdg/state/codriver", state.dir())
    end)

    it("falls back to ~/.local/state when $XDG_STATE_HOME is unset, empty or relative", function()
      for _, value in ipairs({ false, "", "relative/state" }) do
        _G.vim.env.XDG_STATE_HOME = value or nil
        assert.are.equal(HOME .. "/.local/state/codriver", state.dir(), vim.inspect(value))
      end
    end)
  end)

  describe("address and project_dir", function()
    it("round-trips address and the serving project_dir through publish/read", function()
      state.set_serving("/code/app")
      state.publish({ role = "navigator", address = "/tmp/nvim.sock" })

      local record = state.read(state.path())

      assert.are.equal("/tmp/nvim.sock", record.address)
      assert.are.equal("/code/app", record.project_dir)
    end)

    it("writes no project_dir while nothing is serving, and reads it back as nil rather than vim.NIL", function()
      state.publish({ role = "navigator", address = "/tmp/nvim.sock" })

      local record = state.read(state.path())

      assert.is_nil(record.project_dir)
      assert.are.equal("/tmp/nvim.sock", record.address)
    end)

    it("normalises an explicit null address/project_dir to nil", function()
      local null = setmetatable({}, { __name = "vim.NIL" })
      _G.vim.NIL = null
      _G.vim.json.decode = function()
        return { schema = 1, pid = PID, role = "navigator", address = null, project_dir = null }
      end
      files[state.path()] = "{}"

      local record = state.read(state.path())

      assert.is_nil(record.address)
      assert.is_nil(record.project_dir)
    end)

    it("keeps project_dir on a later role-only publish — the handover republish must not disarm the guard", function()
      state.publish({ role = "navigator", address = "/tmp/nvim.sock" })
      state.set_serving("/code/app")

      state.publish({ role = "driver" })

      local record = state.read(state.path())
      assert.are.equal("driver", record.role)
      assert.are.equal("/code/app", record.project_dir)
    end)

    it("clear() resets serving: the next publish() writes no project_dir", function()
      state.set_serving("/code/app")
      state.publish({ role = "navigator" })

      state.clear()
      state.publish({ role = "navigator" })

      assert.is_nil(state.read(state.path()).project_dir)
    end)

    it("set_serving() republishes the last full record with project_dir added", function()
      state.publish({
        role = "navigator",
        test_command = "mise run test",
        bash_allow = { heads = { "gh" } },
        write_allow = { "notes" },
        address = "/tmp/nvim.sock",
      })

      state.set_serving("/code/app")

      local record = state.read(state.path())
      assert.are.equal("navigator", record.role)
      assert.are.equal("mise run test", record.test_command)
      assert.are.same({ heads = { "gh" } }, record.bash_allow)
      assert.are.same({ "notes" }, record.write_allow)
      assert.are.equal("/tmp/nvim.sock", record.address)
      assert.are.equal("/code/app", record.project_dir)
    end)

    it("set_serving() before any publish() writes nothing", function()
      state.set_serving("/code/app")

      assert.is_nil(files[state.path()])
    end)

    it("set_serving(nil) republishes without project_dir", function()
      state.publish({ role = "navigator" })
      state.set_serving("/code/app")

      state.set_serving(nil)

      assert.is_nil(state.read(state.path()).project_dir)
      assert.are.equal("navigator", state.read(state.path()).role)
    end)
  end)

  describe("scoped test commands (c-10)", function()
    it("publish() then probe() returns test_commands, test_commands_elsewhere and test_commands_file", function()
      state.publish({
        role = "navigator",
        test_commands = { "a" },
        test_commands_elsewhere = { "b" },
        test_commands_file = "/x",
      })

      local live = state.probe({ CODRIVER_STATE_FILE = state.path() })

      assert.is_true(live.live)
      assert.are.same({ "a" }, live.test_commands)
      assert.are.same({ "b" }, live.test_commands_elsewhere)
      assert.are.equal("/x", live.test_commands_file)
    end)

    it("keeps them beside test_command, which still round-trips unchanged", function()
      state.publish({
        role = "navigator",
        test_command = "mise run test",
        test_commands = { "a" },
        test_commands_elsewhere = { "b" },
        test_commands_file = "/x",
      })

      local live = state.probe({ CODRIVER_STATE_FILE = state.path() })

      assert.are.equal("mise run test", live.test_command)
      assert.are.same({ "a" }, live.test_commands)
    end)

    it("set_serving() republishes them with the rest of the last record", function()
      state.publish({
        role = "navigator",
        test_commands = { "a" },
        test_commands_elsewhere = { "b" },
        test_commands_file = "/x",
      })

      state.set_serving("/code/app")

      local record = state.read(state.path())
      assert.are.same({ "a" }, record.test_commands)
      assert.are.same({ "b" }, record.test_commands_elsewhere)
      assert.are.equal("/x", record.test_commands_file)
      assert.are.equal("/code/app", record.project_dir)
    end)

    it("reads a record carrying them as JSON null back with them nil, through read() and probe()", function()
      local null = setmetatable({}, { __name = "vim.NIL" })
      _G.vim.NIL = null
      _G.vim.json.decode = function()
        return {
          schema = 1,
          pid = PID,
          role = "navigator",
          test_commands = null,
          test_commands_elsewhere = null,
          test_commands_file = null,
        }
      end
      files[state.path()] = "{}"

      local record = state.read(state.path())
      assert.is_nil(record.test_commands)
      assert.is_nil(record.test_commands_elsewhere)
      assert.is_nil(record.test_commands_file)

      local live = state.probe({ CODRIVER_STATE_FILE = state.path() })
      assert.is_true(live.live)
      assert.is_nil(live.test_commands)
      assert.is_nil(live.test_commands_elsewhere)
      assert.is_nil(live.test_commands_file)
    end)
  end)

  describe("scoped bash_allow (c-9)", function()
    local P, Q = "/w/a", "/w/q"
    -- What fs_realpath reports: /w/link is a symlink to P, and /w/ab shares
    -- P's prefix without being inside it.
    local REAL = {
      [P] = P,
      [P .. "/sub"] = P .. "/sub",
      ["/w/link"] = P,
      ["/w/ab"] = "/w/ab",
      [Q] = Q,
    }

    before_each(function()
      _G.vim.uv.fs_realpath = function(p)
        return REAL[p]
      end
    end)

    local function heads_after_serving(dir, bash_allow)
      state.set_serving(dir)
      state.publish({ role = "navigator", bash_allow = bash_allow })
      return state.read(state.path()).bash_allow
    end

    local HEADS = {
      heads = {
        "rg",
        { head = "make", projects = { P } },
        { head = "cargo", projects = { Q } },
      },
    }

    it("publishes only the heads that apply in the served project, as plain strings", function()
      assert.are.same({ "rg", "make" }, heads_after_serving(P, HEADS).heads)
    end)

    it("publishes only unscoped heads while nothing is served", function()
      assert.are.same({ "rg" }, heads_after_serving(nil, HEADS).heads)
    end)

    it("matches on a path-segment boundary: /w/ab is not inside /w/a", function()
      assert.are.same({ "rg" }, heads_after_serving("/w/ab", HEADS).heads)
    end)

    it("includes a scoped head through a symlink to its project, and in a subdirectory of it", function()
      assert.are.same({ "rg", "make" }, heads_after_serving("/w/link", HEADS).heads)
      assert.are.same({ "rg", "make" }, heads_after_serving(P .. "/sub", HEADS).heads)
    end)

    it("resolves git_subcommands the same way, by `subcommand`", function()
      local allow = {
        git_subcommands = {
          "fetch",
          { subcommand = "push", projects = { P } },
          { subcommand = "rebase", projects = { Q } },
        },
      }
      assert.are.same({ "fetch", "push" }, heads_after_serving(P, allow).git_subcommands)
      assert.are.same({ "fetch", "rebase" }, heads_after_serving(Q, allow).git_subcommands)
      assert.are.same({ "fetch" }, heads_after_serving(nil, allow).git_subcommands)
    end)

    it("keeps the resolution on a role-flip republish and on set_serving's republish", function()
      state.publish({ role = "navigator", bash_allow = HEADS })
      state.set_serving(P)
      assert.are.same({ "rg", "make" }, state.read(state.path()).bash_allow.heads)

      -- What init's role.on_change does: republish with the raw config again.
      state.publish({ role = "driver", bash_allow = HEADS })
      local record = state.read(state.path())
      assert.are.equal("driver", record.role)
      assert.are.same({ "rg", "make" }, record.bash_allow.heads)

      local live = state.probe({ CODRIVER_STATE_FILE = state.path() })
      assert.are.same({ "rg", "make" }, live.bash_allow.heads)
    end)

    it("leaves a plain-string bash_allow exactly as it was", function()
      local plain = { heads = { "rg", "fd" }, git_subcommands = { "fetch" } }
      local published = heads_after_serving(nil, plain)
      assert.are.same(plain, published)
    end)
  end)

  describe("serving()", function()
    it("is nil before any set_serving()", function()
      assert.is_nil(state.serving())
    end)

    it("returns the dir after set_serving(dir) and nil after clear()", function()
      state.set_serving("/code/app")
      assert.are.equal("/code/app", state.serving())

      state.clear()
      assert.is_nil(state.serving())
    end)

    it("returns nil after set_serving(nil)", function()
      state.set_serving("/code/app")
      state.set_serving(nil)
      assert.is_nil(state.serving())
    end)
  end)

  describe("probe()", function()
    it("still reports a schema-1 record with no address/project_dir live with its role", function()
      files[state.path()] = '{"schema":1,"pid":4242,"role":"navigator"}'
      local calls = 0

      local live = state.probe({ CODRIVER_STATE_FILE = state.path() }, {
        connectable = function()
          calls = calls + 1
          return false
        end,
      })

      assert.is_true(live.live)
      assert.are.equal("navigator", live.role)
      assert.are.equal(0, calls, "a record with no address has nothing to connect to")
    end)

    it("reports live=false for a live-pid record whose address refuses a connection (c-9)", function()
      state.publish({ role = "navigator", address = "/tmp/dead.sock" })
      local asked

      local live = state.probe({ CODRIVER_STATE_FILE = state.path() }, {
        connectable = function(address)
          asked = address
          return false
        end,
      })

      assert.is_false(live.live)
      assert.are.equal("/tmp/dead.sock", asked)
    end)

    it("reports live with the role, address and project_dir when the address accepts", function()
      state.set_serving("/code/app")
      state.publish({ role = "navigator", address = "/tmp/live.sock" })

      local live = state.probe({ CODRIVER_STATE_FILE = state.path() }, {
        connectable = function()
          return true
        end,
      })

      assert.is_true(live.live)
      assert.are.equal("navigator", live.role)
      assert.are.equal("/tmp/live.sock", live.address)
      assert.are.equal("/code/app", live.project_dir)
    end)

    it("with no connect check given, does not judge the address at all — the linked path is unchanged", function()
      state.publish({ role = "navigator", address = "/tmp/dead.sock" })

      local live = state.probe({ CODRIVER_STATE_FILE = state.path() })

      assert.is_true(live.live)
      assert.are.equal("navigator", live.role)
    end)
  end)
end)
