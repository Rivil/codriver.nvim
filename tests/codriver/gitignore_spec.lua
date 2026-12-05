require("tests.busted_setup")

local gitignore = require("codriver.gitignore")

-- codriver.gitignore: ensure() is a pure text transform; ensure_file() runs
-- against an in-memory filesystem that models directories (writable or not),
-- regular files with a mode, and symlinks.

local FIXTURES = {
  nil_file = nil,
  empty = "",
  plain = "node_modules\n",
  no_trailing_newline = "node_modules",
  crlf = "node_modules\r\n*.log\r\n",
  crlf_no_trailing = "node_modules\r\n*.log",
  commented = "# .codriver_messages/\n",
  negated = "!.codriver_messages/\n",
  deeper = ".codriver_messages/foo\n",
}

local function fake(opts)
  opts = opts or {}
  local f = { entries = {} }
  f.entries["/p"] = { type = "directory", writable = not opts.readonly }

  local function parent(path)
    return path:match("^(.*)/[^/]+$")
  end

  local function resolve(path, depth)
    depth = depth or 0
    if depth > 8 then
      return nil
    end
    local e = f.entries[path]
    if not e then
      return nil
    end
    if e.type == "link" then
      return resolve(e.to, depth + 1)
    end
    return path
  end

  f.fs = {
    lstat = function(path)
      local e = f.entries[path]
      if not e then
        return nil, "ENOENT: no such file or directory", "ENOENT"
      end
      return { type = e.type, mode = e.mode or 420 }
    end,
    realpath = function(path)
      local r = resolve(path)
      if not r then
        return nil, "ENOENT: no such file or directory"
      end
      return r
    end,
    read = function(path)
      local e = f.entries[path]
      if not e or e.type ~= "file" then
        return nil, "ENOENT"
      end
      return e.text
    end,
    create = function(path, text, mode)
      local dir = f.entries[parent(path)]
      if not dir or not dir.writable then
        return nil, "EACCES: permission denied", "EACCES"
      end
      if f.entries[path] then
        return nil, "EEXIST", "EEXIST"
      end
      -- A umask of 022 strips group/other write, as the real call would.
      f.entries[path] = { type = "file", text = text, mode = bit.band(mode, bit.bnot(18)) }
      return true
    end,
    chmod = function(path, mode)
      f.entries[path].mode = mode
      return true
    end,
    rename = function(from, to)
      f.entries[to] = f.entries[from]
      f.entries[from] = nil
      return true
    end,
    unlink = function(path)
      f.entries[path] = nil
      return true
    end,
  }
  return f
end

