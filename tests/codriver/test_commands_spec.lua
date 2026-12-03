require("tests.busted_setup")

local test_commands = require("codriver.test_commands")

-- codriver.test_commands is pure: load() reads a real file (written to a temp
-- path here), and resolve() reaches the filesystem only through an injected
-- realpath, so every resolve case is a table in, a table out.

local HOME = "/home/me"

---A fake filesystem: `paths` maps each existing path to what it resolves to.
---Anything not listed does not exist (nil), exactly as live.realpath reports.
local function fs(paths)
  return function(p)
    return paths[p]
  end
end

local function deps(paths)
  return { realpath = fs(paths), home = HOME }
end

local FOO = HOME .. "/dev/foo"
local FOO_SUB = FOO .. "/sub"
local FOO_BAR = HOME .. "/dev/foo-bar"
local LINK = HOME .. "/link"

local REAL = {
  [FOO] = FOO,
  [FOO_SUB] = FOO_SUB,
  [FOO_BAR] = FOO_BAR,
  [LINK] = FOO,
  ["/a"] = "/a",
  ["/b"] = "/b",
}

local written = {}

---Write `text` to a fresh temp file and return its path.
local function file_with(text)
  local path = os.tmpname()
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
  table.insert(written, path)
  return path
end

local function load_text(text)
  return test_commands.load(file_with(text))
end

---load() must refuse `text` with an error naming the file and keep no entries.
local function assert_malformed(text, fragment)
  local path = file_with(text)
  local entries, err = test_commands.load(path)
  assert.are.same({}, entries)
  assert.is_string(err)
  assert.is_truthy(err:find(path, 1, true), "error should name the file: " .. tostring(err))
  if fragment then
    assert.is_truthy(err:find(fragment, 1, true), "error should mention " .. fragment .. ": " .. tostring(err))
  end
  return err
end

