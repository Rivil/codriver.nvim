require("tests.busted_setup")

local inbox = require("codriver.inbox")

-- codriver.inbox is pure: every case runs against an in-memory filesystem.
-- Entries are keyed by full path; a directory is `{ type = "directory" }`, a
-- file `{ type = "file", text = ..., mtime = ... }`. `hooks.before_rename`
-- lets a case look at the folder at the instant before a temp is renamed.

local DIR = "/p/.codriver_messages"
-- 2026-12-04T10:10:10Z
local T0 = 1796379010

local function fake(opts)
  opts = opts or {}
  local f = { entries = {}, clock = opts.clock or T0, hooks = {} }
  f.entries["/p"] = { type = "directory" }

  local function parent(path)
    return path:match("^(.*)/[^/]+$")
  end

  f.fs = {
    mkdir_p = function(path)
      if opts.mkdir_fails then
        return nil, "EACCES: permission denied"
      end
      local built = ""
      for part in path:gmatch("[^/]+") do
        built = built .. "/" .. part
        local e = f.entries[built]
        if e and e.type ~= "directory" then
          return nil, built .. " is not a directory"
        end
        f.entries[built] = e or { type = "directory" }
      end
      return true
    end,
    create = function(path, text)
      if f.entries[path] then
        return nil, "EEXIST: file already exists", "EEXIST"
      end
      if not f.entries[parent(path)] then
        return nil, "ENOENT: no such directory", "ENOENT"
      end
      f.entries[path] = { type = "file", text = text, mtime = f.clock }
      return true
    end,
    rename = function(from, to)
      if f.hooks.before_rename then
        f.hooks.before_rename(from, to)
      end
      if opts.rename_fails then
        return nil, "EIO: rename failed"
      end
      f.entries[to] = f.entries[from]
      f.entries[from] = nil
      return true
    end,
    unlink = function(path)
      if not f.entries[path] then
        return nil, "ENOENT"
      end
      f.entries[path] = nil
      return true
    end,
    lstat = function(path)
      if opts.lstat_fails and opts.lstat_fails[path] then
        return nil, "EACCES: permission denied", "EACCES"
      end
      local e = f.entries[path]
      if not e then
        return nil, "ENOENT: no such file or directory", "ENOENT"
      end
      return { type = e.type, mtime = e.mtime or 0, size = e.text and #e.text or 0 }
    end,
    readdir = function(path)
      if opts.readdir_fails then
        return nil, "EACCES: permission denied", "EACCES"
      end
      if not f.entries[path] then
        return nil, "ENOENT: no such file or directory", "ENOENT"
      end
      if f.entries[path].type ~= "directory" then
        return nil, "ENOTDIR: not a directory", "ENOTDIR"
      end
      local names = {}
      for p in pairs(f.entries) do
        if parent(p) == path then
          names[#names + 1] = p:sub(#path + 2)
        end
      end
      table.sort(names, function(a, b)
        return a > b -- deliberately unsorted-looking: pending() must sort itself
      end)
      return names
    end,
    now = function()
      return f.clock
    end,
    pid = function()
      return 42
    end,
  }

  function f.put(path, entry)
    f.entries[path] = entry
  end

  function f.names()
    return f.fs.readdir(DIR) or {}
  end

  function f.non_dot()
    local out = {}
    for _, n in ipairs(f.names()) do
      if n:sub(1, 1) ~= "." then
        out[#out + 1] = n
      end
    end
    table.sort(out)
    return out
  end

  return f
end

local function write(f, text, draft)
  return inbox.write(DIR, text, { fs = f.fs, draft = draft })
end

local function pending(f)
  return inbox.pending(DIR, { fs = f.fs })
end

describe("codriver.inbox", function()
  before_each(function()
    inbox._reset()
  end)

  describe("name", function()
    it("formats the stamp and a four-digit seq", function()
      assert.are.equal("20261204T101010-0007.md", inbox.name({ 2026, 12, 4, 10, 10, 10 }, 7, false))
      assert.are.equal("20261204T101010-0007.draft.md", inbox.name({ 2026, 12, 4, 10, 10, 10 }, 7, true))
    end)

    it("is UTC: a local zone of +05:00 still yields the UTC stamp", function()
      local real_date = os.date
      -- A process whose local zone is +05:00: every non-UTC format sees 5 h later.
      os.date = function(fmt, t) -- luacheck: ignore 122
        if type(fmt) == "string" and fmt:sub(1, 1) ~= "!" then
          return real_date("!" .. fmt, (t or os.time()) + 5 * 3600)
        end
        return real_date(fmt, t)
      end
      local ok, name = pcall(inbox.name, T0, 7, false)
      os.date = real_date -- luacheck: ignore 122
      assert.is_true(ok)
      assert.are.equal("20261204T101010-0007.md", name)
    end)
  end)

  describe("dir", function()
    it("places the folder directly under the project root", function()
      assert.are.equal("/p/.codriver_messages", inbox.dir("/p"))
      assert.are.equal("/p/.codriver_messages", inbox.dir("/p/"))
    end)
  end)

  describe("write", function()
    it("never shows a non-dot name before the rename, so pending() is empty mid-write (c-11)", function()
      local f = fake()
      local seen, mid_pending
      f.hooks.before_rename = function()
        seen = f.names()
        mid_pending = pending(f)
      end
      assert.is_true((write(f, "hello")))
      assert.is_truthy(seen)
      assert.is_true(#seen >= 2, "temp and lock should both be present")
      for _, n in ipairs(seen) do
        assert.are.equal(".", n:sub(1, 1), "non-dot name visible before rename: " .. n)
      end
      local has_lock, has_temp = false, false
      for _, n in ipairs(seen) do
        has_lock = has_lock or n:match("%.lock$") ~= nil
        has_temp = has_temp or n:match("%.tmp$") ~= nil
      end
      assert.is_true(has_lock and has_temp)
      assert.are.same({}, mid_pending)
    end)

    it("a failed rename returns false + reason and leaves nothing behind", function()
      local f = fake({ rename_fails = true })
      local ok, reason = write(f, "hello")
      assert.is_false(ok)
      assert.matches("rename failed", reason)
      assert.are.same({}, f.names())
    end)

    it("a folder that cannot be created returns false + reason", function()
      local f = fake({ mkdir_fails = true })
      local ok, reason = write(f, "hello")
      assert.is_false(ok)
      assert.matches("permission denied", reason)
    end)

    it("three writes in one second take -0001..-0003; the next second sorts after (c-12)", function()
      local f = fake()
      local names = {}
      for i = 1, 3 do
        local ok, name = write(f, "m" .. i)
        assert.is_true(ok)
        names[i] = name
      end
      assert.are.same({
        "20261204T101010-0001.md",
        "20261204T101010-0002.md",
        "20261204T101010-0003.md",
      }, names)
      f.clock = T0 + 1
      local _, later = write(f, "m4")
      assert.are.equal("20261204T101011-0001.md", later)
      assert.are.same({ names[1], names[2], names[3], later }, pending(f))
    end)

    it("a send after Claude answers -0001 in the same second never retakes it (c-12)", function()
      local f = fake()
      local _, first = write(f, "m1")
      local _, second = write(f, "m2")
      -- Claude answers the oldest message while -0002 is still pending: its
      -- name is free again on disk, so only the per-process sequence keeps the
      -- next send from retaking it and sorting ahead of the unanswered -0002.
      assert.is_true(f.fs.unlink(DIR .. "/" .. first))
      local ok, third = write(f, "m3")
      assert.is_true(ok)
      assert.are.equal("20261204T101010-0002.md", second)
      assert.are.equal("20261204T101010-0003.md", third)
      assert.are.same({ second, third }, pending(f))
    end)

    it("a message then a draft in one second share the stem sequence (c-12)", function()
      local f = fake()
      local _, msg = write(f, "first")
      -- Forget this process's last stem, as a second Neovim would: only the
      -- on-disk free-check can now keep the draft off -0001, and one keyed on
      -- the full final name (`-0001.draft.md` is free) would let it through.
      inbox._reset()
      local _, draft = write(f, "second", true)
      assert.are.equal("20261204T101010-0001.md", msg)
      assert.are.equal("20261204T101010-0002.draft.md", draft)
      assert.are.same({ msg, draft }, pending(f))
    end)

    it("a restarted Neovim does not reuse a stem a draft already holds", function()
      local f = fake()
      f.put(DIR, { type = "directory" })
      f.put(DIR .. "/20261204T101010-0001.draft.md", { type = "file", text = "d", mtime = T0 })
      local _, name = write(f, "m")
      assert.are.equal("20261204T101010-0002.md", name)
    end)

    it("names crossing seq 0009 -> 0010 with drafts mixed in come back in generation order", function()
      local f = fake()
      local generated = {}
      for i = 1, 12 do
        local ok, name = write(f, "m" .. i, i % 3 == 0)
        assert.is_true(ok)
        generated[#generated + 1] = name
      end
      f.clock = T0 + 1
      local _, next_second = write(f, "late")
      generated[#generated + 1] = next_second
      assert.are.equal("20261204T101010-0010.md", generated[10])
      assert.are.same(generated, pending(f))
    end)

    it("two writers on the same second: a held lock pushes the second onto -0002, both survive", function()
      local f = fake()
      f.put(DIR, { type = "directory" })
      -- Writer A is mid-write: it holds the -0001 reservation and its temp.
      f.put(DIR .. "/.20261204T101010-0001.lock", { type = "file", text = "", mtime = T0 })
      f.put(DIR .. "/.a-temp.tmp", { type = "file", text = "from A", mtime = T0 })
      local ok, name = write(f, "from B")
      assert.is_true(ok)
      assert.are.equal("20261204T101010-0002.md", name)
      -- Writer A completes its rename into -0001.
      f.fs.rename(DIR .. "/.a-temp.tmp", DIR .. "/20261204T101010-0001.md")
      f.fs.unlink(DIR .. "/.20261204T101010-0001.lock")
      assert.are.equal("from A", f.entries[DIR .. "/20261204T101010-0001.md"].text)
      assert.are.equal("from B", f.entries[DIR .. "/20261204T101010-0002.md"].text)
    end)

    it("a stale lock (61 s) is swept and never blocks; a fresh one (5 s) stays", function()
      local f = fake()
      f.put(DIR, { type = "directory" })
      local stale = DIR .. "/.20261204T101010-0001.lock"
      f.put(stale, { type = "file", text = "", mtime = T0 - 61 })
      local ok, name = write(f, "m")
      assert.is_true(ok)
      assert.is_true(name == "20261204T101010-0001.md" or name == "20261204T101010-0002.md")
      assert.is_nil(f.entries[stale])
      assert.are.same({ name }, pending(f))

      local g = fake()
      g.put(DIR, { type = "directory" })
      local fresh = DIR .. "/.20261204T101010-0001.lock"
      g.put(fresh, { type = "file", text = "", mtime = T0 - 5 })
      local ok2, name2 = write(g, "m")
      assert.is_true(ok2)
      assert.are.equal("20261204T101010-0002.md", name2)
      assert.is_truthy(g.entries[fresh])
      assert.are.same({ name2 }, pending(g))
    end)

    it("an existing message from a restarted Neovim is never overwritten", function()
      local f = fake()
      f.put(DIR, { type = "directory" })
      f.put(DIR .. "/20261204T101010-0001.md", { type = "file", text = "old", mtime = T0 })
      local _, name = write(f, "new")
      assert.are.equal("20261204T101010-0002.md", name)
      assert.are.equal("old", f.entries[DIR .. "/20261204T101010-0001.md"].text)
    end)

    it("an lstat error other than ENOENT on a candidate name aborts, never overwrites", function()
      local taken = DIR .. "/20261204T101010-0001.md"
      local f = fake({ lstat_fails = { [taken] = true } })
      f.put(DIR, { type = "directory" })
      f.put(taken, { type = "file", text = "old", mtime = T0 })
      local ok, reason = write(f, "new")
      assert.is_false(ok)
      assert.matches("permission denied", reason)
      assert.are.equal("old", f.entries[taken].text)
      assert.are.same({ "20261204T101010-0001.md" }, f.non_dot())
      for _, n in ipairs(f.names()) do
        assert.are_not.equal(".", n:sub(1, 1), "temp or lock left behind: " .. n)
      end
    end)

    it("seq 9999 taken within one second -> false, never wraps to 0000", function()
      local f = fake()
      f.put(DIR, { type = "directory" })
      for seq = 1, inbox.MAX_SEQ do
        f.put(DIR .. "/" .. inbox.name(T0, seq, false), { type = "file", text = "x", mtime = T0 })
      end
      local ok, reason = write(f, "overflow")
      assert.is_false(ok)
      assert.matches("no free message name", reason)
      assert.is_nil(f.entries[DIR .. "/20261204T101010-0000.md"])
      assert.are.equal(inbox.MAX_SEQ, #f.non_dot())
      for _, n in ipairs(f.names()) do
        assert.is_falsy(n:match("%.tmp$"), "temp left behind: " .. n)
        assert.is_falsy(n:match("%.lock$"), "lock left behind: " .. n)
      end
    end)

    it("writes the bytes unchanged: multi-line UTF-8, with and without a trailing newline", function()
      local f = fake()
      local texts = { "zażółć gęślą\njaźń — ✓\n", "no newline\nhere: ünïcödé" }
      for _, text in ipairs(texts) do
        local ok, name = write(f, text)
        assert.is_true(ok)
        assert.are.equal(text, f.entries[DIR .. "/" .. name].text)
        assert.are.equal(text, inbox.sent(name))
      end
    end)
  end)

  describe("pending", function()
    it("counts only non-dot *.md regular files directly in the folder (c-14, c-15)", function()
      local f = fake()
      f.put(DIR, { type = "directory" })
      f.put(DIR .. "/.x.md", { type = "file", text = "" })
      f.put(DIR .. "/x.txt", { type = "file", text = "" })
      f.put(DIR .. "/y.md", { type = "directory" })
      f.put(DIR .. "/link.md", { type = "link" })
      f.put(DIR .. "/replies", { type = "directory" })
      f.put(DIR .. "/replies/x.md.reply.md", { type = "file", text = "" })
      f.put(DIR .. "/x.draft.md", { type = "file", text = "" })
      f.put(DIR .. "/x.md", { type = "file", text = "" })
      assert.are.same({ "x.draft.md", "x.md" }, pending(f))
      assert.is_true(inbox.is_draft("x.draft.md"))
      assert.is_false(inbox.is_draft("x.md"))
    end)

    it("a missing folder has nothing pending, and no error", function()
      local names, err = inbox.pending(DIR, { fs = fake().fs })
      assert.are.same({}, names)
      assert.is_nil(err)
    end)

    it("an unreadable folder has nothing pending but says why", function()
      local f = fake({ readdir_fails = true })
      f.put(DIR, { type = "directory" })
      local names, err = inbox.pending(DIR, { fs = f.fs })
      assert.are.same({}, names)
      assert.matches("permission denied", err)
    end)

    it("an entry deleted between the listing and the look is answered, not an error", function()
      local f = fake()
      f.put(DIR, { type = "directory" })
      f.put(DIR .. "/a.md", { type = "file", text = "" })
      local real_readdir = f.fs.readdir
      f.fs.readdir = function(path)
        local names = real_readdir(path)
        f.entries[DIR .. "/a.md"] = nil -- Claude rm's it right after the listing
        return names
      end
      local names, err = inbox.pending(DIR, { fs = f.fs })
      assert.are.same({}, names)
      assert.is_nil(err)
    end)
  end)

  describe("watch_command (c-5)", function()
    ---Split `cmd` exactly as sh would, returning its argv.
    local function sh_split(cmd)
      local script = os.tmpname()
      local fh = assert(io.open(script, "w"))
      fh:write("set -- " .. cmd .. "\n", 'for a in "$@"; do printf \'%s\\n\' "$a"; done\n')
      fh:close()
      local out = assert(io.popen("sh " .. script)):read("*a")
      os.remove(script)
      local argv = {}
      for line in out:gmatch("([^\n]*)\n") do
        argv[#argv + 1] = line
      end
      return argv
    end

    it("splits under sh to exactly nvim --clean -l <script> <folder>, whatever the root holds", function()
      local root = "/opt/my plugins/it's codriver"
      local project = "/home/me/my 'app'"
      local cmd = inbox.watch_command(project, { root = root })
      assert.are.same({
        "nvim",
        "--clean",
        "-l",
        root .. "/scripts/codriver-inbox-watch.lua",
        project .. "/.codriver_messages",
      }, sh_split(cmd))
    end)

    it("reads plainly for a plain path", function()
      assert.are.equal(
        "nvim --clean -l /r/scripts/codriver-inbox-watch.lua /p/.codriver_messages",
        inbox.watch_command("/p", { root = "/r" })
      )
    end)

    it("names a script that exists on disk, under the module's own plugin root", function()
      local cmd = inbox.watch_command("/p")
      local argv = sh_split(cmd)
      local fh = io.open(argv[4], "r")
      assert.is_truthy(fh, argv[4] .. " does not exist")
      fh:close()
      assert.are.equal(inbox.plugin_root() .. "/" .. inbox.WATCH_SCRIPT, argv[4])
    end)
  end)

  describe("replies", function()
    it("reply_name and message_for_reply invert each other", function()
      local msg = "20261204T101010-0002.md"
      assert.are.equal("20261204T101010-0002.md.reply.md", inbox.reply_name(msg))
      assert.are.equal(msg, inbox.message_for_reply(inbox.reply_name(msg)))
      assert.is_nil(inbox.message_for_reply("x.md"))
    end)

    it("replies_dir sits inside the inbox folder", function()
      assert.are.equal(DIR .. "/replies", inbox.replies_dir(DIR))
    end)
  end)
end)
