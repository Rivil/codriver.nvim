require("tests.busted_setup")

local corpus = require("tests.codriver.fixtures.write_corpus")
local decision = require("codriver.hook.decision")
local inbox = require("codriver.inbox")
local inbox_bash = require("codriver.hook.inbox_bash")

-- The inbox's shell carve-out (c-3, c-4, c-5, c-15), decided through the real
-- decision core over the shared write corpus: /repo is the project the
-- session's Neovim serves, and /repo/.codriver_messages/link -> /elsewhere.

local INBOX = corpus.INBOX
local WATCH = inbox.watch_command(corpus.ROOT)

local function session_at(project_dir, role)
  local s = corpus.session()
  s.project_dir = project_dir
  s.role = role or s.role
  return s
end

local function bash(command, session, ctx)
  return decision.decide(
    { tool = "Bash", tool_input = { command = command } },
    session or corpus.session(),
    ctx or corpus.ctx()
  ).permission
end

describe("codriver.hook.inbox_bash", function()
  it("allows rm of messages and replies in the inbox, -f and several at once (c-3, c-15)", function()
    for _, command in ipairs({
      "rm .codriver_messages/a.md",
      "rm -f " .. INBOX .. "/replies/a.md.reply.md",
      "rm .codriver_messages/a.md .codriver_messages/b.md",
      "rm .codriver_messages/20261204T101500-0001.draft.md",
      "  rm .codriver_messages/a.md  ",
    }) do
      assert.are.equal("allow", bash(command), command)
    end
  end)

  it("refuses rm of the folder itself and every recursive or directory flag (c-4)", function()
    for _, command in ipairs({
      "rm .codriver_messages",
      "rm " .. INBOX,
      "rm .codriver_messages/",
      "rm -r .codriver_messages",
      "rm -rf .codriver_messages",
      "rm -R .codriver_messages",
      "rm --recursive .codriver_messages",
      "rm -d .codriver_messages",
      "rm -r .codriver_messages/a.md",
      "rm -- .codriver_messages/a.md",
      "rm",
      "rm -f",
    }) do
      assert.are.equal("deny", bash(command), command)
    end
  end)

  it("refuses an rm that also names another path (c-4)", function()
    assert.are.equal("deny", bash("rm .codriver_messages/a.md src/b.lua"))
    assert.are.equal("deny", bash("rm src/b.lua .codriver_messages/a.md"))
  end)

  it("refuses escapes, links, globs, expansions, quoting, separators and other rm binaries", function()
    for _, command in ipairs({
      "rm .codriver_messages/../src/a.lua",
      "rm .codriver_messages/../.codriver_messages-evil/a.md",
      "rm " .. corpus.ROOT .. "/.codriver_messages-evil/a.md",
      "rm .codriver_messages/link/x",
      "rm .codriver_messages/link",
      "rm .codriver_messages/*.md",
      "rm .codriver_messages/{a,../b}",
      "rm ~/x",
      "rm $HOME/x",
      'rm ".codriver_messages/a.md"',
      "rm '.codriver_messages/a.md'",
      "rm .codriver_messages/a\\.md",
      "rm .codriver_messages/a.md; rm src/b.lua",
      "rm .codriver_messages/a.md && rm src/b.lua",
      "rm .codriver_messages/a.md | cat",
      "rm .codriver_messages/a.md > out",
      "rm .codriver_messages/a.md\nrm src/b.lua",
      "rm\t.codriver_messages/a.md",
      "/bin/rm .codriver_messages/a.md",
      "sudo rm .codriver_messages/a.md",
      "command rm .codriver_messages/a.md",
    }) do
      assert.are.equal("deny", bash(command), command)
    end
  end)

  it("never lets rm reach a protected .dross path, even through an inbox symlink", function()
    local ctx = corpus.ctx()
    ctx.realpath = function(p)
      if p == INBOX .. "/gate" then
        return corpus.ROOT .. "/.dross/gate"
      end
      return corpus.realpath(p)
    end
    assert.are.equal("deny", bash("rm .codriver_messages/gate/green.json", nil, ctx))
  end)

  it("allows exactly the watch command for the served folder, and nothing built on it (c-5)", function()
    assert.are.equal("allow", bash(WATCH))
    assert.are.equal("allow", bash("  " .. WATCH .. " "))

    local other_root = inbox.watch_command(corpus.ROOT, { root = "/other/plugin" })
    for _, command in ipairs({
      WATCH .. " &",
      WATCH .. " && rm -rf ~",
      WATCH .. " /other",
      WATCH .. "\n",
      other_root,
      inbox.watch_command("/another/project"),
      "nvim --clean -l " .. inbox.plugin_root() .. "/" .. inbox.WATCH_SCRIPT,
    }) do
      assert.are.equal("deny", bash(command), command)
    end
  end)

  it("gives the carve-out only to a session serving an absolute project_dir", function()
    for _, project_dir in ipairs({ false, "", "relative/dir" }) do
      local s = session_at(project_dir)
      assert.are.equal("deny", bash("rm .codriver_messages/a.md", s), tostring(project_dir))
      assert.are.equal("deny", bash(WATCH, s), tostring(project_dir))
    end
    -- No ctx: nothing to resolve an rm argument against.
    local no_ctx =
      decision.decide({ tool = "Bash", tool_input = { command = "rm " .. INBOX .. "/a.md" } }, corpus.session(), nil)
    assert.are.equal("deny", no_ctx.permission)
  end)

  it("leaves the driver role allowing every command, as before", function()
    local driver = session_at(corpus.ROOT, "driver")
    for _, command in ipairs({ "rm -rf .codriver_messages", WATCH .. " &", "rm src/b.lua" }) do
      assert.are.equal("allow", bash(command, driver), command)
    end
  end)

  it("gives an unlinked Claude the carve-out only when every matched session's inbox agrees", function()
    local sub = corpus.ROOT .. "/sub"
    local ctx = corpus.ctx()
    local function unlinked(command, sessions)
      return decision.decide_unlinked({ tool = "Bash", tool_input = { command = command } }, sessions, ctx).permission
    end
    local split = { session_at(corpus.ROOT), session_at(sub) }
    assert.are.equal("deny", unlinked("rm .codriver_messages/a.md", split))
    assert.are.equal("deny", unlinked(WATCH, split))

    local same = { session_at(corpus.ROOT), session_at(corpus.ROOT) }
    assert.are.equal("allow", unlinked("rm .codriver_messages/a.md", same))
    assert.are.equal("allow", unlinked(WATCH, same))
  end)

  it("answers only allowed or not-mine for odd input", function()
    local opts = {
      watch = "w",
      root = nil,
      resolve = function()
        return nil
      end,
      covers = function()
        return false
      end,
    }
    assert.is_false(inbox_bash.allows(nil, opts))
    assert.is_false(inbox_bash.allows(42, opts))
    assert.is_false(inbox_bash.allows("rm a.md", opts))
    assert.is_true(inbox_bash.allows("w", opts))
  end)
end)