describe("codriver.test_commands", function()
  after_each(function()
    for _, path in ipairs(written) do
      -- Best-effort temp cleanup: a leftover file in the temp dir fails no
      -- test, so neither result is checked.
      os.execute("chmod 600 '" .. path .. "' 2>/dev/null")
      os.remove(path)
    end
    written = {}
  end)

  describe("default_path", function()
    it("honours an absolute XDG_CONFIG_HOME", function()
      assert.are.equal(
        "/xdg/codriver/test_commands.lua",
        test_commands.default_path({ XDG_CONFIG_HOME = "/xdg", HOME = HOME })
      )
      assert.are.equal(
        "/xdg/codriver/test_commands.lua",
        test_commands.default_path({ XDG_CONFIG_HOME = "/xdg/", HOME = HOME })
      )
    end)

    it("falls back to $HOME/.config for an unset, empty or relative XDG_CONFIG_HOME", function()
      local fallback = HOME .. "/.config/codriver/test_commands.lua"
      assert.are.equal(fallback, test_commands.default_path({ HOME = HOME }))
      assert.are.equal(fallback, test_commands.default_path({ XDG_CONFIG_HOME = "", HOME = HOME }))
      assert.are.equal(fallback, test_commands.default_path({ XDG_CONFIG_HOME = "rel/config", HOME = HOME }))
    end)

    it("is the same whatever NVIM_APPNAME is", function()
      local plain = test_commands.default_path({ HOME = HOME })
      assert.are.equal(plain, test_commands.default_path({ HOME = HOME, NVIM_APPNAME = "lazyvim" }))
      assert.are.equal(
        "/xdg/codriver/test_commands.lua",
        test_commands.default_path({ XDG_CONFIG_HOME = "/xdg", HOME = HOME, NVIM_APPNAME = "other" })
      )
    end)
  end)

  describe("load", function()
    it("returns no entries and no error for a missing file (c-6)", function()
      local entries, err = test_commands.load("/nonexistent/codriver/test_commands.lua")
      assert.are.same({}, entries)
      assert.is_nil(err)
    end)

    it("errors for a directory — not every read failure means missing (c-6)", function()
      local entries, err = test_commands.load("/")
      assert.are.same({}, entries)
      assert.is_string(err)
    end)

    it("errors for an unreadable file (c-6)", function()
      local path = file_with("return {}")
      os.execute("chmod 000 '" .. path .. "'")
      local probe = io.open(path, "r")
      if probe then
        -- Running as root: permissions do not bite, so there is nothing to test.
        probe:close()
        pending("file is still readable (running as root?)")
        return
      end
      local entries, err = test_commands.load(path)
      assert.are.same({}, entries)
      assert.is_string(err)
      assert.is_truthy(err:find(path, 1, true))
    end)

    it("loads plain and scoped entries, trimming commands", function()
      local entries, err = load_text([[
        return {
          "  mise run test ",
          { command = "make check", projects = { "~/dev/foo", "/abs/dir", "~" } },
        }
      ]])
      assert.is_nil(err)
      assert.are.same({
        "mise run test",
        { command = "make check", projects = { "~/dev/foo", "/abs/dir", "~" } },
      }, entries)
    end)

    it("accepts an empty list", function()
      local entries, err = load_text("return {}")
      assert.is_nil(err)
      assert.are.same({}, entries)
    end)

    it("rejects `projects = {}` naming the entry, never allowing it everywhere (c-9)", function()
      assert_malformed([[return { "ok", { command = "x", projects = {} } }]], "entry 2")
    end)

    it("rejects an empty or relative projects element, naming the entry", function()
      assert_malformed([[return { { command = "x", projects = { "" } } }]], "entry 1")
      assert_malformed([[return { "a", { command = "x", projects = { "dev/foo" } } }]], "entry 2")
    end)

    it("rejects a ~user projects element", function()
      assert_malformed([[return { { command = "x", projects = { "~other/dev" } } }]], "entry 1")
    end)

    it("rejects a non-string or blank command", function()
      assert_malformed([[return { { command = 42, projects = { "/a" } } }]], "entry 1")
      assert_malformed([[return { 42 }]], "entry 1")
      assert_malformed([[return { "   " }]], "entry 1")
    end)

    it("rejects an unknown field on an entry", function()
      assert_malformed([[return { { command = "x", project = { "/a" } } }]], "entry 1")
    end)

    it("rejects a non-table return and a table with named keys", function()
      assert_malformed([[return "mise run test"]])
      assert_malformed([[return nil]])
      assert_malformed([[return { tests = "x" }]])
    end)

    it("rejects a syntax error", function()
      assert_malformed([[return { "a" ]])
    end)

    it("rejects reading os, calling require and touching vim (c-6)", function()
      assert_malformed([[return { os.getenv("HOME") }]], "os")
      assert_malformed([[local x = require("os") return {}]], "require")
      assert_malformed([[return { vim.fn.getcwd() }]], "vim")
    end)

    it("rejects assigning a global", function()
      assert_malformed([[x = 1; return {}]], "cannot set global x")
    end)

    it("rejects string methods on a literal", function()
      assert_malformed([[return { ("x"):upper() }]])
      assert_malformed([[return { ("x"):rep(1e9) }]])
    end)

    it("rejects a precompiled binary chunk", function()
      local binary = string.dump(function()
        return { "x" }
      end)
      assert_malformed(binary)
    end)

    it("refuses a loop that never ends, with the JIT on, instead of hanging", function()
      if jit then
        assert.is_true(jit.status())
      end
      assert_malformed([[while true do end]], "instruction limit")
      assert_malformed([[local n = 0 while true do n = n + 1 end]], "instruction limit")
    end)

    it("leaves string methods working after each kind of refusal", function()
      assert_malformed([[return { ("x"):upper() }]])
      assert.are.equal("X", ("x"):upper())
      assert_malformed([[while true do end]])
      assert.are.equal("X", ("x"):upper())
      assert_malformed([[return { "a" ]])
      assert.are.equal("X", ("x"):upper())
      load_text([[return { "ok" }]])
      assert.are.equal("X", ("x"):upper())
    end)

    it("restores whatever debug hook was installed before (luacov's, under coverage)", function()
      local before = { debug.gethook() }
      assert_malformed([[while true do end]])
      assert.are.same(before, { debug.gethook() })
      load_text([[return {}]])
      assert.are.same(before, { debug.gethook() })
    end)
  end)

  describe("resolve", function()
    local scoped_foo = { { command = "make check", projects = { "~/dev/foo" } } }

    it("matches the project and anything inside it, on a segment boundary (c-1, c-4)", function()
      assert.are.same({ here = { "make check" }, elsewhere = {} }, test_commands.resolve(scoped_foo, FOO, deps(REAL)))
      assert.are.same(
        { here = { "make check" }, elsewhere = {} },
        test_commands.resolve(scoped_foo, FOO_SUB, deps(REAL))
      )
      assert.are.same(
        { here = {}, elsewhere = { "make check" } },
        test_commands.resolve(scoped_foo, FOO_BAR, deps(REAL))
      )
    end)

    it("resolves symlinks on both sides (c-4)", function()
      local via_link = { { command = "make check", projects = { "~/link" } } }
      assert.are.same({ "make check" }, test_commands.resolve(via_link, FOO, deps(REAL)).here)
      assert.are.same({ "make check" }, test_commands.resolve(scoped_foo, LINK, deps(REAL)).here)
    end)

    it("never matches a projects path that does not resolve on this machine", function()
      local entries, err = load_text([[return { { command = "make check", projects = { "/not/here" } } }]])
      assert.is_nil(err)
      local everything = setmetatable({}, {
        __index = function(_, p)
          return p ~= "/not/here" and p or nil
        end,
      })
      -- The project dir resolves; only the projects path does not. A lexical
      -- comparison would call /not/here/sub inside /not/here.
      assert.are.same(
        { here = {}, elsewhere = { "make check" } },
        test_commands.resolve(entries, "/not/here/sub", deps(everything))
      )
    end)

    it("treats a dangling projects symlink (realpath false) as not resolving", function()
      local paths = { [FOO] = FOO, [LINK] = false }
      local via_link = { { command = "make check", projects = { "~/link" } } }
      assert.are.same({ "make check" }, test_commands.resolve(via_link, FOO, deps(paths)).elsewhere)
    end)

    it("allows a command when any entry permits it, in either order (c-11)", function()
      local plain = "mise run test"
      local scoped_away = { command = "mise run test", projects = { "/b" } }
      for _, entries in ipairs({ { plain, scoped_away }, { scoped_away, plain } }) do
        assert.are.same(
          { here = { "mise run test" }, elsewhere = {} },
          test_commands.resolve(entries, "/a", deps(REAL))
        )
      end

      local in_a = { command = "make check", projects = { "/a" } }
      local in_b = { command = "make check", projects = { "/b" } }
      for _, entries in ipairs({ { in_a, in_b }, { in_b, in_a } }) do
        assert.are.same({ here = { "make check" }, elsewhere = {} }, test_commands.resolve(entries, "/b", deps(REAL)))
      end
    end)

    it("puts every scoped command elsewhere and keeps plain ones here with no project dir (c-10)", function()
      local entries = { "mise run test", { command = "make check", projects = { "/a" } } }
      assert.are.same(
        { here = { "mise run test" }, elsewhere = { "make check" } },
        test_commands.resolve(entries, nil, deps(REAL))
      )
    end)

    it("treats a project dir that does not resolve as no project", function()
      local entries = { "mise run test", { command = "make check", projects = { "/" } } }
      assert.are.same(
        { here = { "mise run test" }, elsewhere = { "make check" } },
        test_commands.resolve(entries, "/gone", deps(REAL))
      )
    end)

    it("expands bare ~ to home, and never matches ~ when there is no home", function()
      local entries = { { command = "make check", projects = { "~" } } }
      local paths = { [HOME] = HOME, [FOO] = FOO }
      assert.are.same({ "make check" }, test_commands.resolve(entries, FOO, deps(paths)).here)
      assert.are.same(
        { "make check" },
        test_commands.resolve(entries, FOO, { realpath = fs(paths), home = nil }).elsewhere
      )
    end)

    it("lists each command once, in first-seen order", function()
      local entries = { "b", "a", "b", { command = "c", projects = { "/b" } }, { command = "c", projects = { "/b" } } }
      assert.are.same({ here = { "b", "a" }, elsewhere = { "c" } }, test_commands.resolve(entries, "/a", deps(REAL)))
    end)
  end)
end)