describe("codriver.gitignore", function()
  describe("ensure", function()
    it("no file -> exactly the entry", function()
      assert.are.equal(".codriver_messages/\n", gitignore.ensure(nil))
    end)

    it("never glues the entry onto a last line with no newline", function()
      assert.are.equal("node_modules\n.codriver_messages/\n", gitignore.ensure("node_modules"))
    end)

    it("appends after a newline-terminated file, existing lines intact", function()
      assert.are.equal("node_modules\n.codriver_messages/\n", gitignore.ensure("node_modules\n"))
    end)

    it("already ignored in any equivalent spelling, with surrounding whitespace -> nil", function()
      for _, spelling in ipairs({
        ".codriver_messages/",
        "/.codriver_messages/",
        ".codriver_messages",
        "/.codriver_messages",
      }) do
        for _, text in ipairs({
          spelling .. "\n",
          "a\n" .. spelling .. "\nb\n",
          "  " .. spelling .. "\t\n",
          "a\r\n" .. spelling .. "\r\n",
          "a\n" .. spelling,
        }) do
          assert.is_nil(gitignore.ensure(text), ("%q should count as ignored"):format(text))
        end
      end
    end)

    it("a comment, a negation or a deeper path does not count", function()
      for _, text in ipairs({ FIXTURES.commented, FIXTURES.negated, FIXTURES.deeper }) do
        assert.are.equal(text .. ".codriver_messages/\n", gitignore.ensure(text))
      end
    end)

    it("CRLF: existing bytes identical, entry appended with CRLF", function()
      assert.are.equal(FIXTURES.crlf .. ".codriver_messages/\r\n", gitignore.ensure(FIXTURES.crlf))
      assert.are.equal(
        FIXTURES.crlf_no_trailing .. "\r\n.codriver_messages/\r\n",
        gitignore.ensure(FIXTURES.crlf_no_trailing)
      )
    end)

    it("is idempotent: ensure(ensure(x)) == nil for every fixture", function()
      local texts = { false }
      for _, text in pairs(FIXTURES) do
        texts[#texts + 1] = text
      end
      for _, text in ipairs(texts) do
        local once = gitignore.ensure(text or nil)
        assert.is_string(once)
        assert.is_nil(gitignore.ensure(once), ("%q gained a second entry"):format(tostring(once)))
      end
    end)

    it("names the inbox folder from codriver.inbox", function()
      assert.are.equal(require("codriver.inbox").DIR .. "/", gitignore.ENTRY)
    end)
  end)

  describe("ensure_file", function()
    it("creates .gitignore when there is none", function()
      local f = fake()
      local ok, changed = gitignore.ensure_file("/p", { fs = f.fs })
      assert.is_true(ok)
      assert.is_true(changed)
      assert.are.equal(".codriver_messages/\n", f.entries["/p/.gitignore"].text)
      assert.are.equal(420, f.entries["/p/.gitignore"].mode)
    end)

    it("a .gitignore created by someone else after the absence check is appended to, never clobbered", function()
      local f = fake()
      local real_lstat = f.fs.lstat
      local first = true
      f.fs.lstat = function(path)
        local st, err, code = real_lstat(path)
        if path == "/p/.gitignore" and first then
          first = false
          -- The user's own file lands just after codriver looked.
          f.entries[path] = { type = "file", text = "theirs\n", mode = 420 }
        end
        return st, err, code
      end
      local ok, changed = gitignore.ensure_file("/p", { fs = f.fs })
      assert.is_true(ok)
      assert.is_true(changed)
      assert.are.equal("theirs\n.codriver_messages/\n", f.entries["/p/.gitignore"].text)
    end)

    it("appends to an existing file and leaves no temp behind", function()
      local f = fake()
      f.entries["/p/.gitignore"] = { type = "file", text = "node_modules", mode = 420 }
      assert.is_true((gitignore.ensure_file("/p", { fs = f.fs })))
      assert.are.equal("node_modules\n.codriver_messages/\n", f.entries["/p/.gitignore"].text)
      for path in pairs(f.entries) do
        assert.is_falsy(path:match("%.tmp$"), "temp left behind: " .. path)
      end
    end)

    it("an already-ignored folder writes nothing and reports no change", function()
      local f = fake()
      f.entries["/p/.gitignore"] = { type = "file", text = "/.codriver_messages\n", mode = 420 }
      local before = f.entries["/p/.gitignore"]
      local ok, changed = gitignore.ensure_file("/p", { fs = f.fs })
      assert.is_true(ok)
      assert.is_false(changed)
      assert.are.equal(before, f.entries["/p/.gitignore"])
    end)

    it("a second call adds no duplicate", function()
      local f = fake()
      f.entries["/p/.gitignore"] = { type = "file", text = "a\n", mode = 420 }
      gitignore.ensure_file("/p", { fs = f.fs })
      gitignore.ensure_file("/p", { fs = f.fs })
      assert.are.equal("a\n.codriver_messages/\n", f.entries["/p/.gitignore"].text)
    end)

    it("an unwritable dir -> false + reason, no raise", function()
      local f = fake({ readonly = true })
      local ok, reason = gitignore.ensure_file("/p", { fs = f.fs })
      assert.is_false(ok)
      assert.matches("permission denied", reason)
      assert.is_nil(f.entries["/p/.gitignore"])

      local g = fake({ readonly = true })
      g.entries["/p/.gitignore"] = { type = "file", text = "a\n", mode = 420 }
      local ok2, reason2 = gitignore.ensure_file("/p", { fs = g.fs })
      assert.is_false(ok2)
      assert.matches("permission denied", reason2)
      assert.are.equal("a\n", g.entries["/p/.gitignore"].text)
    end)

    it("a symlinked .gitignore stays a symlink and its target gains the entry", function()
      local f = fake()
      f.entries["/home"] = { type = "directory", writable = true }
      f.entries["/home/dotfiles"] = { type = "directory", writable = true }
      f.entries["/home/dotfiles/gitignore"] = { type = "file", text = "*.log\n", mode = 420 }
      f.entries["/p/.gitignore"] = { type = "link", to = "/home/dotfiles/gitignore" }
      assert.is_true((gitignore.ensure_file("/p", { fs = f.fs })))
      assert.are.equal("link", f.entries["/p/.gitignore"].type)
      assert.are.equal("/home/dotfiles/gitignore", f.entries["/p/.gitignore"].to)
      assert.are.equal("*.log\n.codriver_messages/\n", f.entries["/home/dotfiles/gitignore"].text)
    end)

    it("a 0600 .gitignore is still 0600 afterwards", function()
      local f = fake()
      f.entries["/p/.gitignore"] = { type = "file", text = "a\n", mode = 384 }
      assert.is_true((gitignore.ensure_file("/p", { fs = f.fs })))
      assert.are.equal(384, f.entries["/p/.gitignore"].mode)
    end)

    it("a group-writable 0664 .gitignore keeps its mode past the umask", function()
      local f = fake()
      f.entries["/p/.gitignore"] = { type = "file", text = "a\n", mode = 436 }
      assert.is_true((gitignore.ensure_file("/p", { fs = f.fs })))
      assert.are.equal(436, f.entries["/p/.gitignore"].mode)
    end)

    it("a dangling symlink -> false + reason, the link untouched", function()
      local f = fake()
      f.entries["/p/.gitignore"] = { type = "link", to = "/nowhere" }
      local ok, reason = gitignore.ensure_file("/p", { fs = f.fs })
      assert.is_false(ok)
      assert.matches("cannot resolve", reason)
      assert.are.equal("link", f.entries["/p/.gitignore"].type)
    end)

    it("a .gitignore that is a directory -> false + reason", function()
      local f = fake()
      f.entries["/p/.gitignore"] = { type = "directory", writable = true }
      local ok, reason = gitignore.ensure_file("/p", { fs = f.fs })
      assert.is_false(ok)
      assert.matches("not a regular file", reason)
    end)
  end)
end)
