-- The unlinked-Claude notification, end to end — run under real Neovim by
-- `mise run test-nvim`, or alone:
--
--   nvim --clean --headless -l tests/nvim/unlinked_notify_check.lua
--
-- This process plays the live codriver Neovim: its own session record (its
-- pid, its own RPC address) is written into the sandboxed state dir, and the
-- real hook subprocess connects back into it. Arrival is established by
-- observing vim.notify here — the whole chain of hook -> RPC -> nvim_exec_lua
-- -> codriver.hook.notify -> vim.notify — never by reading the hook's stdout.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

local decision = require("codriver.hook.decision")
local notify = require("codriver.hook.notify")
local state = require("codriver.hook.state")

local NOTE = decision.UNLINKED_NOTE
local HOOK = harness.repo_root .. "/scripts/codriver-hook.lua"
local STATE_DIR = state.dir()
vim.fn.mkdir(STATE_DIR, "p", tonumber("700", 8))

vim.fn.mkdir(harness.sandbox_root .. "/work/app/sub", "p")
local P = (vim.fn.resolve(harness.sandbox_root .. "/work/app"):gsub("/+$", ""))
local SUB = P .. "/sub"
local IN_SUB = { CLAUDE_PROJECT_DIR = SUB }

local ADDRESS = vim.v.servername
harness.expect(
  type(ADDRESS) == "string" and ADDRESS ~= "",
  "this headless check has no servername for the hook subprocess to notify"
)
local PID = vim.uv.os_getpid()

---A pid with no process behind it, proven rather than assumed.
---@return integer
local function dead_pid()
  for candidate = 999999, 900000, -1 do
    if vim.uv.kill(candidate, 0) ~= 0 then
      return candidate
    end
  end
  harness.fail("could not find a dead pid")
  return 0
end

