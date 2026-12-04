require("tests.busted_setup")

local tmux = require("codriver.tmux")

-- The provider runs over the real codriver.tmux client; only the runner under
-- it is fake. That runner is a small model of a tmux server — sessions,
-- windows, owner tags — so every argv the provider causes is the argv a real
-- tmux would get, and is recorded.

local TOKEN = "/tmp/nvim-a.sock:100"
local OTHER = "/tmp/nvim-b.sock:200"

---@param opts { version: string|nil, missing: boolean|nil, fail: table<string,string>|nil }|nil
local function fake_server(opts)
  opts = opts or {}
  local s = {
    calls = {},
    sessions = {},
    windows = {}, -- id -> { session = name, owner = token|nil }
    next_id = 1,
    buffers = {}, -- paste buffer name -> text loaded on stdin
    pasted = {}, -- { window, text } per paste-buffer
    keys = {}, -- { window, key } per send-keys
  }

  local function ok(stdout)
    return { code = 0, stdout = stdout or "", stderr = "" }
  end
  local function err(msg)
    return { code = 1, stdout = "", stderr = msg }
  end
  local function flag(args, name)
    for i, a in ipairs(args) do
      if a == name then
        return args[i + 1]
      end
    end
  end

  local handlers = {
    ["-V"] = function()
      return ok((opts.version or "tmux 3.4") .. "\n")
    end,
    ["new-session"] = function(args)
      local name = flag(args, "-s")
      if s.sessions[name] then
        return err("duplicate session: " .. name)
      end
      s.sessions[name] = true
      return ok()
    end,
    ["new-window"] = function(args)
      local session = flag(args, "-t"):match("^=(.-):$")
      if not s.sessions[session] then
        return err("can't find session: " .. tostring(session))
      end
      local id = "@" .. s.next_id
      s.next_id = s.next_id + 1
      s.windows[id] = { session = session }
      return ok(id .. "\n")
    end,
    ["set-option"] = function(args)
      local w = s.windows[flag(args, "-t")]
      if not w then
        return err("no such window")
      end
      w.owner = args[#args]
      return ok()
    end,
    -- Modelled as tmux scopes it: `-a` lists every session's windows; without
    -- it, only the target session's (which must exist). A provider resolving
    -- ownership through a session name loses a renamed session's window.
    ["list-windows"] = function(args)
      if next(s.windows) == nil and next(s.sessions) == nil then
        return err("no server running on /tmp/tmux-1/default")
      end
      local all = false
      for _, a in ipairs(args) do
        all = all or a == "-a"
      end
      local scope
      if not all then
        scope = (flag(args, "-t") or ""):match("^=?([^:]*)")
        if not s.sessions[scope] then
          return err("can't find session: " .. tostring(scope))
        end
      end
      local lines = {}
      for id, w in pairs(s.windows) do
        if all or w.session == scope then
          lines[#lines + 1] = id .. "\t" .. (w.owner or "")
        end
      end
      return ok(table.concat(lines, "\n") .. "\n")
    end,
    ["display-message"] = function(args)
      local w = s.windows[flag(args, "-t")]
      if not w then
        return ok("\n")
      end
      return ok(flag(args, "-t") .. "\t" .. (w.owner or "") .. "\n")
    end,
    ["select-window"] = function(args)
      s.selected = flag(args, "-t")
      return ok()
    end,
    ["kill-window"] = function(args)
      s.windows[flag(args, "-t")] = nil
      return ok()
    end,
    ["load-buffer"] = function(args, stdin)
      s.buffers[flag(args, "-b")] = stdin
      return ok()
    end,
    ["paste-buffer"] = function(args)
      local name = flag(args, "-b")
      s.pasted[#s.pasted + 1] = { window = flag(args, "-t"), text = s.buffers[name] }
      s.buffers[name] = nil
      return ok()
    end,
    ["send-keys"] = function(args)
      s.keys[#s.keys + 1] = { window = flag(args, "-t"), key = args[#args] }
      return ok()
    end,
  }

  s.client = tmux.new({
    exepath = function()
      return opts.missing and "" or "/usr/bin/tmux"
    end,
    run = function(argv, run_opts)
      local args = { unpack(argv, 2) }
      table.insert(s.calls, args)
      if opts.fail and opts.fail[args[1]] then
        return err(opts.fail[args[1]])
      end
      local h = handlers[args[1]]
      return h and h(args, run_opts and run_opts.stdin) or ok()
    end,
  })

  function s.count(sub)
    local n = 0
    for _, args in ipairs(s.calls) do
      if args[1] == sub then
        n = n + 1
      end
    end
    return n
  end

  function s.find(sub)
    for _, args in ipairs(s.calls) do
      if args[1] == sub then
        return args
      end
    end
  end

  ---Plant a window owned by `owner` in `session`, as another launch would.
  function s.plant(session, owner)
    s.sessions[session] = true
    local id = "@" .. s.next_id
    s.next_id = s.next_id + 1
    s.windows[id] = { session = session, owner = owner }
    return id
  end

  function s.owned_by(owner)
    local ids = {}
    for id, w in pairs(s.windows) do
      if w.owner == owner then
        ids[#ids + 1] = id
      end
    end
    return ids
  end

  return s
end

local notified

---Load a fresh provider over `server`, as this Neovim (TOKEN) serving `dir`.
local function provider_for(server, dir, session)
  package.loaded["codriver.tmux_provider"] = nil
  local provider = require("codriver.tmux_provider")
  provider.configure({
    session = session,
    deps = {
      client = server.client,
      serving = function()
        return dir
      end,
      owner = function()
        return TOKEN
      end,
      notify = function(message, level)
        table.insert(notified, { message = message, level = level })
      end,
    },
  })
  return provider
end

local CMD = "claude"
local ENV = { CLAUDE_CODE_SSE_PORT = "4242" }

describe("codriver.tmux_provider", function()
  before_each(function()
    notified = {}
    _G.reset_vim_stub()
  end)

  it("reports itself available even when tmux is missing or too old (no native fallback)", function()
    for _, opts in ipairs({ { missing = true }, { version = "tmux 2.9a" }, {} }) do
      local p = provider_for(fake_server(opts), "/p")
      assert.is_true(p.is_available())
    end
  end)

  it("satisfies the vendored custom-provider shape", function()
    local p = provider_for(fake_server(), "/p")
    for _, name in ipairs({
      "setup",
      "open",
      "close",
      "simple_toggle",
      "focus_toggle",
      "get_active_bufnr",
      "is_available",
    }) do
      assert.is_function(p[name], name)
    end
  end)

  it("launches exactly one window across five opens while it lives", function()
    local server = fake_server()
    local p = provider_for(server, "/w/proj")
    for _ = 1, 5 do
      p.open(CMD, ENV, {})
    end
    assert.are.equal(1, server.count("new-window"))
    assert.are.equal(1, #server.owned_by(TOKEN))
    assert.are.same({}, notified)
  end)

  it("finds its window again after a module reload — no in-memory id is trusted", function()
    local server = fake_server()
    provider_for(server, "/w/proj").open(CMD, ENV, {})
    local id = server.owned_by(TOKEN)[1]

    for _, fn in ipairs({ "open", "simple_toggle", "focus_toggle" }) do
      server.calls = {}
      server.selected = nil
      local reloaded = provider_for(server, "/w/proj")
      reloaded[fn](CMD, ENV, {})
      assert.are.equal(0, server.count("new-window"), fn .. " launched a second window")
      assert.are.equal(1, server.count("select-window"), fn)
      assert.are.equal(id, server.selected, fn)
    end
  end)

  it("never selects or kills another Neovim's window, same-named or a recycled id", function()
    local server = fake_server()
    -- Another Neovim's window in the very session this one uses, and one that
    -- carries @1 — the id a restarted server would hand out first.
    local theirs = server.plant("codriver-proj", OTHER)
    assert.are.equal("@1", theirs)

    local p = provider_for(server, "/w/proj")
    p.open(CMD, ENV, {})
    p.focus_toggle(CMD, ENV, {})
    p.close()

    for _, args in ipairs(server.calls) do
      if args[1] == "select-window" or args[1] == "kill-window" then
        assert.are_not.equal(theirs, args[3], args[1] .. " touched the other Neovim's window")
      end
    end
    assert.is_not_nil(server.windows[theirs])
    assert.are.equal(1, server.count("new-window"))
    assert.are.equal(TOKEN, server.find("set-option")[#server.find("set-option")])
  end)

  it("ensure_visible never launches; simple_toggle never kills", function()
    local server = fake_server()
    local p = provider_for(server, "/w/proj")
    p.ensure_visible()
    assert.are.equal(0, server.count("new-window"))

    p.open(CMD, ENV, {})
    p.simple_toggle(CMD, ENV, {})
    p.simple_toggle(CMD, ENV, {})
    assert.are.equal(0, server.count("kill-window"))
    assert.are.equal(1, #server.owned_by(TOKEN))
  end)

  it("launches exactly one new window once the old one is gone", function()
    local server = fake_server()
    local p = provider_for(server, "/w/proj")
    p.open(CMD, ENV, {})
    local first = server.owned_by(TOKEN)[1]
    server.windows[first] = nil -- Claude exited; tmux closed the window

    server.calls = {}
    p.open(CMD, ENV, {})
    assert.are.equal(1, server.count("new-window"))
    assert.are.equal(1, #server.owned_by(TOKEN))
  end)

  it("close kills only its own window", function()
    local server = fake_server()
    local theirs = server.plant("codriver-proj", OTHER)
    local p = provider_for(server, "/w/proj")
    p.open(CMD, ENV, {})
    p.close()
    assert.are.same({}, server.owned_by(TOKEN))
    assert.is_not_nil(server.windows[theirs])
  end)

  it("close reports — never silently skips — a tmux it cannot ask while a window may be running", function()
    local server = fake_server()
    local p = provider_for(server, "/w/proj")
    p.open(CMD, ENV, {})
    server.calls = {}

    -- tmux -V now times out.
    local real_run = server.client.deps.run
    server.client.deps.run = function(argv, opts)
      if argv[2] == "-V" then
        return { code = 124, stdout = "", stderr = "" }
      end
      return real_run(argv, opts)
    end

    p.close()
    local err = p.take_error()
    assert.truthy(err and err:find("timed out", 1, true), tostring(err))
    assert.are.equal(vim.log.levels.ERROR, notified[#notified].level)
  end)

  it("close is silent when tmux is missing or too old: nothing can have been launched", function()
    for _, opts in ipairs({ { missing = true }, { version = "tmux 2.9a" } }) do
      notified = {}
      local p = provider_for(fake_server(opts), "/w/proj")
      p.close()
      assert.is_nil(p.take_error())
      assert.are.same({}, notified)
    end
  end)

  for label, opts in pairs({
    ["tmux missing"] = { server = { missing = true }, cause = "PATH" },
    ["tmux too old"] = { server = { version = "tmux 2.9a" }, cause = "2.9a" },
    ["new-window failing"] = { server = { fail = { ["new-window"] = "boom" } }, cause = "boom" },
  }) do
    it(label .. ": no raise, an ERROR, a take_error naming the cause and :CodriverAttachCmd, no buffer", function()
      local server = fake_server(opts.server)
      local p = provider_for(server, "/w/proj")
      package.loaded["codriver.vendor.claudecode.terminal.native"] = nil

      assert.has_no.errors(function()
        p.open(CMD, ENV, {})
      end)

      assert.are.equal(1, #notified)
      assert.are.equal(vim.log.levels.ERROR, notified[1].level)
      local err = p.take_error()
      assert.truthy(err and err:find(opts.cause, 1, true), tostring(err))
      assert.truthy(err:find(":CodriverAttachCmd", 1, true))
      assert.is_nil(p.take_error(), "take_error clears what it returns")
      assert.is_nil(p.get_active_bufnr())
      assert.is_nil(package.loaded["codriver.vendor.claudecode.terminal.native"])
      assert.are.same({}, server.owned_by(TOKEN))
    end)
  end

  it("refuses to launch with no served project", function()
    local server = fake_server()
    local p = provider_for(server, nil)
    p.open(CMD, ENV, {})
    assert.are.equal(0, server.count("new-window"))
    assert.truthy(p.take_error():find("project", 1, true))
  end)

  it("launches in the served project, not effective_config.cwd", function()
    local server = fake_server()
    local p = provider_for(server, "/p")
    p.open(CMD, ENV, { cwd = "/x" })
    local args = server.find("new-window")
    -- tmux's own -c is the first one; a later `-c` belongs to `sh -c`.
    local dir
    for i, a in ipairs(args) do
      if a == "-c" then
        dir = args[i + 1]
        break
      end
    end
    assert.are.equal("/p", dir)
  end)

  it("puts the window in the configured session, or codriver-<basename>", function()
    local default = fake_server()
    provider_for(default, "/w/my.proj").open(CMD, ENV, {})
    assert.are.equal("=codriver-my_proj:", default.find("new-window")[6])

    local named = fake_server()
    provider_for(named, "/w/my.proj", "work").open(CMD, ENV, {})
    assert.are.equal("=work:", named.find("new-window")[6])
  end)

  it("keeps its window after the session is renamed, and never opens a second", function()
    local server = fake_server()
    local p = provider_for(server, "/w/proj")
    p.open(CMD, ENV, {})
    local id = server.owned_by(TOKEN)[1]

    -- The user renames the session; codriver's default name no longer exists.
    server.windows[id].session = "renamed"
    server.sessions["codriver-proj"] = nil
    server.sessions["renamed"] = true

    server.calls = {}
    p.open(CMD, ENV, {})
    assert.are.equal(0, server.count("new-window"))
    assert.are.equal(id, server.selected)
  end)

  it("does not launch when it cannot tell whether its window exists", function()
    local server = fake_server({ fail = { ["list-windows"] = "permission denied" } })
    local p = provider_for(server, "/w/proj")
    p.open(CMD, ENV, {})
    assert.are.equal(0, server.count("new-window"))
    assert.truthy(p.take_error():find("permission denied", 1, true))
  end)
  describe("send", function()
    it("pastes into its own window and submits, never launching one", function()
      local server = fake_server()
      local other = server.plant("codriver-proj", OTHER)
      local id = server.plant("codriver-proj", TOKEN)
      local p = provider_for(server, "/w/proj")

      assert.is_true(p.send("review this", { submit = true }))

      assert.are.same({ { window = id, text = "review this" } }, server.pasted)
      assert.are.same({ { window = id, key = "Enter" } }, server.keys)
      assert.are_not.equal(other, server.pasted[1].window)
      assert.are.equal(0, server.count("new-window"))
    end)

    it("submits by default and inserts only with submit = false", function()
      local server = fake_server()
      server.plant("codriver-proj", TOKEN)
      local p = provider_for(server, "/w/proj")

      p.send("one")
      p.send("two", { submit = false })

      assert.are.equal(2, #server.pasted)
      assert.are.equal(1, #server.keys)
    end)

    it("normalises CRLF and CR to LF, so the only submit is its own Enter", function()
      local server = fake_server()
      server.plant("codriver-proj", TOKEN)
      local p = provider_for(server, "/w/proj")

      p.send("a\r\nb\rc")

      assert.are.equal("a\nb\nc", server.pasted[1].text)
    end)

    it("warns, pointing at :CodriverStart, when this Neovim has no Claude window — and launches none", function()
      local server = fake_server()
      server.plant("codriver-proj", OTHER)
      local p = provider_for(server, "/w/proj")

      assert.is_false(p.send("hi"))

      assert.are.equal(0, #server.pasted)
      assert.are.equal(0, server.count("new-window"))
      assert.are.equal(vim.log.levels.WARN, notified[1].level)
      assert.truthy(notified[1].message:find(":CodriverStart", 1, true))
    end)

    it("reports an ERROR with tmux's own cause when it cannot look its window up", function()
      local server = fake_server({ fail = { ["list-windows"] = "permission denied" } })
      local p = provider_for(server, "/w/proj")

      assert.is_false(p.send("hi"))

      assert.are.equal(vim.log.levels.ERROR, notified[1].level)
      assert.truthy(notified[1].message:find("permission denied", 1, true))
      assert.are.equal(0, server.count("paste-buffer"))
    end)

    it("reports an ERROR when the paste fails", function()
      local server = fake_server({ fail = { ["paste-buffer"] = "can't find pane" } })
      server.plant("codriver-proj", TOKEN)
      local p = provider_for(server, "/w/proj")

      assert.is_false(p.send("hi"))

      assert.are.equal(vim.log.levels.ERROR, notified[1].level)
      assert.truthy(notified[1].message:find("can't find pane", 1, true))
      assert.are.equal(0, #server.keys)
    end)
  end)
end)
