require("tests.busted_setup")

local replies = require("codriver.replies")

local DIR = "/p/.codriver_messages"
local RDIR = DIR .. "/replies"
local MSG = "20261204T101500-0001.md"
local MSG2 = "20261204T101500-0002.md"

-- An in-memory filesystem: `nodes[path] = { type, data, mtime }`. A
-- directory's entries are the nodes whose parent is its path.
local function fake_fs()
  local f = { nodes = {}, reads = {}, unlinks = {}, unlink_err = nil, clock = 1000 }
  f.nodes[DIR] = { type = "directory" }

  local function parent(path)
    return path:match("^(.*)/[^/]+$")
  end

  function f.put(path, data, kind, mtime)
    f.clock = f.clock + 1
    f.nodes[path] = { type = kind or "file", data = data or "", mtime = mtime or f.clock }
    local p = parent(path)
    if p and not f.nodes[p] then
      f.nodes[p] = { type = "directory" }
    end
  end

  f.fs = {
    readdir = function(path)
      if not f.nodes[path] or f.nodes[path].type ~= "directory" then
        return nil, "ENOENT: " .. path, "ENOENT"
      end
      if f.readdir_err and f.readdir_err[path] then
        return nil, f.readdir_err[path], "EACCES"
      end
      local names = {}
      for p in pairs(f.nodes) do
        if parent(p) == path then
          names[#names + 1] = p:sub(#path + 2)
        end
      end
      -- Newest first, deterministically: the code under test must sort.
      table.sort(names, function(a, b)
        return a > b
      end)
      return names
    end,
    lstat = function(path)
      if f.lstat_err and f.lstat_err[path] then
        return nil, f.lstat_err[path], "EACCES"
      end
      local n = f.nodes[path]
      if not n then
        return nil, "ENOENT: " .. path, "ENOENT"
      end
      return { type = n.type, size = #(n.data or ""), mtime = n.mtime or 0 }
    end,
    read = function(path)
      table.insert(f.reads, path)
      local n = f.nodes[path]
      if not n then
        return nil, "ENOENT"
      end
      return n.data
    end,
    unlink = function(path)
      table.insert(f.unlinks, path)
      if f.unlink_err then
        return nil, f.unlink_err
      end
      f.nodes[path] = nil
      return true
    end,
  }
  return f
end

local function watcher(f, extra)
  local w = { blocks = {}, notified = {}, pending = {} }
  local opts = {
    dir = DIR,
    fs = f.fs,
    sink = function(lines)
      table.insert(w.blocks, lines)
    end,
    notify = function(message, level)
      table.insert(w.notified, { message = message, level = level })
    end,
    on_pending = function(count)
      table.insert(w.pending, count)
    end,
    sent = function()
      return nil
    end,
  }
  for k, v in pairs(extra or {}) do
    opts[k] = v
  end
  w.w = replies.new(opts)
  return w
end

local function text_of(block)
  return table.concat(block, "\n")
end

describe("codriver.replies", function()
  before_each(function()
    _G.reset_vim_stub()
  end)

  it("does not read a reply on first sighting, then reads, appends and deletes it on the second", function()
    local f = fake_fs()
    f.put(RDIR .. "/" .. MSG .. ".reply.md", "the answer\n")
    local w = watcher(f)

    replies.tick(w.w)
    assert.are.equal(0, #f.reads)
    assert.are.equal(0, #w.blocks)

    replies.tick(w.w)
    assert.are.equal(1, #w.blocks)
    assert.truthy(text_of(w.blocks[1]):find("the answer", 1, true))
    assert.are.same({ RDIR .. "/" .. MSG .. ".reply.md" }, f.unlinks)
    assert.is_nil(f.nodes[RDIR .. "/" .. MSG .. ".reply.md"])
  end)

  it("never reads a reply that is still growing (c-16: no partial reply)", function()
    local f = fake_fs()
    local path = RDIR .. "/" .. MSG .. ".reply.md"
    local w = watcher(f)

    f.put(path, "part")
    replies.tick(w.w)
    f.put(path, "part two")
    replies.tick(w.w)
    f.put(path, "part two, three")
    replies.tick(w.w)
    assert.are.equal(0, #f.reads, "a reply whose size changed between polls was read")

    replies.tick(w.w)
    assert.are.equal(1, #w.blocks)
    assert.truthy(text_of(w.blocks[1]):find("part two, three", 1, true))
  end)

  it("never reads a reply whose size grows while its mtime stays the same", function()
    local f = fake_fs()
    local path = RDIR .. "/" .. MSG .. ".reply.md"
    local w = watcher(f)

    f.put(path, "part", nil, 5000)
    replies.tick(w.w)
    f.put(path, "part two", nil, 5000)
    replies.tick(w.w)
    assert.are.equal(0, #f.reads, "a reply whose size changed between polls was read")

    replies.tick(w.w)
    assert.are.equal(1, #w.blocks)
  end)

  it("never reads or deletes a symlink, a directory, a dot-temp or a non-reply name", function()
    local f = fake_fs()
    f.put(RDIR .. "/" .. MSG .. ".reply.md", nil, "link")
    f.put(RDIR .. "/" .. MSG2 .. ".reply.md", nil, "directory")
    f.put(RDIR .. "/." .. MSG .. ".reply.md", "temp")
    f.put(RDIR .. "/x.txt", "text")
    f.put(RDIR .. "/x.md", "not a reply name")
    local w = watcher(f)

    for _ = 1, 4 do
      replies.tick(w.w)
    end

    assert.are.equal(0, #f.reads)
    assert.are.equal(0, #f.unlinks)
    assert.are.equal(0, #w.blocks)
  end)

  it("appends a reply it cannot delete only once, and warns exactly once", function()
    local f = fake_fs()
    f.put(RDIR .. "/" .. MSG .. ".reply.md", "answer")
    f.unlink_err = "EACCES"
    local w = watcher(f)

    for _ = 1, 6 do
      replies.tick(w.w)
    end

    assert.are.equal(1, #w.blocks)
    local warns = 0
    for _, n in ipairs(w.notified) do
      if n.level == vim.log.levels.WARN then
        warns = warns + 1
        assert.truthy(n.message:find("EACCES", 1, true))
      end
    end
    assert.are.equal(1, warns)
  end)

  it("keeps an undeletable reply consumed across a failed listing, and warns about the listing once", function()
    local f = fake_fs()
    f.put(RDIR .. "/" .. MSG .. ".reply.md", "answer")
    f.unlink_err = "EACCES"
    local w = watcher(f)
    replies.tick(w.w)
    replies.tick(w.w)
    assert.are.equal(1, #w.blocks)

    f.readdir_err = { [RDIR] = "EACCES: permission denied" }
    replies.tick(w.w)
    replies.tick(w.w)
    f.readdir_err = nil
    for _ = 1, 3 do
      replies.tick(w.w)
    end

    assert.are.equal(1, #w.blocks, "a failed listing made an undeletable reply look new")
    local listing_warns = 0
    for _, n in ipairs(w.notified) do
      if n.level == vim.log.levels.WARN and n.message:find("cannot list", 1, true) then
        listing_warns = listing_warns + 1
      end
    end
    assert.are.equal(1, listing_warns)
  end)

  it("warns once about a reply it cannot stat, and does not read it", function()
    local f = fake_fs()
    local path = RDIR .. "/" .. MSG .. ".reply.md"
    f.put(path, "answer")
    f.lstat_err = { [path] = "EACCES: permission denied" }
    local w = watcher(f)

    for _ = 1, 4 do
      replies.tick(w.w)
    end

    assert.are.equal(0, #f.reads)
    assert.are.equal(1, #w.notified)
    assert.are.equal(vim.log.levels.WARN, w.notified[1].level)
    assert.truthy(w.notified[1].message:find("EACCES", 1, true))
  end)

  it("keeps the last pending count when the inbox cannot be listed, and warns once", function()
    local f = fake_fs()
    f.put(DIR .. "/" .. MSG, "a")
    local w = watcher(f)
    replies.tick(w.w)
    assert.are.same({ 1 }, w.pending)

    f.readdir_err = { [DIR] = "EACCES: permission denied" }
    replies.tick(w.w)
    replies.tick(w.w)

    assert.are.same({ 1 }, w.pending, "an unlistable inbox was reported as a changed count")
    local warns = 0
    for _, n in ipairs(w.notified) do
      if n.level == vim.log.levels.WARN and n.message:find("pending", 1, true) then
        warns = warns + 1
      end
    end
    assert.are.equal(1, warns)
  end)

  it("appends two replies stable in one poll in name order, newest at the bottom", function()
    local f = fake_fs()
    f.put(RDIR .. "/" .. MSG2 .. ".reply.md", "second")
    f.put(RDIR .. "/" .. MSG .. ".reply.md", "first")
    local w = watcher(f)

    replies.tick(w.w)
    replies.tick(w.w)

    assert.are.equal(2, #w.blocks)
    assert.truthy(text_of(w.blocks[1]):find("first", 1, true))
    assert.truthy(text_of(w.blocks[2]):find("second", 1, true))
  end)

  it("heads a reply with the queued text when it is known, and with the message name otherwise", function()
    local f = fake_fs()
    f.put(RDIR .. "/" .. MSG .. ".reply.md", "yes")
    f.put(RDIR .. "/" .. MSG2 .. ".reply.md", "no")
    local w = watcher(f, {
      sent = function(name)
        return name == MSG and "should I rename it?\nor not" or nil
      end,
    })

    replies.tick(w.w)
    replies.tick(w.w)

    local known, unknown = w.blocks[1], w.blocks[2]
    assert.are.equal("## Reply to " .. MSG, known[1])
    assert.truthy(text_of(known):find("> should I rename it?\n> or not", 1, true))
    assert.are.equal("## Reply to " .. MSG2, unknown[1])
    assert.is_nil(text_of(unknown):find("> ", 1, true))
    assert.are.equal("no", unknown[3])
  end)

  it("notifies once per reply at INFO, and never touches a window or focus", function()
    local api_calls = {}
    local spy = setmetatable({}, {
      __index = function(_, key)
        return function()
          table.insert(api_calls, key)
        end
      end,
    })
    local saved_api, saved_cmd = vim.api, vim.cmd
    vim.api = spy
    vim.cmd = function(c)
      table.insert(api_calls, "cmd " .. tostring(c))
    end

    local f = fake_fs()
    f.put(RDIR .. "/" .. MSG .. ".reply.md", "one")
    f.put(RDIR .. "/" .. MSG2 .. ".reply.md", "two")
    local w = watcher(f)
    for _ = 1, 4 do
      replies.tick(w.w)
    end

    vim.api, vim.cmd = saved_api, saved_cmd

    assert.are.equal(2, #w.notified)
    for _, n in ipairs(w.notified) do
      assert.are.equal(vim.log.levels.INFO, n.level)
    end
    assert.truthy(w.notified[1].message:find(MSG, 1, true))
    assert.are.same({}, api_calls)
  end)

  it("is a no-op without a replies folder, and reports the pending count only when it changes", function()
    local f = fake_fs()
    local w = watcher(f)

    replies.tick(w.w)
    assert.are.same({}, w.pending, "0 pending at start is no change")
    assert.are.equal(0, #w.blocks)
    assert.are.equal(0, #w.notified)

    f.put(DIR .. "/" .. MSG, "a")
    f.put(DIR .. "/" .. MSG2, "b")
    f.put(DIR .. "/.20261204T101500-0003.lock", "")
    replies.tick(w.w)
    replies.tick(w.w)
    assert.are.same({ 2 }, w.pending)

    f.nodes[DIR .. "/" .. MSG] = nil
    f.nodes[DIR .. "/" .. MSG2] = nil
    replies.tick(w.w)
    replies.tick(w.w)
    assert.are.same({ 2, 0 }, w.pending)

    assert.is_true(replies.INTERVAL_MS <= 500)
  end)

  it("start runs one repeating timer at INTERVAL_MS that ticks, and stop stops and closes it", function()
    local timers = {}
    local function new_timer()
      local t = { stopped = false, closed = false }
      function t:start(timeout, rep, fn)
        self.timeout, self.rep, self.fn = timeout, rep, fn
        return 0
      end
      function t:stop()
        self.stopped = true
      end
      function t:close()
        self.closed = true
      end
      table.insert(timers, t)
      return t
    end
    local f = fake_fs()
    f.put(RDIR .. "/" .. MSG .. ".reply.md", "hi")
    local w = watcher(f)

    local started = replies.start({
      dir = DIR,
      fs = f.fs,
      sink = w.w.sink,
      notify = w.w.notify,
      sent = w.w.sent,
      new_timer = new_timer,
      schedule_wrap = function(fn)
        return fn
      end,
    })
    assert.is_true(replies.running())
    assert.are.equal(1, #timers)
    assert.are.equal(replies.INTERVAL_MS, timers[1].rep)

    timers[1].fn()
    timers[1].fn()
    assert.are.equal(1, #w.blocks)
    assert.are.equal(DIR, started.dir)

    replies.stop()
    assert.is_false(replies.running())
    assert.is_true(timers[1].stopped)
    assert.is_true(timers[1].closed)
  end)

  it("a timer that fails to start leaves no poller running, closes the timer and warns once", function()
    local t = { closed = false }
    function t:start()
      return nil, "EINVAL: invalid argument", "EINVAL"
    end
    function t:stop() end
    function t:close()
      self.closed = true
    end
    local f = fake_fs()
    local w = watcher(f)

    local started, err = replies.start({
      dir = DIR,
      fs = f.fs,
      sink = w.w.sink,
      notify = w.w.notify,
      new_timer = function()
        return t
      end,
      schedule_wrap = function(fn)
        return fn
      end,
    })

    assert.is_nil(started)
    assert.truthy(err:find("EINVAL", 1, true))
    assert.is_false(replies.running())
    assert.is_true(t.closed)
    assert.are.equal(1, #w.notified)
    assert.are.equal(vim.log.levels.WARN, w.notified[1].level)
    assert.truthy(w.notified[1].message:find("EINVAL", 1, true))
  end)

  it("a timer that cannot be created leaves no poller running and warns once", function()
    local f = fake_fs()
    local w = watcher(f)

    local started, err = replies.start({
      dir = DIR,
      fs = f.fs,
      sink = w.w.sink,
      notify = w.w.notify,
      new_timer = function()
        return nil, "EMFILE: too many open files"
      end,
    })

    assert.is_nil(started)
    assert.truthy(err:find("EMFILE", 1, true))
    assert.is_false(replies.running())
    assert.are.equal(1, #w.notified)
    assert.are.equal(vim.log.levels.WARN, w.notified[1].level)
  end)
end)
