require("tests.busted_setup")

local claude_settings = require("codriver.hook.claude_settings")

-- merge()/encode() are pure table transforms with no vim.* surface, which is
-- why they live in the busted lane rather than tests/nvim/ — install()'s real
-- filesystem I/O is covered headlessly instead.

local OLD_COMMAND = "nvim --clean -l /old/root/scripts/codriver-hook.lua"
local NEW_COMMAND = "nvim --clean -l /new/root/scripts/codriver-hook.lua"

local function codriver_entries(doc)
  local matches = {}
  for _, entry in ipairs(doc.hooks.PreToolUse) do
    for _, h in ipairs(entry.hooks) do
      if type(h.command) == "string" and h.command:find("codriver%-hook%.lua") then
        table.insert(matches, entry)
        break
      end
    end
  end
  return matches
end

describe("codriver.hook.claude_settings", function()
  describe("merge", function()
    it("preserves everything it did not write, element-for-element and in order", function()
      local existing = {
        model = "claude-sonnet-5",
        permissions = {
          allow = { "WebSearch", "Bash(git status)", "Bash(git log *)" },
        },
      }

      local merged = claude_settings.merge(existing, NEW_COMMAND)

      assert.equal("claude-sonnet-5", merged.model)
      assert.same({ "WebSearch", "Bash(git status)", "Bash(git log *)" }, merged.permissions.allow)
    end)

    it("is idempotent — merging twice yields exactly one codriver entry", function()
      local once = claude_settings.merge(nil, NEW_COMMAND)
      local twice = claude_settings.merge(once, NEW_COMMAND)

      assert.equal(1, #codriver_entries(twice))
    end)

    it("replaces a stale codriver entry rather than adding beside it", function()
      local existing = claude_settings.merge(nil, OLD_COMMAND)

      local merged = claude_settings.merge(existing, NEW_COMMAND)

      assert.equal(1, #codriver_entries(merged))
      local hooks = merged.hooks.PreToolUse[1].hooks
      assert.equal(NEW_COMMAND, hooks[1].command)
      for _, entry in ipairs(merged.hooks.PreToolUse) do
        for _, h in ipairs(entry.hooks) do
          assert.is_not.equal(OLD_COMMAND, h.command)
        end
      end
    end)

    it("leaves unrelated hooks untouched", function()
      local existing = {
        hooks = {
          PreToolUse = {
            { matcher = "Bash", hooks = { { type = "command", command = "some-other-tool" } } },
          },
          PostToolUse = {
            { matcher = "*", hooks = { { type = "command", command = "audit-log" } } },
          },
        },
      }

      local merged = claude_settings.merge(existing, NEW_COMMAND)

      assert.equal(2, #merged.hooks.PreToolUse)
      assert.equal("some-other-tool", merged.hooks.PreToolUse[1].hooks[1].command)
      assert.same(existing.hooks.PostToolUse, merged.hooks.PostToolUse)
    end)

    it("registers the matcher as the literal wildcard", function()
      local merged = claude_settings.merge(nil, NEW_COMMAND)

      assert.equal("*", merged.hooks.PreToolUse[1].matcher)
    end)

    it("defaults the hook event to PreToolUse when the 3rd arg is omitted", function()
      local merged = claude_settings.merge(nil, NEW_COMMAND)

      assert.is_table(merged.hooks.PreToolUse)
      assert.is_nil(merged.hooks.Stop)
    end)

    it("inserts into hooks.Stop when told, leaving an existing PreToolUse array untouched", function()
      local existing = claude_settings.merge(nil, "nvim --clean -l scripts/codriver-hook.lua")

      local merged = claude_settings.merge(existing, "nvim --clean -l scripts/codriver-review-hook.lua", "Stop")

      assert.equal(1, #codriver_entries(merged))
      assert.same(existing.hooks.PreToolUse, merged.hooks.PreToolUse)
      assert.is_table(merged.hooks.Stop)
      assert.equal("nvim --clean -l scripts/codriver-review-hook.lua", merged.hooks.Stop[1].hooks[1].command)
    end)

    it("is idempotent for a Stop entry too", function()
      local once = claude_settings.merge(nil, NEW_COMMAND, "Stop")
      local twice = claude_settings.merge(once, NEW_COMMAND, "Stop")

      assert.equal(1, #twice.hooks.Stop)
    end)
  end)

  describe("encode", function()
    it("is byte-stable across repeated encodes of the same document", function()
      local doc = claude_settings.merge({ permissions = { allow = { "WebSearch" } } }, NEW_COMMAND)

      local first = claude_settings.encode(doc)
      local second = claude_settings.encode(doc)

      assert.equal(first, second)
    end)

    it("renders an empty permissions.allow as an array, not an object", function()
      local encoded = claude_settings.encode({ permissions = { allow = {} } })

      assert.is_truthy(encoded:find('"allow": []', 1, true))
    end)

    it("renders an empty hooks.PreToolUse as an array, not an object", function()
      local encoded = claude_settings.encode({ hooks = { PreToolUse = {} } })

      assert.is_truthy(encoded:find('"PreToolUse": []', 1, true))
    end)

    it("does not fabricate a permissions key when the document has none", function()
      local encoded = claude_settings.encode({ model = "claude-sonnet-5" })

      assert.is_falsy(encoded:find('"permissions"', 1, true))
    end)

    it("produces the same key order and indent on every encode of a merged doc", function()
      local doc = claude_settings.merge(nil, NEW_COMMAND)

      local encoded = claude_settings.encode(doc)

      assert.is_truthy(encoded:find('"hooks": {', 1, true))
      assert.is_truthy(encoded:find('  "hooks"', 1, true), "top-level keys are indented by exactly one level")
    end)
  end)

  -- UserPromptSubmit (t-3): codriver's prompt hook merges like any other
  -- event, and every hook array keeps its shape whatever the event is named.
  describe("UserPromptSubmit and hook arrays for any event", function()
    local PROMPT_COMMAND = "nvim --clean -l /new/root/scripts/codriver-prompt-hook.lua"
    local STALE_PROMPT = "nvim --clean -l /old/root/scripts/codriver-prompt-hook.lua"

    local function entry(command)
      return { hooks = { { type = "command", command = command } } }
    end

    local function prompt_entries(doc)
      local out = {}
      for _, e in ipairs(doc.hooks.UserPromptSubmit) do
        if e.hooks[1].command:find("codriver%-prompt%-hook%.lua") then
          table.insert(out, e)
        end
      end
      return out
    end

    it("round-trips an empty UserPromptSubmit and an empty SessionStart[i].hooks as []", function()
      local existing = { hooks = { UserPromptSubmit = {}, SessionStart = { { hooks = {} } } } }
      local encoded = claude_settings.encode(claude_settings.merge(existing, NEW_COMMAND, "PreToolUse"))
      assert.is_truthy(encoded:find('"UserPromptSubmit": []', 1, true), encoded)
      assert.is_truthy(
        encoded:find('"SessionStart": [\n      {\n        "hooks": []\n      }\n    ]', 1, true),
        encoded
      )
      assert.is_falsy(encoded:find("{}", 1, true), encoded)
    end)

    it("keeps an empty hooks array inside any event's entry, and an unknown event's empty array", function()
      local encoded = claude_settings.encode({
        hooks = { Notification = {}, PreCompact = { { matcher = "*", hooks = {} } } },
      })
      assert.is_truthy(encoded:find('"Notification": []', 1, true), encoded)
      assert.is_truthy(encoded:find('"hooks": []', 1, true), encoded)
      assert.is_truthy(encoded:find('"matcher": "*"', 1, true), encoded)
    end)

    it("never drops keys of a non-empty object at an array path", function()
      local encoded = claude_settings.encode({ permissions = { allow = { odd = "x" } } })
      assert.is_truthy(encoded:find('"odd": "x"', 1, true), encoded)
    end)

    it("keeps user and foreign entries deep-equal and in order, appending exactly one codriver entry", function()
      -- Built twice: `reference` never reaches merge(), so an in-place edit of
      -- the input arrays cannot also change what they are compared against.
      local function fixture()
        return {
          hooks = {
            UserPromptSubmit = { entry("~/bin/my-prompt.sh") },
            PreToolUse = { entry("~/bin/pre.sh"), entry(NEW_COMMAND) },
            Stop = { entry("~/bin/stop.sh") },
            PostToolUse = { { matcher = "Edit", hooks = { { type = "command", command = "fmt" } } } },
          },
        }
      end
      local existing, reference = fixture(), fixture()
      local user = reference.hooks.UserPromptSubmit[1]
      local merged = claude_settings.merge(existing, PROMPT_COMMAND, "UserPromptSubmit")

      assert.are.equal(2, #merged.hooks.UserPromptSubmit)
      assert.are.same(user, merged.hooks.UserPromptSubmit[1])
      assert.are.same(entry(PROMPT_COMMAND).hooks, merged.hooks.UserPromptSubmit[2].hooks)
      assert.are.same(reference.hooks.PreToolUse, merged.hooks.PreToolUse)
      assert.are.same(reference.hooks.Stop, merged.hooks.Stop)
      assert.are.same(reference.hooks.PostToolUse, merged.hooks.PostToolUse)
      assert.are.same(reference.hooks.UserPromptSubmit, existing.hooks.UserPromptSubmit, "merge mutated its input")

      local again = claude_settings.merge(merged, PROMPT_COMMAND, "UserPromptSubmit")
      assert.are.equal(1, #prompt_entries(again))
      assert.are.same(user, again.hooks.UserPromptSubmit[1])
      assert.are.equal(2, #again.hooks.UserPromptSubmit)
    end)

    it(
      "replaces a stale codriver-prompt-hook.lua entry and keeps a user command that merely mentions codriver",
      function()
        local notes = entry("~/bin/codriver-notes.sh")
        local existing = { hooks = { UserPromptSubmit = { entry(STALE_PROMPT), notes } } }
        local merged = claude_settings.merge(existing, PROMPT_COMMAND, "UserPromptSubmit")

        local found = prompt_entries(merged)
        assert.are.equal(1, #found)
        assert.are.equal(PROMPT_COMMAND, found[1].hooks[1].command)
        assert.are.same(notes, merged.hooks.UserPromptSubmit[1])
        assert.are.equal(2, #merged.hooks.UserPromptSubmit)
      end
    )

    it("leaves hooks.PreToolUse, hooks.Stop and permissions.allow byte-identical after encode", function()
      local function fixture()
        return {
          permissions = { allow = { "Bash(ls:*)" }, deny = {} },
          hooks = {
            PreToolUse = { entry(NEW_COMMAND) },
            Stop = { { hooks = {} } },
          },
        }
      end
      local existing, reference = fixture(), fixture()
      local merged = claude_settings.merge(existing, PROMPT_COMMAND, "UserPromptSubmit")
      local function section(doc, key, sub)
        local wrapper = { [key] = { [sub] = doc[key][sub] } }
        return claude_settings.encode(wrapper)
      end
      assert.are.equal(section(reference, "hooks", "PreToolUse"), section(merged, "hooks", "PreToolUse"))
      assert.are.equal(section(reference, "hooks", "Stop"), section(merged, "hooks", "Stop"))
      assert.are.equal(section(reference, "permissions", "allow"), section(merged, "permissions", "allow"))
      assert.is_truthy(section(merged, "hooks", "Stop"):find('"hooks": []', 1, true))
    end)
  end)
  -- The SessionStart hook (c-5, c-6, c-15): one codriver entry, matched on the
  -- sources a session starts from, leaving every other array untouched.
  describe("SessionStart", function()
    local SESSION_COMMAND = "nvim --clean -l /new/root/scripts/codriver-session-hook.lua"
    local STALE_SESSION = "nvim --clean -l /old/root/scripts/codriver-session-hook.lua"
    local MATCHER = claude_settings.SESSION_START_MATCHER

    local function entry(command, matcher)
      return { matcher = matcher, hooks = { { type = "command", command = command } } }
    end

    local function merge(existing)
      return claude_settings.merge(existing, SESSION_COMMAND, "SessionStart", MATCHER)
    end

    local function session_entries(doc)
      local out = {}
      for _, e in ipairs(doc.hooks.SessionStart) do
        if e.hooks[1].command:find("codriver%-session%-hook%.lua") then
          table.insert(out, e)
        end
      end
      return out
    end

    it("merging twice leaves exactly one codriver SessionStart entry", function()
      local once = merge(nil)
      local twice = merge(once)
      assert.are.equal(1, #twice.hooks.SessionStart)
      assert.are.equal(1, #session_entries(twice))
      assert.are.equal(SESSION_COMMAND, twice.hooks.SessionStart[1].hooks[1].command)
    end)

    it("keeps a user's own SessionStart entry and replaces a codriver entry with another root", function()
      local user = entry("~/bin/codriver-session-notes.sh", "startup")
      local doc = merge({ hooks = { SessionStart = { user, entry(STALE_SESSION, MATCHER) } } })
      assert.are.equal(2, #doc.hooks.SessionStart)
      assert.are.same(user, doc.hooks.SessionStart[1])
      assert.are.same({ entry(SESSION_COMMAND, MATCHER) }, session_entries(doc))
    end)

    it("does not take codriver-session-notes.sh for codriver's, and no marker matches another's script", function()
      local notes = entry("~/bin/codriver-session-notes.sh", "*")
      local doc = merge({ hooks = { SessionStart = { notes } } })
      assert.are.same(notes, doc.hooks.SessionStart[1])
      assert.are.equal(2, #doc.hooks.SessionStart)
      -- A session-hook entry under PreToolUse is codriver's (stale) and gets
      -- replaced there; the PreToolUse script under SessionStart likewise —
      -- but a SessionStart merge never touches the PreToolUse array.
      local pre = { entry("nvim --clean -l /r/scripts/codriver-hook.lua", "*") }
      local merged = merge({ hooks = { PreToolUse = pre, SessionStart = {} } })
      assert.are.same(pre, merged.hooks.PreToolUse)
      assert.is_nil(("codriver-session-hook.lua"):find("codriver%-hook%.lua"))
      assert.is_nil(("codriver-session-hook.lua"):find("codriver%-prompt%-hook%.lua"))
      assert.is_nil(("codriver-session-hook.lua"):find("codriver%-review%-hook%.lua"))
    end)

    it("leaves PreToolUse, Stop and UserPromptSubmit byte-identical", function()
      local existing = {
        hooks = {
          PreToolUse = { entry("nvim --clean -l /r/scripts/codriver-hook.lua", "*"), entry("mine.sh", "Bash") },
          Stop = { entry("nvim --clean -l /r/scripts/codriver-review-hook.lua", "*") },
          UserPromptSubmit = { entry("nvim --clean -l /r/scripts/codriver-prompt-hook.lua", "*") },
        },
      }
      local before = claude_settings.encode(existing)
      local after = claude_settings.encode(merge(existing))
      for _, event in ipairs({ "PreToolUse", "Stop", "UserPromptSubmit" }) do
        local function slice(text)
          return text:match('("' .. event .. '": %b[])')
        end
        assert.is_not_nil(slice(before), event)
        assert.are.equal(slice(before), slice(after), event)
      end
    end)

    it("registers a matcher that admits startup, resume and clear", function()
      local doc = merge(nil)
      local matcher = doc.hooks.SessionStart[1].matcher
      assert.are.equal(MATCHER, matcher)
      local admitted = {}
      for source in matcher:gmatch("[^|]+") do
        admitted[source] = true
      end
      for _, source in ipairs({ "startup", "resume", "clear" }) do
        assert.is_true(admitted[source], source)
      end
    end)

    it("keeps the wildcard matcher for every other event", function()
      assert.are.equal("*", claude_settings.merge(nil, NEW_COMMAND).hooks.PreToolUse[1].matcher)
      assert.are.equal("*", claude_settings.merge(nil, NEW_COMMAND, "Stop").hooks.Stop[1].matcher)
    end)
  end)
end)
