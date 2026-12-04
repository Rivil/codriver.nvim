require("tests.busted_setup")

local bash = require("codriver.hook.bash")
local corpus = require("tests.codriver.fixtures.write_corpus")
local decision = require("codriver.hook.decision")
local inbox = require("codriver.inbox")
local prompt_context = require("codriver.hook.prompt_context")

-- build() is pure: everything it lists is checked here against the very
-- decision core the PreToolUse hook enforces with, so listing and enforcement
-- cannot drift (c-5, c-10). The shared write corpus supplies the paths.

local TEST_COMMAND = "mise run test"

local function navigator(extra)
  local session = corpus.session()
  session.test_command = TEST_COMMAND
  for key, value in pairs(extra or {}) do
    session[key] = value
  end
  return session
end

local function linked(session, ctx)
  return { kind = "linked", sessions = { session }, ctx = ctx or corpus.ctx() }
end

local function unlinked(sessions, ctx)
  return { kind = "unlinked", sessions = sessions, ctx = ctx or corpus.ctx() }
end

---@param text string
---@return string[]
local function lines_of(text)
  local out = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    table.insert(out, line)
  end
  return out
end

local function extend(dst, src)
  for _, item in ipairs(src) do
    table.insert(dst, item)
  end
end

---@param line string
---@return string[]
local function spans_in(line)
  local out = {}
  for s in line:gmatch("`([^`]*)`") do
    table.insert(out, s)
  end
  return out
end

---The "- " lines directly under `heading`.
---@param text string
---@param heading string
---@return string[]
local function section(text, heading)
  local out, inside = {}, false
  for _, line in ipairs(lines_of(text)) do
    if line == heading then
      inside = true
    elseif inside then
      if line:sub(1, 2) ~= "- " then
        break
      end
      table.insert(out, line)
    end
  end
  return out
end

---Listed write locations: the first span of each Writes line.
local function writes(text)
  local out = {}
  for _, line in ipairs(section(text, prompt_context.WRITES_HEADING)) do
    local first = spans_in(line)[1]
    if first then
      table.insert(out, first)
    end
  end
  return out
end

local function refused(text)
  local out = {}
  for _, line in ipairs(section(text, prompt_context.REFUSED_HEADING)) do
    extend(out, spans_in(line))
  end
  return out
end

