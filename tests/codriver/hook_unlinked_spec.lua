require("tests.busted_setup")

local unlinked = require("codriver.hook.unlinked")

-- codriver.hook.unlinked is pure: realpath, pid liveness and address
-- connectability are all injected, so every case here is a table in, a table
-- out. Entries are shaped exactly as codriver.hook.state.scan() returns them.

---realpath that resolves nothing: every path is taken as already real.
local function identity()
  return nil
end

---realpath that maps /tmp to /private/tmp, as macOS does.
local function macos_tmp(path)
  if path == "/tmp" then
    return "/private/tmp"
  end
  return nil
end

local function always(value)
  return function()
    return value
  end
end

local function deps(overrides)
  local d = { realpath = identity, pid_alive = always(true), connectable = always(true) }
  for k, v in pairs(overrides or {}) do
    d[k] = v
  end
  return d
end

local function entry(pid, fields)
  local record = { schema = 1, pid = pid, role = "navigator", address = "/tmp/nvim." .. pid, project_dir = "/code/app" }
  for k, v in pairs(fields or {}) do
    if v == false then
      record[k] = nil
    else
      record[k] = v
    end
  end
  return { path = "/state/codriver/" .. pid .. ".json", pid_from_name = pid, record = record }
end

local function pids(sessions)
  local out = {}
  for _, s in ipairs(sessions) do
    table.insert(out, s.pid)
  end
  table.sort(out)
  return out
end

