require("tests.busted_setup")

local tmux = require("codriver.tmux")

-- codriver.tmux reaches the world only through deps.run and deps.exepath, so
-- every case here drives a fake tmux: a table of handlers keyed by the tmux
-- subcommand, each called with the argv tail and returning a run result.

local TMUX = "/usr/bin/tmux"

---A fake tmux. `handlers[sub](args)` answers subcommand `sub`; anything
---unhandled exits 0 with no output. Every argv is recorded in `calls`.
local function fake(handlers, opts)
  opts = opts or {}
  local f = { calls = {} }
  f.deps = {
    exepath = function(name)
      assert.are.equal("tmux", name)
      if opts.missing then
        return ""
      end
      return TMUX
    end,
    run = function(argv, run_opts)
      assert.are.equal(TMUX, argv[1])
      assert.is_number(run_opts.timeout)
      table.insert(f.calls, argv)
      local args = { unpack(argv, 2) }
      local handler = (handlers or {})[args[1]]
      if handler then
        return handler(args)
      end
      return { code = 0, stdout = "", stderr = "" }
    end,
  }
  f.client = tmux.new(f.deps)
  return f
end

---The value following `flag` in `args`, or nil.
local function flag(args, name)
  for i, a in ipairs(args) do
    if a == name then
      return args[i + 1]
    end
  end
  return nil
end

---Every recorded call whose subcommand is `sub`.
local function calls_of(f, sub)
  local out = {}
  for _, argv in ipairs(f.calls) do
    if argv[2] == sub then
      table.insert(out, argv)
    end
  end
  return out
end

local function ok(stdout)
  return { code = 0, stdout = stdout or "", stderr = "" }
end

local function fail(stderr)
  return { code = 1, stdout = "", stderr = stderr }
end

---Every `-t` target codriver issues is either an exact session (`=name...`) or a
---window id: nothing tmux would prefix-match.
local function assert_targets_exact(f)
  for _, argv in ipairs(f.calls) do
    local target = flag(argv, "-t")
    if target then
      assert.is_true(
        target:sub(1, 1) == "=" or target:match("^@%d+$") ~= nil,
        "-t target " .. target .. " can be prefix-matched by tmux"
      )
    end
  end
end

local function launch_spec(overrides)
  local spec = {
    session = "codriver-p",
    dir = "/w/p",
    env = { CLAUDE_CODE_SSE_PORT = "4242" },
    cmd = "claude",
    owner = "/tmp/nvim.sock:100",
  }
  for k, v in pairs(overrides or {}) do
    spec[k] = v
  end
  return spec
end

-- new-window flags that take a value; -P (and -d, -k, ...) take none.
local VALUED = { ["-F"] = true, ["-t"] = true, ["-c"] = true, ["-e"] = true, ["-n"] = true }

---Claude's argv in a new-window call: what follows tmux's own flags, read the
---way tmux's getopt reads them.
local function command_words(argv)
  assert.are.equal("new-window", argv[2])
  local i = 3
  while argv[i] and argv[i]:sub(1, 1) == "-" do
    i = i + (VALUED[argv[i]] and 2 or 1)
  end
  return { unpack(argv, i) }
end

local function sh_quote(word)
  return "'" .. word:gsub("'", "'\\''") .. "'"
end