local function clear_records()
  for _, name in ipairs(vim.fn.readdir(STATE_DIR)) do
    vim.fn.delete(STATE_DIR .. "/" .. name)
  end
  harness.expect_eq(#vim.fn.readdir(STATE_DIR), 0, "clear_records() left records in " .. STATE_DIR)
end

---Write a schema-1 record. A field set to false is left out entirely.
---@param pid integer
---@param fields table
---@return string path
local function record(pid, fields)
  local rec = { schema = 1, pid = pid, role = "navigator", project_dir = P, address = ADDRESS }
  for key, value in pairs(fields) do
    if value == false then
      rec[key] = nil
    else
      rec[key] = value
    end
  end
  local path = ("%s/%d.json"):format(STATE_DIR, pid)
  harness.write(path, vim.json.encode(rec))
  return path
end

---harness.run_hook() rebuilt on vim.system()'s async form plus vim.wait(), as
---in enforcement_notify_check.lua: an RPC connection the hook opens back into
---this process is never accepted while this process is blocked in :wait().
---@param payload table
---@param env table|nil
---@return string|nil reason the deny reason, nil when allowed
local function run(name, payload, env)
  local done, obj = false, nil
  vim.system({ "nvim", "--clean", "-l", HOOK }, {
    text = true,
    env = env,
    stdin = vim.json.encode(payload),
  }, function(result)
    obj = result
    done = true
  end)
  vim.wait(10000, function()
    return done
  end, 20)
  harness.expect(done, "%s: the hook subprocess did not complete within the 10s budget", name)
  harness.expect_eq(obj.code, 0, name .. ": the hook must exit 0 (stderr: " .. tostring(obj.stderr) .. ")")
  if obj.stdout == "" then
    return nil
  end
  local ok, doc = pcall(vim.json.decode, obj.stdout)
  harness.expect(
    ok and type(doc) == "table" and type(doc.hookSpecificOutput) == "table",
    "%s: stdout must be empty or exactly one JSON document, got %s",
    name,
    obj.stdout
  )
  return doc.hookSpecificOutput.permissionDecisionReason or ""
end

local function edit(session_id)
  return { tool_name = "Edit", tool_input = { file_path = SUB .. "/x.lua" }, session_id = session_id }
end

-- vim.notify itself is stubbed, not notify.unlinked, so the whole chain is
-- proven — the thing the user actually sees.
local notifications = {}
local real_notify = vim.notify
vim.notify = function(msg, level)
  table.insert(notifications, { msg = msg, level = level })
end

---Give already-delivered RPC messages a chance to run through this process's
---event loop. The hook has fully exited by now (run() waited for it).
local function settle()
  vim.wait(300, function()
    return false
  end, 20)
end

local function count(needle)
  local n = 0
  for _, sent in ipairs(notifications) do
    if sent.msg:find(needle, 1, true) then
      n = n + 1
    end
  end
  return n
end

local function reset()
  settle()
  notifications = {}
  notify._reset()
end

-- 1. Three denied calls from one Claude session: one notification, and none of
-- the per-call "was blocked on" refusals.
reset()
clear_records()
record(PID, {})
for i = 1, 3 do
  local reason = run("navigator deny " .. i, edit("s1"), IN_SUB)
  harness.expect(reason ~= nil, "navigator deny %d: expected a deny", i)
  harness.expect_contains(reason, NOTE, "navigator deny " .. i .. ": the deny must carry UNLINKED_NOTE")
end
settle()
harness.expect_eq(count("not linked"), 1, "three calls from one Claude session must notify exactly once")
harness.expect_eq(count("was blocked on"), 0, "an unlinked deny must not also send the per-call refused() notice")
harness.expect(
  notifications[1] and notifications[1].level >= vim.log.levels.WARN,
  "the unlinked notification must be at WARN or above"
)

-- 2. A second Claude session is new information.
run("navigator deny, second session", edit("s2"), IN_SUB)
settle()
harness.expect_eq(count("not linked"), 2, "a call from a second Claude session must notify again")

-- 3. Detection, not refusal: a driver match notifies once too.
reset()
clear_records()
record(PID, { role = "driver" })
local driver_reason = run("driver match", edit("s3"), IN_SUB)
harness.expect(driver_reason == nil, "a driver match must allow")
run("driver match again", edit("s3"), IN_SUB)
settle()
harness.expect_eq(count("not linked"), 1, "a driver match must notify once per Claude session")

-- 4. c-4: nothing live for the project, nothing said.
reset()
clear_records()
run("no record", edit("s4"), IN_SUB)
record(dead_pid(), {})
run("dead-pid record", edit("s4"), IN_SUB)
clear_records()
record(PID, { project_dir = false })
run("record without project_dir", edit("s4"), IN_SUB)
settle()
harness.expect_eq(#notifications, 0, "no live matching session must produce no notification at all")

-- 5. c-6: a linked call never produces the unlinked notification.
reset()
clear_records()
local own = record(PID, {})
local linked_reason = run("linked navigator", edit("s5"), { CLAUDE_PROJECT_DIR = SUB, CODRIVER_STATE_FILE = own })
harness.expect(linked_reason ~= nil, "a linked navigator must deny Edit")
settle()
harness.expect_eq(count("not linked"), 0, "a linked call must never produce the unlinked notification")

-- 6. A receiving Neovim running an older codriver whose notify module has no
-- unlinked(). A failed notification leaves no trace in the receiving Neovim
-- (no v:errmsg, no message, no log line — verified by experiment), so "raises
-- nothing" cannot be observed directly. What can be: the decision is
-- unchanged, the hook exits 0, this process still answers, and — with
-- `unlinked` replaced by a callable that is not a function — the hook's guard
-- skips it rather than calling whatever happens to be there.
reset()
clear_records()
record(PID, {})
local real_module = package.loaded["codriver.hook.notify"]
local reached = false
package.loaded["codriver.hook.notify"] = { refused = real_module.refused }
local old_reason = run("receiver without unlinked()", edit("s6"), IN_SUB)
settle()
package.loaded["codriver.hook.notify"] = {
  refused = real_module.refused,
  unlinked = setmetatable({}, {
    __call = function()
      reached = true
    end,
  }),
}
local callable_reason = run("receiver with a non-function unlinked", edit("s7"), IN_SUB)
settle()
package.loaded["codriver.hook.notify"] = real_module

harness.expect(old_reason ~= nil, "a receiver without unlinked() must not change the decision")
harness.expect_contains(old_reason, NOTE, "a receiver without unlinked() must leave the unlinked deny intact")
harness.expect(callable_reason ~= nil, "a receiver with a non-function unlinked must not change the decision")
harness.expect(not reached, "the hook called a notify.unlinked that is not a function — the guard is missing")
harness.expect_eq(#notifications, 0, "a receiver without a usable unlinked() must not notify")
harness.expect_eq(vim.api.nvim_eval("1 + 1"), 2, "this Neovim must still answer after the notification")

clear_records()
vim.notify = real_notify

harness.ok(
  "an unlinked Claude is announced once per Claude session in every matched Neovim — on denies and on a driver "
    .. "match alike, never alongside per-call refusals, never for a linked call or when nothing live matches, and "
    .. "a receiver without notify.unlinked() leaves the decision untouched"
)
