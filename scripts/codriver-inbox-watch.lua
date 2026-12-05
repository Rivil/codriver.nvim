-- codriver's message-inbox watch. Claude is told at session start to keep
-- this running in the background (c-6), as exactly the string
-- codriver.inbox.watch_command() builds:
--
--   nvim --clean -l <plugin root>/scripts/codriver-inbox-watch.lua <project>/.codriver_messages
--
-- It polls the folder about once a second (locked: watch_command — no fswatch,
-- nothing to install) and exits 0 as soon as a message is pending, printing
-- the pending names oldest first, one per line (c-5). The exit is the signal:
-- Claude's background task completes, Claude reads the messages, answers,
-- deletes them and runs this again.
--
-- What counts as pending is codriver.inbox.pending(): a non-dot `*.md`
-- regular file directly in the folder. A temp or lock mid-write, a reply under
-- replies/ and anything else never wake it (c-11).
--
-- A folder that does not exist yet is simply empty: the watch keeps polling,
-- because the first message codriver queues creates it.

local POLL_MS = 1000

local script = vim.fn.resolve(debug.getinfo(1, "S").source:sub(2))
local plugin_root = vim.fn.fnamemodify(script, ":p:h:h")
package.path = plugin_root .. "/lua/?.lua;" .. plugin_root .. "/lua/?/init.lua;" .. package.path

local inbox = require("codriver.inbox")

local folder = _G.arg and _G.arg[1]
if type(folder) ~= "string" or folder == "" then
  io.stderr:write("usage: nvim --clean -l codriver-inbox-watch.lua <inbox folder>\n")
  os.exit(2, true)
end

local reported
while true do
  local names, err = inbox.pending(folder)
  if #names > 0 then
    io.write(table.concat(names, "\n"), "\n")
    io.stdout:flush()
    os.exit(0, true)
  end
  -- An unreadable folder is said once, not every second; the watch keeps
  -- going, since a permissions fix should not need Claude to re-arm it.
  if err and err ~= reported then
    io.stderr:write("codriver-inbox-watch: ", err, "\n")
    reported = err
  end
  -- vim.wait, not uv.sleep: it keeps Neovim's event loop turning, so a
  -- SIGTERM (Claude stopping the background task) ends the watch instead of
  -- being queued behind a blocking sleep forever.
  vim.wait(POLL_MS)
end