---Every runnable command: backticked shell spans plus the compact dross
---lines expanded to `dross <group>` / `dross <group> <verb>`.
local function commands(text)
  local out = {}
  for _, line in ipairs(section(text, prompt_context.SHELL_HEADING)) do
    local groups = line:sub(1, #prompt_context.DROSS_GROUPS_PREFIX) == prompt_context.DROSS_GROUPS_PREFIX
    local verbs = line:sub(1, #prompt_context.DROSS_VERBS_PREFIX) == prompt_context.DROSS_VERBS_PREFIX
    local driver_only = line:sub(1, #prompt_context.DROSS_DRIVER_ONLY_PREFIX) == prompt_context.DROSS_DRIVER_ONLY_PREFIX
    if groups then
      for group in line:sub(#prompt_context.DROSS_GROUPS_PREFIX + 1):gmatch("[^, ]+") do
        table.insert(out, "dross " .. group)
      end
    elseif verbs then
      for entry in line:sub(#prompt_context.DROSS_VERBS_PREFIX + 1):gmatch("[^;]+") do
        local group, list = entry:match("^%s*(%S+)%s+(%S+)%s*$")
        assert.is_not_nil(group, "unparsable dross verbs entry: " .. entry)
        for verb in list:gmatch("[^|]+") do
          table.insert(out, "dross " .. group .. " " .. verb)
        end
      end
    elseif not driver_only then
      for _, span in ipairs(spans_in(line)) do
        -- The inbox rm form names its file by a placeholder; a probe file in
        -- the folder stands in for it, as build() itself checks it.
        local command = span:gsub(prompt_context.INBOX_FILE:gsub("%p", "%%%0"), "codriver-probe.md")
        table.insert(out, command)
      end
    end
  end
  return out
end

---Whether `command` is one of the inbox's own (codriver.hook.inbox_bash): run
---through the carve-out ahead of the read-only allowlist, never by it.
local function inbox_command(command, project_dir)
  return command == inbox.watch_command(project_dir)
    or command:sub(1, #("rm " .. inbox.dir(project_dir) .. "/")) == "rm " .. inbox.dir(project_dir) .. "/"
end

local function probe(location)
  return (location:sub(-1) == "/" and location or location .. "/") .. "probe.md"
end

local function decide_write(path, session, ctx)
  return decision.decide({ tool = "Write", tool_input = { file_path = path } }, session, ctx or corpus.ctx())
end

local function resolve(path, ctx)
  return decision.resolve_path(path, ctx.cwd, ctx.realpath)
end

describe("codriver.hook.prompt_context", function()
  it("returns nil with no live session (c-7)", function()
    assert.is_nil(prompt_context.build(nil))
    assert.is_nil(prompt_context.build({ kind = "none", sessions = {}, ctx = corpus.ctx() }))
    assert.is_nil(prompt_context.build({}))
  end)

  describe("driver", function()
    it("names the role and lists nothing (driver_context)", function()
      local text = prompt_context.build(linked({ live = true, role = "driver", write_allow = { "notes" } }))
      assert.is_truthy(text:find("driver", 1, true))
      assert.is_truthy(text:find("no write restrictions", 1, true))
      assert.is_nil(text:find(".dross", 1, true))
      assert.is_nil(text:find(corpus.MEMORY, 1, true))
      assert.is_nil(text:find("notes", 1, true))
      assert.is_nil(text:find("`", 1, true))
      assert.is_nil(text:find(TEST_COMMAND, 1, true))
    end)
  end)

  describe("navigator", function()
    local session = navigator()
    local ctx = corpus.ctx()
    local text = prompt_context.build(linked(session, ctx))

    it("names the role", function()
      assert.is_truthy(text:find("navigator", 1, true))
    end)

    it("lists only locations the hook allows a write under (c-5)", function()
      local listed = writes(text)
      assert.is_true(#listed >= 3, "expected .dross/, memory and notes, got: " .. table.concat(listed, " | "))
      for _, location in ipairs(listed) do
        assert.are.equal("allow", decide_write(probe(location), session, ctx).permission, location)
      end
    end)

    it("names the .dross/ exclusions, and each denies", function()
      local excluded = refused(text)
      local root = corpus.ROOT .. "/.dross/"
      assert.are.same({ root .. "gate/", root .. "local.toml" }, excluded)
      assert.are.equal("deny", decide_write(probe(excluded[1]), session, ctx).permission)
      assert.are.equal("deny", decide_write(excluded[2], session, ctx).permission)
    end)

    it("lists a location covering every corpus path decide allows (c-5 bijection)", function()
      local listed = {}
      for _, location in ipairs(writes(text)) do
        table.insert(listed, resolve(location, ctx))
      end
      local allowed = 0
      for _, case in ipairs(corpus.paths) do
        local path = case[1]
        if decide_write(path, session, ctx).permission == "allow" then
          allowed = allowed + 1
          local target = resolve(path, ctx)
          local covered = false
          for _, location in ipairs(listed) do
            if target == location or target:sub(1, #location + 1) == location .. "/" then
              covered = true
            end
          end
          assert.is_true(covered, "allowed but not listed: " .. path)
        end
      end
      assert.is_true(allowed > 0)
    end)

    it("lists the memory directory beside the transcript, verbatim", function()
      assert.is_truthy(text:find("`" .. corpus.MEMORY .. "/`", 1, true))
    end)

    it("lists no memory directory without a transcript_path, which also denies", function()
      local no_transcript = corpus.ctx()
      no_transcript.transcript_path = nil
      local bare = prompt_context.build(linked(session, no_transcript))
      assert.is_nil(bare:find(corpus.MEMORY, 1, true))
      assert.is_nil(bare:find("memory", 1, true))
      assert.are.equal("deny", decide_write(corpus.MEMORY .. "/x.md", session, no_transcript).permission)
    end)

    it("lists only commands the hook runs, the test command verbatim (c-10)", function()
      local allow = { heads = { "jq", "a;b" } }
      local with_allow = navigator({ bash_allow = allow })
      local full = prompt_context.build(linked(with_allow, ctx))
      local listed = commands(full)
      assert.is_true(#listed > 10)
      local seen = {}
      for _, command in ipairs(listed) do
        seen[command] = true
        if not inbox_command(command, corpus.ROOT) then
          assert.is_true(bash.evaluate(command, TEST_COMMAND, allow).allow, command)
        end
        assert.are.equal(
          "allow",
          decision.decide({ tool = "Bash", tool_input = { command = command } }, with_allow, ctx).permission,
          command
        )
      end
      assert.is_true(seen[TEST_COMMAND], "the test command is not listed")
      assert.is_truthy(full:find("`" .. TEST_COMMAND .. "`", 1, true))
      assert.is_true(seen.jq, "a bash_allow head is not listed")
      assert.is_nil(seen["a;b"])
      assert.is_true(seen["git status"])
      assert.is_true(seen["dross validate"])
      assert.is_true(seen["dross task show"])
    end)

    ---Spans of the shell lines that present a command as a test command.
    local function test_lines(built)
      local out = {}
      for _, line in ipairs(section(built, prompt_context.SHELL_HEADING)) do
        if line:find("the configured test command", 1, true) then
          extend(out, spans_in(line))
        end
      end
      return out
    end

    it("lists the project's test commands and never the ones scoped elsewhere (c-5)", function()
      local scoped = navigator({
        test_commands = { "make check-scoped" },
        test_commands_elsewhere = { "just elsewhere-only" },
      })
      local built = prompt_context.build(linked(scoped))
      assert.are.same({ TEST_COMMAND, "make check-scoped" }, test_lines(built))
      assert.is_nil(built:find("just elsewhere-only", 1, true))
      assert.is_nil(built:find("elsewhere-only", 1, true))
    end)

    it("lists a test command once when test_command is also among test_commands", function()
      local scoped = navigator({ test_commands = { TEST_COMMAND, "make check-scoped" } })
      assert.are.same({ TEST_COMMAND, "make check-scoped" }, test_lines(prompt_context.build(linked(scoped))))
    end)

    it("renders no test-command line with no test_command and empty test_commands", function()
      local scoped = navigator({ test_commands = {} })
      scoped.test_command = nil
      local built = prompt_context.build(linked(scoped))
      assert.are.same({}, test_lines(built))
      assert.is_nil(built:find("the configured test command", 1, true))
      assert.is_true(#commands(built) > 0)
    end)

    it("never presents a refused command as runnable", function()
      local listed = commands(text)
      for _, forbidden in ipairs({ "git", "dross execute", "dross gate", "dross task status", "dross task", "dross" }) do
        for _, command in ipairs(listed) do
          assert.are_not.equal(forbidden, command)
        end
      end
    end)

    it("names the forbidden options of a listed head", function()
      assert.is_truthy(text:find("`find` — never with -delete, -exec", 1, true))
    end)

    it("renders paths with spaces and non-ASCII verbatim", function()
      local odd = {
        project_root = "/w/my proj é 日本",
        cwd = "/w/my proj é 日本",
        transcript_path = "/c/projects/-w-my proj é 日本 %/s.jsonl",
        realpath = function() end,
      }
      local odd_text = prompt_context.build(linked(navigator({ write_allow = { "notes dir" } }), odd))
      assert.is_truthy(odd_text:find("`/w/my proj é 日本/.dross/`", 1, true))
      assert.is_truthy(odd_text:find("`/c/projects/-w-my proj é 日本 %/memory/`", 1, true))
      assert.is_truthy(odd_text:find("`/w/my proj é 日本/notes dir`", 1, true))
      for _, location in ipairs(writes(odd_text)) do
        assert.are.equal(
          "allow",
          decide_write(probe(location), navigator({ write_allow = { "notes dir" } }), odd).permission,
          location
        )
      end
    end)
  end)

  describe("unknown role", function()
    it("does not raise, says so and lists nothing", function()
      for _, role in ipairs({ "banana", false }) do
        local session = { live = true, role = role or nil, write_allow = { "notes" } }
        local ok, text = pcall(prompt_context.build, linked(session))
        assert.is_true(ok, tostring(text))
        assert.is_truthy(text:find("could not be determined", 1, true))
        assert.is_truthy(text:find("refuses every tool call", 1, true))
        assert.is_nil(text:find("`", 1, true))
        assert.is_nil(text:find(".dross", 1, true))
      end
    end)
  end)

  describe("unlinked", function()
    local A = navigator({ write_allow = { "notes" } })
    local B = navigator({ write_allow = { "notes/sub", "docs" } })
    local C = { live = true, role = "driver" }

    it("lists the intersection of the matched sessions, with the :CodriverStart note", function()
      local sessions = { A, B, C }
      local ctx = corpus.ctx()
      local text = prompt_context.build(unlinked(sessions, ctx))
      assert.is_truthy(text:find("navigator", 1, true))
      assert.is_truthy(text:find(":CodriverStart", 1, true))
      assert.is_truthy(text:find(decision.UNLINKED_NOTE, 1, true))

      local listed = {}
      for _, location in ipairs(writes(text)) do
        listed[location] = true
        assert.are.equal(
          "allow",
          decision.decide_unlinked({ tool = "Write", tool_input = { file_path = probe(location) } }, sessions, ctx).permission,
          location
        )
      end
      assert.is_true(listed[corpus.ROOT .. "/notes/sub"])
      assert.is_nil(listed[corpus.ROOT .. "/notes"])
      assert.is_nil(listed[corpus.ROOT .. "/docs"])
      assert.is_true(listed[corpus.MEMORY .. "/"])

      for _, command in ipairs(commands(text)) do
        assert.are.equal(
          "allow",
          decision.decide_unlinked({ tool = "Bash", tool_input = { command = command } }, sessions, ctx).permission,
          command
        )
      end
    end)

    it("names :CodriverAttachCmd alongside :CodriverStart, and only when unlinked (c-13)", function()
      local text = prompt_context.build(unlinked({ A }))
      assert.is_truthy(text:find(":CodriverStart", 1, true))
      assert.is_truthy(text:find(":CodriverAttachCmd", 1, true))

      for _, session in ipairs({ A, C }) do
        local linked_text = prompt_context.build(linked(session))
        assert.is_nil(linked_text:find(":CodriverAttachCmd", 1, true), session.role)
        assert.is_nil(linked_text:find(decision.UNLINKED_NOTE, 1, true), session.role)
      end
    end)

    it("lists no test command when the navigators disagree on it", function()
      local one = navigator({ test_command = "make test" })
      local two = navigator({ test_command = "npm test" })
      local text = prompt_context.build(unlinked({ one, two }))
      assert.is_nil(text:find("make test", 1, true))
      assert.is_nil(text:find("npm test", 1, true))
      assert.is_true(#commands(text) > 0)
    end)

    it("says the role could not be determined when any session's role is unknown", function()
      local text = prompt_context.build(unlinked({ A, { live = true, role = "banana" } }))
      assert.is_truthy(text:find("could not be determined", 1, true))
      assert.is_truthy(text:find("refuses every tool call", 1, true))
      assert.is_nil(text:find("`", 1, true))
      assert.is_nil(text:find("you are the navigator", 1, true))
      assert.is_truthy(text:find(":CodriverStart", 1, true))
    end)

    it("gives the driver text when every session drives", function()
      local text = prompt_context.build(unlinked({ C, { live = true, role = "driver" } }))
      assert.is_truthy(text:find("no write restrictions", 1, true))
      assert.is_nil(text:find("`", 1, true))
      assert.is_truthy(text:find(":CodriverStart", 1, true))
    end)
  end)
  -- The message inbox (c-3, c-7, c-11): the inbox root's label, the inbox's
  -- shell commands, and one line naming a linked Claude's pending messages.
  describe("the message inbox", function()
    local session = navigator()
    local ctx = corpus.ctx()
    local driver = navigator({ role = "driver" })

    local function inbox_lines(text)
      local out = {}
      for _, line in ipairs(lines_of(text)) do
        if line:find("unanswered message", 1, true) then
          table.insert(out, line)
        end
      end
      return out
    end

    it("names the pending messages in one line, count and names oldest first (c-7)", function()
      local text = prompt_context.build(linked(session, ctx), nil, { pending = { "b.md", "a.md" } })
      local found = inbox_lines(text)
      assert.are.equal(1, #found)
      assert.truthy(found[1]:find("2 unanswered messages", 1, true))
      local a, b = found[1]:find("`a.md`", 1, true), found[1]:find("`b.md`", 1, true)
      assert.is_true(a ~= nil and b ~= nil and a < b, found[1])
    end)

    it("adds the same line for the driver role", function()
      local text = prompt_context.build(linked(driver, ctx), nil, { pending = { "b.md", "a.md" } })
      local found = inbox_lines(text)
      assert.are.equal(1, #found)
      assert.truthy(found[1]:find("2 unanswered messages", 1, true))
      assert.truthy(text:find(prompt_context.DRIVER_TEXT, 1, true))
    end)

    it("says 1 unanswered message, singular", function()
      local text = prompt_context.build(linked(session, ctx), nil, { pending = { "a.md" } })
      assert.truthy(inbox_lines(text)[1]:find("1 unanswered message in", 1, true))
    end)

    it("adds nothing with no pending messages: byte-identical for driver and navigator", function()
      for _, s in ipairs({ session, driver }) do
        local before = prompt_context.build(linked(s, ctx))
        assert.are.equal(before, prompt_context.build(linked(s, ctx), nil, { pending = {} }))
        assert.are.equal(before, prompt_context.build(linked(s, ctx), nil, { pending = nil }))
        assert.are.equal(
          before,
          prompt_context.build(linked(s, ctx), nil, {
            pending = function()
              return {}
            end,
          })
        )
        assert.are.same({}, inbox_lines(before))
      end
    end)

    it("gives an unlinked Claude no inbox line, and survives a lister that raises", function()
      local listed = 0
      local lister = function()
        listed = listed + 1
        return { "a.md" }
      end
      local text = prompt_context.build(unlinked({ session }, ctx), nil, { pending = lister })
      assert.are.same({}, inbox_lines(text))
      assert.truthy(text:find(decision.UNLINKED_NOTE, 1, true))

      local raised = prompt_context.build(linked(session, ctx), nil, {
        pending = function()
          error("EACCES: cannot list the inbox")
        end,
      })
      assert.are.equal(prompt_context.build(linked(session, ctx)), raised)
      assert.truthy(raised:find("navigator", 1, true))
    end)

    ---@param text string
    ---@return string[]
    local function unreadable_lines(text)
      local out = {}
      for _, line in ipairs(lines_of(text)) do
        if line:find("could not read codriver's inbox", 1, true) then
          table.insert(out, line)
        end
      end
      return out
    end

    it("names an inbox that cannot be listed, with the reason, and keeps the role context (c-7)", function()
      local reason = "cannot list /work/app/.codriver_messages: EACCES: permission denied"
      local text = prompt_context.build(linked(session, ctx), nil, {
        pending = function()
          return {}, reason
        end,
      })
      local found = unreadable_lines(text)
      assert.are.equal(1, #found)
      assert.truthy(found[1]:find("`" .. reason .. "`", 1, true), found[1])
      assert.are.same({}, inbox_lines(text))
      assert.truthy(text:find(prompt_context.build(linked(session, ctx)), 1, true), "the role context is gone")
    end)

    it("lists what it could read and still names the unreadable part", function()
      local reason = "cannot stat /work/app/.codriver_messages/b.md: EACCES: permission denied"
      local text = prompt_context.build(linked(driver, ctx), nil, {
        pending = function()
          return { "a.md" }, reason
        end,
      })
      local listed, unreadable = inbox_lines(text), unreadable_lines(text)
      assert.are.equal(1, #listed)
      assert.truthy(listed[1]:find("1 unanswered message in", 1, true))
      assert.are.equal(1, #unreadable)
      assert.truthy(unreadable[1]:find(reason, 1, true))
      assert.truthy(text:find(prompt_context.DRIVER_TEXT, 1, true))
    end)

    it("an unlinked Claude hears nothing of an unreadable inbox", function()
      local text = prompt_context.build(unlinked({ session }, ctx), nil, {
        pending = function()
          return {}, "cannot list: EACCES"
        end,
      })
      assert.are.same({}, unreadable_lines(text))
    end)

    it("lists the inbox as codriver's message inbox, not as a write_allow entry (c-3)", function()
      local text = prompt_context.build(linked(session, ctx))
      local line
      for _, l in ipairs(section(text, prompt_context.WRITES_HEADING)) do
        if l:find("`" .. corpus.INBOX .. "/`", 1, true) then
          line = l
        end
      end
      assert.is_not_nil(line, "the inbox is not among the writable locations")
      assert.truthy(line:find("codriver's message inbox", 1, true), line)
      assert.is_nil(line:find("write_allow", 1, true), line)
    end)

    it("lists the exact watch command and the rm form, each allowed by decide", function()
      local text = prompt_context.build(linked(session, ctx))
      local watch = inbox.watch_command(corpus.ROOT)
      local rm_form = "rm " .. corpus.INBOX .. "/" .. prompt_context.INBOX_FILE
      local shell = table.concat(section(text, prompt_context.SHELL_HEADING), "\n")
      assert.truthy(shell:find("`" .. watch .. "`", 1, true), shell)
      assert.truthy(shell:find("`" .. rm_form .. "`", 1, true), shell)
      local listed = {}
      for _, command in ipairs(commands(text)) do
        listed[command] = true
      end
      assert.is_true(listed[watch])
      assert.is_true(listed["rm " .. corpus.INBOX .. "/codriver-probe.md"])
      for command in pairs(listed) do
        if inbox_command(command, corpus.ROOT) then
          local verdict = decision.decide({ tool = "Bash", tool_input = { command = command } }, session, ctx)
          assert.are.equal("allow", verdict.permission, command)
        end
      end
    end)

    it("drops either inbox line the hook would refuse", function()
      local real = decision.decide
      local watch = inbox.watch_command(corpus.ROOT)
      local function without(denies)
        decision.decide = function(payload, s, c)
          local command = payload.tool == "Bash" and (payload.tool_input or {}).command or nil
          if command and denies(command) then
            return { permission = "deny", reason = "stubbed" }
          end
          return real(payload, s, c)
        end
        local ok, text = pcall(prompt_context.build, linked(session, ctx))
        decision.decide = real
        assert.is_true(ok, tostring(text))
        return table.concat(section(text, prompt_context.SHELL_HEADING), "\n")
      end

      local no_watch = without(function(command)
        return command == watch
      end)
      assert.is_nil(no_watch:find(watch, 1, true))
      assert.truthy(no_watch:find(prompt_context.INBOX_FILE, 1, true))

      local no_rm = without(function(command)
        return command:sub(1, 3) == "rm "
      end)
      assert.is_nil(no_rm:find(prompt_context.INBOX_FILE, 1, true))
      assert.truthy(no_rm:find(watch, 1, true))
    end)
  end)
end)