describe("codriver.tmux", function()
  before_each(function()
    _G.reset_vim_stub()
  end)

  describe("version", function()
    for _, raw in ipairs({ "tmux 3.0\n", "tmux 3.7b\n", "tmux next-3.6\n" }) do
      it(("supports %q"):format(raw), function()
        local f = fake({
          ["-V"] = function()
            return ok(raw)
          end,
        })
        local v = f.client:version()
        assert.is_true(v.ok, v.err)
        assert.are.same({ { TMUX, "-V" } }, f.calls)
      end)
    end

    it("reports 2.9a as too old, naming both versions", function()
      local f = fake({
        ["-V"] = function()
          return ok("tmux 2.9a\n")
        end,
      })
      local v = f.client:version()
      assert.is_false(v.ok)
      assert.are.equal("too_old", v.reason)
      assert.truthy(v.err:find("2.9a", 1, true))
      assert.truthy(v.err:find("3.0", 1, true))
    end)

    for raw, want in pairs({ ["tmux 3.5-rc"] = { 3, 5 }, ["tmux 3.0-rc5"] = { 3, 0 } }) do
      it(("supports the release candidate %q, compared on its major.minor"):format(raw), function()
        local v = tmux.parse_version(raw .. "\n")
        assert.is_true(v.ok, v.err)
        assert.are.same(want, { v.major, v.minor })
      end)
    end

    it("reports the 2.9-rc release candidate as too old, naming 3.0", function()
      local v = tmux.parse_version("tmux 2.9-rc\n")
      assert.is_false(v.ok)
      assert.are.equal("too_old", v.reason)
      assert.truthy(v.err:find("3.0", 1, true), v.err)
    end)

    for _, raw in ipairs({ "tmux openbsd-7.4", "tmux openbsd-6.7" }) do
      it(("supports OpenBSD's base tmux %q"):format(raw), function()
        local v = tmux.parse_version(raw .. "\n")
        assert.is_true(v.ok, v.err)
        assert.are.equal(raw:match("openbsd%-.*"), v.version)
      end)
    end

    it("reads OpenBSD's number as its release, so openbsd-6.6 is too old", function()
      local v = tmux.parse_version("tmux openbsd-6.6\n")
      assert.is_false(v.ok)
      assert.are.equal("too_old", v.reason)
      assert.truthy(v.err:find("openbsd-6.6", 1, true), v.err)
      assert.truthy(v.err:find("3.0", 1, true), v.err)
    end)

    for _, raw in ipairs({ "tmux master", "", "tmux 3" }) do
      it(("quotes an unreadable version %q in its error"):format(raw), function()
        local f = fake({
          ["-V"] = function()
            return ok(raw .. "\n")
          end,
        })
        local v = f.client:version()
        assert.is_false(v.ok)
        assert.truthy(v.err:find(('"%s"'):format(raw), 1, true), v.err)
      end)
    end

    it("names tmux and PATH when tmux is missing, without running anything", function()
      local f = fake({}, { missing = true })
      local v = f.client:version()
      assert.is_false(v.ok)
      assert.are.equal("missing", v.reason)
      assert.truthy(v.err:find("tmux", 1, true))
      assert.truthy(v.err:find("PATH", 1, true))
      assert.are.same({}, f.calls)
    end)
  end)

  describe("session_name", function()
    it("replaces the characters tmux would rewrite", function()
      assert.are.equal("codriver-my_proj_x", tmux.session_name("/w/my.proj:x"))
    end)

    it("ignores a trailing slash", function()
      assert.are.equal("codriver-proj", tmux.session_name("/w/proj/"))
      assert.are.equal("codriver-proj", tmux.session_name("/w/proj//"))
    end)

    it("keeps UTF-8 bytes", function()
      assert.are.equal("codriver-café", tmux.session_name("/w/café"))
    end)

    it("gives / a non-empty, valid name", function()
      local name = tmux.session_name("/")
      assert.truthy(#name > #"codriver-")
      assert.is_nil(name:find("[%.:]"))
    end)
  end)

  describe("targets", function()
    -- A fake tmux that resolves session targets the way tmux does: exact on
    -- `=name`, prefix-match otherwise. Only "codriver-foobar" exists.
    local function prefix_matching()
      local function resolve(target)
        local session = target:match("^([^:]*)")
        if session:sub(1, 1) == "=" then
          return session:sub(2) == "codriver-foobar"
        end
        return ("codriver-foobar"):sub(1, #session) == session
      end
      local function by_target(args)
        if resolve(flag(args, "-t")) then
          return nil
        end
        return fail("can't find session: " .. flag(args, "-t"))
      end
      return fake({
        ["new-window"] = function(args)
          return by_target(args) or ok("@7\n")
        end,
        ["display-message"] = function(args)
          return by_target(args) or ok("/tmp/tmux-1/default\n")
        end,
      })
    end

    it("never lands in codriver-foobar when asked for codriver-foo", function()
      local f = prefix_matching()
      local launched = f.client:launch_window(launch_spec({ session = "codriver-foo" }))
      assert.is_false(launched.ok)
      local socket = f.client:socket_path("codriver-foo")
      assert.is_false(socket.ok)
      assert.are.equal(0, #calls_of(f, "set-option"))
    end)

    it("issues only exact session targets or window ids", function()
      local f = fake({
        ["new-window"] = function()
          return ok("@3\n")
        end,
        ["display-message"] = function()
          return ok("@3\t/tmp/nvim.sock:100\n")
        end,
      })
      f.client:ensure_session("codriver-p", "/w/p")
      f.client:launch_window(launch_spec())
      f.client:socket_path("codriver-p")
      f.client:own_window("/tmp/nvim.sock:100")
      f.client:select_window("@3", "/tmp/nvim.sock:100")
      f.client:kill_window("@3", "/tmp/nvim.sock:100")
      assert.truthy(#f.calls >= 7)
      assert_targets_exact(f)
    end)
  end)

  describe("ensure_session", function()
    it("creates the session detached", function()
      local f = fake({})
      assert.is_true(f.client:ensure_session("codriver-p", "/w/p").ok)
      assert.are.same({ TMUX, "new-session", "-d", "-s", "codriver-p", "-c", "/w/p" }, f.calls[1])
    end)

    it("treats losing a creation race (duplicate session) as success", function()
      local f = fake({
        ["new-session"] = function()
          return fail("duplicate session: codriver-p")
        end,
      })
      assert.is_true(f.client:ensure_session("codriver-p").ok)
    end)

    it("reports any other failure", function()
      local f = fake({
        ["new-session"] = function()
          return fail("permission denied")
        end,
      })
      local res = f.client:ensure_session("codriver-p")
      assert.is_false(res.ok)
      assert.truthy(res.err:find("permission denied", 1, true))
    end)
  end)

  describe("launch_window", function()
    local function launching(window)
      return fake({
        ["new-window"] = function()
          return ok((window or "@5") .. "\n")
        end,
      })
    end

    it("passes the dir verbatim and each env value byte-equal, one -e per entry", function()
      local hostile = "a 'b' \"c\" $d \\ e\nü"
      local dir = '/w/it\'s "q" $x ü'
      local env = { CODRIVER_PROBE = hostile, CLAUDE_CODE_SSE_PORT = "4242", ENABLE_IDE_INTEGRATION = "true" }
      local f = launching()
      local res = f.client:launch_window(launch_spec({ dir = dir, env = env }))
      assert.is_true(res.ok, res.err)
      assert.are.equal("@5", res.window)

      local argv = calls_of(f, "new-window")[1]
      assert.are.equal(dir, flag(argv, "-c"))

      local seen = {}
      for i, a in ipairs(argv) do
        if a == "-e" then
          local k, v = argv[i + 1]:match("^([^=]+)=(.*)$")
          assert.is_nil(seen[k], "duplicate -e for " .. tostring(k))
          seen[k] = v
        end
      end
      assert.are.same(env, seen)
    end)

    it("hands tmux at least two command words, so tmux never runs them through default-shell", function()
      local f = launching()
      f.client:launch_window(launch_spec({ cmd = "claude" }))
      local words = command_words(calls_of(f, "new-window")[1])
      assert.truthy(#words >= 2, "Claude argv " .. table.concat(words, " ") .. " would go through default-shell")
      assert.are_not.same({ "claude" }, words)
    end)

    it("runs a shell-string command as shell words, so Claude gets its flags as argv", function()
      local dir = os.tmpname()
      os.remove(dir)
      os.execute("mkdir -p " .. sh_quote(dir))
      local fake_claude = dir .. "/fake claude"
      local out = assert(io.open(fake_claude, "w"))
      out:write('#!/bin/sh\nfor a in "$@"; do printf \'%s\\n\' "$a"; done\nprintf \'argc=%s\\n\' "$#"\n')
      out:close()
      os.execute("chmod +x " .. sh_quote(fake_claude))

      local function argv_seen(cmd)
        local f = launching()
        assert.is_true(f.client:launch_window(launch_spec({ cmd = cmd })).ok)
        local words = command_words(calls_of(f, "new-window")[1])
        assert.truthy(#words >= 2)
        local quoted = {}
        for _, w in ipairs(words) do
          table.insert(quoted, sh_quote(w))
        end
        local pipe = assert(io.popen(table.concat(quoted, " ")))
        local text = pipe:read("*a")
        pipe:close()
        local lines = {}
        for line in text:gmatch("([^\n]*)\n") do
          table.insert(lines, line)
        end
        return lines
      end

      -- The vendored terminal_cmd/cmd_args are shell text; a path with a space
      -- has to be quoted inside it, exactly as for the in-editor providers.
      assert.are.same(
        { "--resume", "--model", "x", "argc=3" },
        argv_seen(sh_quote(fake_claude) .. " --resume --model x")
      )
      assert.are.same({ "argc=0" }, argv_seen(sh_quote(fake_claude)))

      os.remove(fake_claude)
      os.remove(dir)
    end)

    it("tags the window with the owner token", function()
      local f = launching("@9")
      f.client:launch_window(launch_spec({ owner = "/tmp/a b.sock:77" }))
      local set = calls_of(f, "set-option")
      assert.are.equal(1, #set)
      assert.are.same({ TMUX, "set-option", "-w", "-t", "@9", tmux.OWNER_OPTION, "/tmp/a b.sock:77" }, set[1])
    end)

    it("kills the window and reports an error when it cannot be tagged", function()
      local f = fake({
        ["new-window"] = function()
          return ok("@9\n")
        end,
        ["set-option"] = function()
          return fail("invalid option")
        end,
      })
      local res = f.client:launch_window(launch_spec())
      assert.is_false(res.ok)
      assert.truthy(res.err:find("invalid option", 1, true))
      assert.is_nil(res.err:find("still running", 1, true))
      assert.are.same({ TMUX, "kill-window", "-t", "@9" }, calls_of(f, "kill-window")[1])
    end)

    it("reports a stray window by id when neither the tag nor the cleanup kill works", function()
      local f = fake({
        ["new-window"] = function()
          return ok("@9\n")
        end,
        ["set-option"] = function()
          return fail("invalid option")
        end,
        ["kill-window"] = function()
          return fail("server exited")
        end,
      })
      local res = f.client:launch_window(launch_spec())
      assert.is_false(res.ok)
      assert.truthy(res.err:find("invalid option", 1, true))
      assert.truthy(res.err:find("@9", 1, true))
      assert.truthy(res.err:find("still running", 1, true))
      assert.truthy(res.err:find("server exited", 1, true))
    end)

    it("returns an error result when -P -F prints something that is not a window id", function()
      for _, printed in ipairs({ "", "oops\n", "@\n", "5\n", "@5 extra\n" }) do
        local f = fake({
          ["new-window"] = function()
            return ok(printed)
          end,
        })
        local res
        assert.has_no.errors(function()
          res = f.client:launch_window(launch_spec())
        end)
        assert.is_false(res.ok, ("accepted %q"):format(printed))
        assert.are.equal(0, #calls_of(f, "set-option"))
      end
    end)

    it("surfaces new-window's stderr", function()
      local f = fake({
        ["new-window"] = function()
          return fail("boom")
        end,
      })
      local res = f.client:launch_window(launch_spec())
      assert.is_false(res.ok)
      assert.truthy(res.err:find("boom", 1, true))
    end)

    it("turns a runner timeout into an error result, whether it raises or exits 124", function()
      local raising = fake({
        ["new-window"] = function()
          error("timeout")
        end,
      })
      local res
      assert.has_no.errors(function()
        res = raising.client:launch_window(launch_spec())
      end)
      assert.is_false(res.ok)
      assert.truthy(res.err:find("timeout", 1, true))

      local killed = fake({
        ["new-window"] = function()
          return { code = 124, stdout = "", stderr = "" }
        end,
      })
      res = killed.client:launch_window(launch_spec())
      assert.is_false(res.ok)
      assert.truthy(res.err:find("timed out", 1, true))
    end)
  end)

  describe("ownership", function()
    local A = "/tmp/a.sock:1"
    local B = "/tmp/b.sock:2"

    local function listing(lines)
      return fake({
        ["list-windows"] = function()
          return ok(table.concat(lines, "\n") .. "\n")
        end,
      })
    end

    it("own_window returns only the caller's window", function()
      local f = listing({ "@1\t", "@2\t" .. B, "@3\t" .. A })
      assert.are.equal("@3", f.client:own_window(A))
      assert.are.equal("@2", f.client:own_window(B))
    end)

    it("own_window returns nil when only another Neovim's window exists", function()
      local f = listing({ "@2\t" .. B })
      local id, err = f.client:own_window(A)
      assert.is_nil(id)
      assert.is_nil(err)
    end)

    it("own_window does not take a token prefix or suffix as a match", function()
      local f = listing({ "@2\t" .. A .. "0", "@4\tx" .. A })
      assert.is_nil(f.client:own_window(A))
    end)

    it("own_window searches every session, so a renamed session's window is still found", function()
      -- A tmux whose only window lives in a session renamed since launch:
      -- a listing scoped to the old session name finds nothing.
      local f = fake({
        ["list-windows"] = function(args)
          if flag(args, "-t") then
            return fail("can't find session: " .. flag(args, "-t"))
          end
          if args[2] == "-a" then
            return ok("@6\t" .. A .. "\n")
          end
          return ok("")
        end,
      })
      assert.are.equal("@6", f.client:own_window(A))
      local argv = calls_of(f, "list-windows")[1]
      assert.is_nil(flag(argv, "-t"))
    end)

    for _, stderr in ipairs({
      "no server running on /tmp/tmux-1/default",
      "error connecting to /tmp/tmux-1/default (No such file or directory)",
    }) do
      it(("own_window reports no window, not an error, on %q"):format(stderr), function()
        local f = fake({
          ["list-windows"] = function()
            return fail(stderr)
          end,
        })
        local id, err = f.client:own_window(A)
        assert.is_nil(id)
        assert.is_nil(err)
      end)
    end

    it("own_window reports a socket it cannot open (EACCES) as an error, not as no server", function()
      local f = fake({
        ["list-windows"] = function()
          return fail("error connecting to /tmp/tmux-1/default (Permission denied)")
        end,
      })
      local id, err = f.client:own_window(A)
      assert.is_nil(id)
      assert.truthy(err:find("Permission denied", 1, true))
    end)

    it("own_window reports other failures as errors", function()
      local f = fake({
        ["list-windows"] = function()
          return fail("boom")
        end,
      })
      local id, err = f.client:own_window(A)
      assert.is_nil(id)
      assert.truthy(err:find("boom", 1, true))
    end)

    local function described(reply)
      return fake({
        ["display-message"] = function()
          return ok(reply)
        end,
      })
    end

    for _, op in ipairs({ "select_window", "kill_window" }) do
      local sub = op == "select_window" and "select-window" or "kill-window"

      it(op .. " acts on a window the caller owns", function()
        local f = described("@3\t" .. A .. "\n")
        assert.is_true(f.client[op](f.client, "@3", A).ok)
        assert.are.same({ { TMUX, sub, "-t", "@3" } }, calls_of(f, sub))
      end)

      it(op .. " issues nothing when another Neovim owns the window", function()
        local f = described("@3\t" .. B .. "\n")
        assert.is_false(f.client[op](f.client, "@3", A).ok)
        assert.are.equal(0, #calls_of(f, sub))
      end)

      it(op .. " issues nothing when the window is gone (display-message exits 0, prints nothing)", function()
        local f = described("\n")
        assert.is_false(f.client[op](f.client, "@3", A).ok)
        assert.are.equal(0, #calls_of(f, sub))
      end)

      it(op .. " issues nothing when display-message answers for a different window", function()
        local f = described("@8\t" .. A .. "\n")
        assert.is_false(f.client[op](f.client, "@3", A).ok)
        assert.are.equal(0, #calls_of(f, sub))
      end)

      it(op .. " issues nothing and passes tmux's own error through when ownership cannot be checked", function()
        local f = fake({
          ["display-message"] = function()
            return { code = 124, stdout = "", stderr = "" }
          end,
        })
        local res = f.client[op](f.client, "@3", A)
        assert.is_false(res.ok)
        assert.truthy(res.err:find("timed out", 1, true), res.err)
        assert.are.equal(0, #calls_of(f, sub))
      end)
    end
  end)

  describe("paste", function()
    local A = "/tmp/a.sock:1"
    local B = "/tmp/b.sock:2"
    local BUFFER = "codriver--tmp-a-sock-1"

    ---A fake whose display-message answers `reply`, recording what each call
    ---was fed on stdin.
    local function pasting(reply, handlers)
      handlers = handlers or {}
      handlers["display-message"] = handlers["display-message"] or function()
        return ok(reply)
      end
      local f = fake(handlers)
      f.stdin = {}
      local run = f.deps.run
      f.deps.run = function(argv, run_opts)
        f.stdin[#f.calls + 1] = run_opts.stdin
        return run(argv, run_opts)
      end
      return f
    end

    it("names the paste buffer after the owner, in plain characters only", function()
      assert.are.equal(BUFFER, tmux.paste_buffer_name(A))
    end)

    it("loads the text on stdin, pastes it bracketed with LFs kept, then presses Enter", function()
      local f = pasting("@3\t" .. A .. "\n")
      local text = "line one\nline two"

      assert.is_true(f.client:paste("@3", A, text, true).ok)

      local loaded = calls_of(f, "load-buffer")
      assert.are.same({ { TMUX, "load-buffer", "-b", BUFFER, "-" } }, loaded)
      -- The text never travels as an argument: tmux bounds command size.
      for _, argv in ipairs(f.calls) do
        for _, arg in ipairs(argv) do
          assert.are_not.equal(text, arg)
        end
      end
      for i, argv in ipairs(f.calls) do
        if argv[2] == "load-buffer" then
          assert.are.equal(text, f.stdin[i])
        end
      end

      assert.are.same(
        { { TMUX, "paste-buffer", "-p", "-r", "-d", "-b", BUFFER, "-t", "@3" } },
        calls_of(f, "paste-buffer")
      )
      assert.are.same({ { TMUX, "send-keys", "-t", "@3", "Enter" } }, calls_of(f, "send-keys"))
      assert_targets_exact(f)
    end)

    it("pastes without pressing Enter when not submitting", function()
      local f = pasting("@3\t" .. A .. "\n")
      assert.is_true(f.client:paste("@3", A, "draft", false).ok)
      assert.are.equal(1, #calls_of(f, "paste-buffer"))
      assert.are.equal(0, #calls_of(f, "send-keys"))
    end)

    for label, reply in pairs({
      ["another Neovim owns the window"] = "@3\t" .. B .. "\n",
      ["the window is gone"] = "\n",
    }) do
      it("issues nothing when " .. label, function()
        local f = pasting(reply)
        assert.is_false(f.client:paste("@3", A, "hi", true).ok)
        assert.are.equal(0, #calls_of(f, "load-buffer"))
        assert.are.equal(0, #calls_of(f, "paste-buffer"))
        assert.are.equal(0, #calls_of(f, "send-keys"))
      end)
    end

    it("stops at a failed load, pasting and pressing nothing", function()
      local f = pasting("@3\t" .. A .. "\n", {
        ["load-buffer"] = function()
          return fail("no space")
        end,
      })
      local res = f.client:paste("@3", A, "hi", true)
      assert.is_false(res.ok)
      assert.truthy(res.err:find("no space", 1, true))
      assert.are.equal(0, #calls_of(f, "paste-buffer"))
      assert.are.equal(0, #calls_of(f, "send-keys"))
    end)

    it("deletes the loaded buffer and presses nothing when the paste fails", function()
      local f = pasting("@3\t" .. A .. "\n", {
        ["paste-buffer"] = function()
          return fail("can't find pane")
        end,
      })
      local res = f.client:paste("@3", A, "hi", true)
      assert.is_false(res.ok)
      assert.truthy(res.err:find("can't find pane", 1, true))
      assert.are.same({ { TMUX, "delete-buffer", "-b", BUFFER } }, calls_of(f, "delete-buffer"))
      assert.are.equal(0, #calls_of(f, "send-keys"))
    end)
  end)

  describe("socket_path", function()
    it("reads #{socket_path} from the session", function()
      local f = fake({
        ["display-message"] = function()
          return ok("/tmp/tmux-501/default\n")
        end,
      })
      local res = f.client:socket_path("w")
      assert.is_true(res.ok)
      assert.are.equal("/tmp/tmux-501/default", res.socket)
      assert.are.equal("=w:", flag(f.calls[1], "-t"))
    end)
  end)

  describe("attach_hint", function()
    it("quotes the socket path and targets the exact session", function()
      local hint = tmux.attach_hint("/s/x y", "w")
      assert.are.equal("tmux -S '/s/x y' attach -t =w", hint)
    end)

    it("round-trips a hostile socket and session through sh", function()
      local socket, session = "/s/it's $x", "a b"
      local hint = tmux.attach_hint(socket, session)
      local pipe = assert(io.popen("set -- " .. hint:gsub("^tmux ", "") .. "; printf '%s\\n' \"$@\""))
      local text = pipe:read("*a")
      pipe:close()
      assert.are.equal(table.concat({ "-S", socket, "attach", "-t", "=" .. session }, "\n") .. "\n", text)
    end)
  end)

  describe("owner_token", function()
    it("joins address and pid", function()
      assert.are.equal("/tmp/nvim.sock:42", tmux.owner_token("/tmp/nvim.sock", 42))
    end)
  end)
end)
