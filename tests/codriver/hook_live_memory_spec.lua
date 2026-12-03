require("tests.busted_setup")

local dkjson = require("dkjson")
local live = require("codriver.hook.live")

-- live.memory_dir is the filesystem wiring around codriver.hook.memory_dir:
-- the platform from vim.uv.os_uname().sysname, settings read through io.open,
-- a fail-closed pcall around it all. hook_memory_dir_spec proves the
-- precedence with fake deps; this spec runs live's own wiring and fakes only
-- the OS edge — uname, io.open and fs_stat — so nothing under the real
-- /Library or /etc is ever read.

local DARWIN = "/Library/Application Support/ClaudeCode/managed-settings.json"
local LINUX = "/etc/claude-code/managed-settings.json"
local USER = "/cfg/settings.json"

local ENOENT, EACCES = 2, 13

local function json(t)
  return dkjson.encode(t)
end

local real_open = io.open
local saved_uv, saved_json

---Fake the OS edge for one case.
---@param world { sysname: string, files: table<string,string>?, denied: table<string,true>? }
---@return { opened: string[] }
local function os_edge(world)
  local seen = { opened = {} }
  local files = world.files or {}
  local denied = world.denied or {}

  _G.vim.uv = {
    os_uname = function()
      return { sysname = world.sysname }
    end,
    fs_stat = function(path)
      return nil, "ENOENT: no such file or directory: " .. path, "ENOENT"
    end,
  }
  _G.vim.json = {
    decode = function(text)
      local value, _, err = dkjson.decode(text)
      if err then
        error(err)
      end
      return value
    end,
  }

  io.open = function(path) -- luacheck: ignore 122
    table.insert(seen.opened, path)
    if denied[path] then
      return nil, path .. ": Permission denied", EACCES
    end
    local content = files[path]
    if content == nil then
      return nil, path .. ": No such file or directory", ENOENT
    end
    return {
      read = function(_, fmt)
        assert.are.equal("*a", fmt)
        return content
      end,
      close = function() end,
    }
  end

  return seen
end

local function contains(list, value)
  for _, v in ipairs(list) do
    if v == value then
      return true
    end
  end
  return false
end

-- CLAUDE_CONFIG_DIR is passed explicitly, so the developer's own environment
-- never picks the user settings path.
local ENV = { HOME = "/home/me", CLAUDE_CONFIG_DIR = "/cfg" }
local CTX = { project_root = "/w/proj" }

describe("codriver.hook.live memory_dir wiring (c-8)", function()
  before_each(function()
    _G.reset_vim_stub()
    saved_uv, saved_json = _G.vim.uv, _G.vim.json
  end)

  after_each(function()
    io.open = real_open -- luacheck: ignore 122
    _G.vim.uv, _G.vim.json = saved_uv, saved_json
  end)

  it("lowers Darwin to the darwin managed path, which outranks the user setting", function()
    local seen = os_edge({
      sysname = "Darwin",
      files = {
        [DARWIN] = json({ autoMemoryDirectory = "/m/mem" }),
        [USER] = json({ autoMemoryDirectory = "/u/mem" }),
      },
    })
    assert.are.equal("/m/mem", live.memory_dir(CTX, ENV))
    assert.is_true(contains(seen.opened, DARWIN))
  end)

  it("reads the linux managed path on Linux, never the darwin one", function()
    local seen = os_edge({
      sysname = "Linux",
      files = {
        [DARWIN] = json({ autoMemoryDirectory = "/wrong/mem" }),
        [LINUX] = json({ autoMemoryDirectory = "/m/mem" }),
        [USER] = json({ autoMemoryDirectory = "/u/mem" }),
      },
    })
    assert.are.equal("/m/mem", live.memory_dir(CTX, ENV))
    assert.is_true(contains(seen.opened, LINUX))
    assert.is_false(contains(seen.opened, DARWIN))
  end)

  it("falls through to the user setting on a platform with no managed path", function()
    local seen = os_edge({
      sysname = "FreeBSD",
      files = {
        [DARWIN] = json({ autoMemoryDirectory = "/wrong/mem" }),
        [LINUX] = json({ autoMemoryDirectory = "/wrong/mem" }),
        [USER] = json({ autoMemoryDirectory = "/u/mem" }),
      },
    })
    assert.are.equal("/u/mem", live.memory_dir(CTX, ENV))
    assert.is_false(contains(seen.opened, DARWIN))
    assert.is_false(contains(seen.opened, LINUX))
  end)

  it("falls through to the user setting when the managed file does not exist (ENOENT)", function()
    local seen = os_edge({
      sysname = "Linux",
      files = { [USER] = json({ autoMemoryDirectory = "/u/mem" }) },
    })
    assert.are.equal("/u/mem", live.memory_dir(CTX, ENV))
    assert.is_true(contains(seen.opened, LINUX))
  end)

  it("fails closed when the managed file exists but cannot be opened (EACCES)", function()
    os_edge({
      sysname = "Linux",
      files = { [USER] = json({ autoMemoryDirectory = "/u/mem" }) },
      denied = { [LINUX] = true },
    })
    assert.are.equal(false, live.memory_dir(CTX, ENV))
  end)
end)
