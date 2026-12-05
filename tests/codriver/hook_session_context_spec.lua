require("tests.busted_setup")

local inbox = require("codriver.inbox")
local session_context = require("codriver.hook.session_context")

-- The SessionStart instructions (c-6, c-14, c-15). Each instruction is an
-- exported fragment with one it() of its own, so deleting any of them fails.

local P = "/work/app"
local ROOT = "/plugins/codriver"
local OPTS = { root = ROOT }
local WATCH = inbox.watch_command(P, OPTS)

local function linked(role, project_dir)
  return {
    kind = "linked",
    sessions = { { live = true, role = role or "navigator", project_dir = project_dir == nil and P or project_dir } },
  }
end

local TEXT = session_context.build(linked(), OPTS)

---The byte offset of `needle` in TEXT, failing when it is absent.
---@param needle string
---@param init integer|nil
---@return integer
local function at(needle, init)
  local pos = TEXT:find(needle, init or 1, true)
  assert.is_not_nil(pos, "missing from the session context: " .. needle)
  return pos
end

---Offsets of each fragment of `steps`, searched in order after `from`.
local function offsets(steps, from)
  local out, cursor = {}, from
  for _, name in ipairs(steps) do
    local pos = at(session_context[name], cursor)
    out[name] = pos
    cursor = pos + 1
  end
  return out
end

describe("codriver.hook.session_context", function()
  it("hands a linked Claude the exact watch command, to run in the background (c-6)", function()
    assert.is_string(TEXT)
    at(WATCH)
    at("background")
  end)

  it("BACKGROUND names the Bash tool's run_in_background option, unchanged command, never `&`", function()
    local fragment = session_context.BACKGROUND
    at(fragment)
    assert.truthy(fragment:find("`run_in_background`", 1, true))
    assert.truthy(fragment:find("Bash tool", 1, true))
    assert.truthy(fragment:find("unchanged", 1, true))
    assert.truthy(fragment:find("never append `&`", 1, true))
    assert.is_nil(TEXT:find(WATCH .. " &", 1, true))
    assert.is_nil(TEXT:find(WATCH .. "&", 1, true))
  end)

  it("READ: read the message", function()
    at(session_context.READ)
    assert.truthy(session_context.READ:find("Read", 1, true))
  end)

  it("REPLY_PATH: write the answer to replies/<name>.md.reply.md (c-15)", function()
    at(session_context.REPLY_PATH)
    assert.truthy(session_context.REPLY_PATH:find("replies/<name>.md" .. ".reply.md", 1, true))
    assert.truthy(session_context.REPLY_PATH:find("Write tool", 1, true))
    assert.are.equal("<name>.md.reply.md", inbox.reply_name("<name>.md"))
  end)

  it("DELETE: rm on the plain path, nothing else", function()
    at(session_context.DELETE)
    assert.truthy(session_context.DELETE:find("`rm`", 1, true))
  end)

  it("REARM: start the same watch again in the background", function()
    at(session_context.REARM)
    assert.truthy(session_context.REARM:find("run_in_background", 1, true))
  end)

  it("ANSWER: the in-session answer is the final text of the turn, after every tool step", function()
    at(session_context.ANSWER)
    assert.truthy(session_context.ANSWER:find("final text", 1, true))
    assert.truthy(session_context.ANSWER:find("no tool call comes after it", 1, true))
  end)

  it("DRAFT_SHOW: a draft is shown to the user (c-14)", function()
    at(session_context.DRAFT_SHOW)
    assert.truthy(session_context.DRAFT_SHOW:find("Show", 1, true))
  end)

  it("DRAFT_HEADING: tells a draft apart by the exact suffix codriver writes drafts under (c-14)", function()
    at(session_context.DRAFT_HEADING)
    -- The heading is the only thing telling Claude which files are drafts, so
    -- its pattern must be the writer's real draft suffix, and match no message.
    local suffix = session_context.DRAFT_HEADING:match("`<name>(%.[^`]+)`")
    assert.is_not_nil(suffix, "DRAFT_HEADING names no `<name>.<suffix>` pattern")
    local now = 1796379010
    local draft, message = inbox.name(now, 1, true), inbox.name(now, 1, false)
    assert.are.equal(suffix, draft:sub(-#suffix), "the heading's pattern is not the written draft suffix")
    assert.are_not.equal(suffix, message:sub(-#suffix), "the heading's pattern also matches a message")
    assert.is_true(inbox.is_draft(draft))
    assert.is_false(inbox.is_draft(message))
  end)

  it("DRAFT_NEVER_ACT: a draft is never acted on and gets no reply (c-14)", function()
    at(session_context.DRAFT_NEVER_ACT)
    assert.truthy(session_context.DRAFT_NEVER_ACT:find("wait for the user", 1, true))
    assert.truthy(session_context.DRAFT_NEVER_ACT:find("never act on it", 1, true))
    assert.truthy(session_context.DRAFT_NEVER_ACT:find("no reply", 1, true))
  end)

  it("orders a message: read, reply, delete, re-arm, then answer last (no tool step after ANSWER)", function()
    assert.are.same({ "READ", "REPLY_PATH", "DELETE", "REARM", "ANSWER" }, session_context.MESSAGE_STEPS)
    local heading = at(session_context.MESSAGE_HEADING)
    local o = offsets(session_context.MESSAGE_STEPS, heading)
    assert.is_true(o.REPLY_PATH < o.DELETE, "the reply is written before the message is deleted")
    assert.is_true(o.DELETE < o.REARM, "the watch is re-armed after the delete")
    assert.is_true(o.REARM < o.ANSWER, "the answer comes after every tool step")
    -- Nothing tool-shaped follows ANSWER inside the message steps.
    local draft = at(session_context.DRAFT_HEADING)
    local tail = TEXT:sub(o.ANSWER + #session_context.ANSWER, draft - 1)
    assert.is_nil(tail:find("%d%."), "a step follows ANSWER: " .. tail)
  end)

  it("orders a draft: show, delete, re-arm, then wait — and writes no reply (c-14)", function()
    assert.are.same({ "DRAFT_SHOW", "DELETE", "REARM", "DRAFT_NEVER_ACT" }, session_context.DRAFT_STEPS)
    local heading = at(session_context.DRAFT_HEADING)
    local o = offsets(session_context.DRAFT_STEPS, heading)
    assert.is_true(o.DRAFT_SHOW < o.DELETE and o.DELETE < o.REARM and o.REARM < o.DRAFT_NEVER_ACT)
    local draft_part = TEXT:sub(heading)
    assert.is_nil(draft_part:find(session_context.REPLY_PATH, 1, true), "the draft path writes a reply")
    assert.is_nil(draft_part:find(session_context.ANSWER, 1, true), "the draft path answers it")
  end)

  it("names the inbox folder the session serves", function()
    at(inbox.dir(P) .. "/")
  end)

  it("gives the same text to a driver and a navigator", function()
    assert.are.equal(TEXT, session_context.build(linked("driver"), OPTS))
  end)

  it("gives nothing to an unlinked Claude, without a session, or for a session serving no project", function()
    assert.is_nil(session_context.build({ kind = "unlinked", sessions = linked().sessions }, OPTS))
    assert.is_nil(session_context.build({ kind = "none", sessions = {} }, OPTS))
    assert.is_nil(session_context.build(nil, OPTS))
    assert.is_nil(session_context.build(linked("navigator", false), OPTS))
    assert.is_nil(session_context.build(linked("navigator", "relative"), OPTS))
    assert.is_nil(session_context.build({ kind = "linked", sessions = {} }, OPTS))
  end)
end)