describe("codriver.hook.unlinked", function()
  describe("contains (c-7)", function()
    it("matches only on a path-segment boundary", function()
      assert.is_false(unlinked.contains("/code/app", "/code/app-old", identity))
      assert.is_true(unlinked.contains("/code/app", "/code/app/sub", identity))
      assert.is_true(unlinked.contains("/code/app", "/code/app", identity))
      assert.is_false(unlinked.contains("/code/app/sub", "/code/app", identity))
    end)

    it("treats / as containing everything — a bare prefix .. '/' check would build '//'", function()
      assert.is_true(unlinked.contains("/", "/anything", identity))
      assert.is_true(unlinked.contains("/", "/", identity))
    end)

    it("ignores a trailing slash on either side", function()
      assert.is_true(unlinked.contains("/code/app/", "/code/app/sub", identity))
      assert.is_true(unlinked.contains("/code/app", "/code/app/sub/", identity))
      assert.is_true(unlinked.contains("/code/app/", "/code/app/", identity))
      assert.is_false(unlinked.contains("/code/app/", "/code/app-old/", identity))
    end)

    it("resolves symlinks on both sides: /tmp/x matches /private/tmp/x", function()
      assert.is_true(unlinked.contains("/private/tmp/x", "/tmp/x/y", macos_tmp))
      assert.is_true(unlinked.contains("/tmp/x", "/private/tmp/x/y", macos_tmp))
    end)

    it("leaves a dangling symlink on either side unmatched", function()
      local dangling = function(path)
        if path == "/code/gone" then
          return false
        end
        return nil
      end
      assert.is_false(unlinked.contains("/code/gone", "/code/gone/sub", dangling))
      assert.is_false(unlinked.contains("/code", "/code/gone/sub", dangling))
    end)

    it("refuses relative and non-string paths", function()
      assert.is_false(unlinked.contains("code/app", "/code/app", identity))
      assert.is_false(unlinked.contains("/code/app", "code/app", identity))
      assert.is_false(unlinked.contains(nil, "/code/app", identity))
    end)
  end)

  describe("match", function()
    it("returns a live, containing record as a probe-shaped session", function()
      local sessions = unlinked.match({
        entry(10, { test_command = "mise run test", write_allow = { "notes" }, bash_allow = { heads = { "gh" } } }),
      }, "/code/app/sub", deps())

      assert.are.equal(1, #sessions)
      local s = sessions[1]
      assert.is_true(s.live)
      assert.are.equal(10, s.pid)
      assert.are.equal("navigator", s.role)
      assert.are.equal("mise run test", s.test_command)
      assert.are.same({ "notes" }, s.write_allow)
      assert.are.same({ heads = { "gh" } }, s.bash_allow)
      assert.are.equal("/tmp/nvim.10", s.address)
      assert.are.equal("/code/app", s.project_dir)
    end)

    it("carries the record's scoped test commands onto the session, as a linked probe() does (c-10)", function()
      local sessions = unlinked.match({
        entry(11, {
          test_command = "mise run test",
          test_commands = { "mise run test", "make check" },
          test_commands_elsewhere = { "cargo test" },
          test_commands_file = "/home/u/.config/codriver/test_commands.lua",
        }),
      }, "/code/app/sub", deps())

      assert.are.equal(1, #sessions)
      local s = sessions[1]
      assert.are.equal("mise run test", s.test_command)
      assert.are.same({ "mise run test", "make check" }, s.test_commands)
      assert.are.same({ "cargo test" }, s.test_commands_elsewhere)
      assert.are.equal("/home/u/.config/codriver/test_commands.lua", s.test_commands_file)
    end)

    it("leaves the scoped test command fields nil on a session whose record carries none", function()
      local sessions = unlinked.match({ entry(12) }, "/code/app", deps())

      assert.are.equal(1, #sessions)
      assert.is_nil(sessions[1].test_commands)
      assert.is_nil(sessions[1].test_commands_elsewhere)
      assert.is_nil(sessions[1].test_commands_file)
    end)

    it("leaves a record whose project_dir realpath is dangling unmatched", function()
      local dangling = function(path)
        if path == "/code/app" then
          return false
        end
        return nil
      end
      assert.are.same({}, unlinked.match({ entry(10) }, "/elsewhere", deps({ realpath = dangling })))
      assert.are.same({}, unlinked.match({ entry(10) }, "/code/app/sub", deps({ realpath = dangling })))
    end)

    it("never matches an unusable record (c-8)", function()
      local bad = {
        { path = "/state/codriver/20.json", pid_from_name = 20, record = nil, err = "corrupt" },
        entry(21, { project_dir = false }),
        entry(22, { project_dir = "" }),
        entry(23, { project_dir = 42 }),
        entry(24, { address = false }),
        entry(25, { schema = 2 }),
        entry(26, { pid = 999 }),
        entry(27, { address = "" }),
        entry(28, { project_dir = "relative/dir" }),
      }
      local asked = 0
      local sessions = unlinked.match(
        bad,
        "/code/app",
        deps({
          connectable = function()
            asked = asked + 1
            return true
          end,
        })
      )

      assert.are.same({}, sessions)
      assert.are.equal(0, asked, "an unusable record must not reach the connect check")
    end)

    it("excludes a live pid whose address refuses a connection (c-9)", function()
      local sessions = unlinked.match({ entry(30) }, "/code/app", deps({ connectable = always(false) }))
      assert.are.same({}, sessions)
    end)

    it("excludes a dead pid without ever calling connectable (c-4)", function()
      local asked = 0
      local sessions = unlinked.match(
        { entry(31) },
        "/code/app",
        deps({
          pid_alive = always(false),
          connectable = function()
            asked = asked + 1
            return true
          end,
        })
      )

      assert.are.same({}, sessions)
      assert.are.equal(0, asked)
    end)

    it("never calls connectable (or pid_alive) for a record whose project does not contain claude_dir", function()
      local asked = 0
      local counted = function()
        asked = asked + 1
        return true
      end
      local sessions = unlinked.match(
        { entry(32, { project_dir = "/code/app-old" }) },
        "/code/app",
        deps({ pid_alive = counted, connectable = counted })
      )

      assert.are.same({}, sessions)
      assert.are.equal(0, asked)
    end)

    it("returns a matched record with an unknown role rather than filtering it as corrupt", function()
      local sessions = unlinked.match({ entry(33, { role = "banana" }) }, "/code/app", deps())

      assert.are.equal(1, #sessions)
      assert.are.equal("banana", sessions[1].role)
    end)

    it("returns every live containing record, whatever the scan order (c-5)", function()
      local driver = entry(40, { role = "driver" })
      local navigator = entry(41, { role = "navigator", project_dir = "/code" })

      local forward = unlinked.match({ driver, navigator }, "/code/app/sub", deps())
      local backward = unlinked.match({ navigator, driver }, "/code/app/sub", deps())

      assert.are.same({ 40, 41 }, pids(forward))
      assert.are.same({ 40, 41 }, pids(backward))
    end)

    it("returns {} for a missing, empty or unresolvable claude_dir, and for no entries", function()
      local dangling = function(path)
        if path == "/gone" then
          return false
        end
        return nil
      end
      assert.are.same({}, unlinked.match({ entry(50) }, nil, deps()))
      assert.are.same({}, unlinked.match({ entry(50) }, "", deps()))
      assert.are.same({}, unlinked.match({ entry(50) }, "/gone/x", deps({ realpath = dangling })))
      assert.are.same({}, unlinked.match({}, "/code/app", deps()))
    end)
  end)
end)
