---@brief Claude's answers, carried back into Neovim (c-16).
---
---Claude writes its answer to a message as
---`<project>/.codriver_messages/replies/<message name>.reply.md`. A poller
---picks each one up, appends it to a sink (the reply buffer :CodriverReplies
---shows) under a header naming the message it answers, says so with a
---notification that never moves focus, and deletes the file.
---
---A reply is read only once two consecutive polls see the same size and
---mtime: Claude's Write may still be filling it, and a partial reply must
---never be read. Only a regular file with a reply's name counts — a symlink,
---a directory, a dot-prefixed temp or anything else is never read or deleted.
---
---The same poll watches the pending-message count and reports each change
---through `on_pending`, so one timer drives both reply ingestion and the
---winbar repaint.
---
---Pure on the tick path: the filesystem, sink and notify come in through
---`new()`, and only start() reaches for a real timer.

local inbox = require("codriver.inbox")

local M = {}

---How often the poller runs. Two equal sightings are needed before a reply is
---read, so a reply lands within 2 * INTERVAL_MS of its last byte (c-16's 2 s).
M.INTERVAL_MS = 400

---@class CodriverRepliesFs: CodriverInboxFs
---@field read fun(path: string): string|nil, string|nil

---@class CodriverRepliesOpts
---@field dir string the inbox folder, as inbox.dir() returns it
---@field sink fun(lines: string[]) receives each reply block, header first
---@field notify fun(message: string, level: integer)
---@field on_pending (fun(count: integer))|nil called when the pending-message count changes
---@field fs CodriverRepliesFs|nil defaults to M.default_fs()
---@field sent (fun(name: string): string|nil)|nil the text queued under a message name; defaults to inbox.sent

---@class CodriverRepliesWatcher
---@field dir string
---@field fs CodriverRepliesFs
---@field sink fun(lines: string[])
---@field notify fun(message: string, level: integer)
---@field on_pending fun(count: integer)
---@field sent fun(name: string): string|nil
---@field seen table<string, string> reply name -> last observed "size:mtime"
---@field consumed table<string, boolean> appended, but the file could not be deleted
---@field warned table<string, boolean> reply names whose read failure was already reported
---@field problems table<string, boolean> standing listing/stat/count failures already reported
---@field pending_count integer

---The inbox filesystem plus a whole-file read. Built on first use.
---@return CodriverRepliesFs
function M.default_fs()
  local fs = inbox.default_fs() --[[@as CodriverRepliesFs]]
  local uv = vim.uv or vim.loop

  -- Sub-second mtime: two writes within one second must not look stable.
  function fs.lstat(path)
    local st, err, code = uv.fs_lstat(path)
    if not st then
      return nil, err, code
    end
    return { type = st.type, mtime = st.mtime.sec + st.mtime.nsec / 1e9, size = st.size }
  end

  -- Reads only the regular file lstat saw at `path`: fs_open follows a
  -- symlink, so one swapped in after tick()'s type check would otherwise
  -- have its target read. The opened file must be the same inode lstat named.
  function fs.read(path)
    local before, lerr = uv.fs_lstat(path)
    if not before then
      return nil, lerr
    end
    if before.type ~= "file" then
      return nil, path .. " is not a regular file"
    end
    local fd, err = uv.fs_open(path, "r", 0)
    if not fd then
      return nil, err
    end
    -- Closes below are on a read-only descriptor: a close failure loses no
    -- data, and the read's own result is what the caller acts on.
    local st, serr = uv.fs_fstat(fd)
    if not st then
      uv.fs_close(fd)
      return nil, serr
    end
    if st.ino ~= before.ino or st.dev ~= before.dev then
      uv.fs_close(fd)
      return nil, path .. " changed while it was being opened"
    end
    -- One fs_read may return fewer bytes than asked: read until st.size bytes
    -- or end of file, so a short read never passes for the whole reply.
    local chunks, got = {}, 0
    while got < st.size do
      local data, rerr = uv.fs_read(fd, st.size - got, got)
      if not data then
        uv.fs_close(fd)
        return nil, rerr
      end
      if data == "" then
        break
      end
      chunks[#chunks + 1] = data
      got = got + #data
    end
    uv.fs_close(fd)
    if got ~= st.size then
      return nil, path .. " shrank while it was being read"
    end
    return table.concat(chunks)
  end

  return fs
end

---@param text string
---@return string[]
local function split_lines(text)
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\r?\n") do
    lines[#lines + 1] = line
  end
  -- A trailing newline ends the last line; it does not start another.
  if #lines > 0 and lines[#lines] == "" and text:sub(-1) == "\n" then
    lines[#lines] = nil
  end
  return lines
end

---The block a reply is appended as: a header naming the message it answers
---(and the text that was queued, when this Neovim queued it), then the reply.
---@param message string
---@param queued string|nil
---@param reply string
---@return string[]
function M.block(message, queued, reply)
  local lines = { "## Reply to " .. message }
  if queued then
    for _, line in ipairs(split_lines(queued)) do
      lines[#lines + 1] = "> " .. line
    end
  end
  lines[#lines + 1] = ""
  for _, line in ipairs(split_lines(reply)) do
    lines[#lines + 1] = line
  end
  lines[#lines + 1] = ""
  return lines
end

---Build a watcher over one inbox folder.
---@param opts CodriverRepliesOpts
---@return CodriverRepliesWatcher
function M.new(opts)
  return {
    dir = opts.dir,
    fs = opts.fs or M.default_fs(),
    sink = opts.sink,
    notify = opts.notify,
    on_pending = opts.on_pending or function() end,
    sent = opts.sent or inbox.sent,
    seen = {},
    consumed = {},
    warned = {},
    problems = {},
    pending_count = 0,
  }
end

---Read, append and delete one stable reply.
---@param w CodriverRepliesWatcher
---@param name string the reply file's name
---@param message string the message it answers
---@param path string
local function ingest(w, name, message, path)
  local text, rerr = w.fs.read(path)
  if not text then
    if not w.warned[name] then
      w.warned[name] = true
      w.notify(("codriver: cannot read Claude's reply %s: %s"):format(path, tostring(rerr)), vim.log.levels.WARN)
    end
    return
  end

  w.sink(M.block(message, w.sent(message), text))
  w.notify(("codriver: Claude replied to %s — :CodriverReplies to read it"):format(message), vim.log.levels.INFO)

  local removed, uerr = w.fs.unlink(path)
  if not removed then
    -- Appended already: remember it, so a file that will not go away is
    -- never appended twice, and say so once.
    w.consumed[name] = true
    w.notify(
      ("codriver: could not delete Claude's reply %s after reading it: %s"):format(path, tostring(uerr)),
      vim.log.levels.WARN
    )
  end
end

---Say `message` at WARN once while the problem keyed `key` persists; the
---caller clears `w.problems[key]` once it is gone, so a recurrence is said again.
---@param w CodriverRepliesWatcher
---@param key string
---@param message string
local function warn_once(w, key, message)
  if not w.problems[key] then
    w.problems[key] = true
    w.notify(message, vim.log.levels.WARN)
  end
end

---Ingest every reply seen stable since the last poll.
---@param w CodriverRepliesWatcher
local function scan_replies(w)
  local replies_dir = inbox.replies_dir(w.dir)
  local names, lerr, lcode = w.fs.readdir(replies_dir)
  if not names then
    if lcode == "ENOENT" then
      -- No replies folder: Claude has not answered anything yet.
      names = {}
    else
      -- An unreadable listing says nothing about what is there: leave the
      -- tracking tables alone, or a reply that could not be deleted would be
      -- appended again once the listing works.
      warn_once(w, "listing", ("codriver: cannot list %s: %s"):format(replies_dir, tostring(lerr)))
      return
    end
  end
  w.problems.listing = nil
  table.sort(names)

  local listed = {}
  for _, name in ipairs(names) do
    listed[name] = true
    local message = name:sub(1, 1) ~= "." and inbox.message_for_reply(name) or nil
    if message and not w.consumed[name] then
      local path = replies_dir .. "/" .. name
      local st, serr, scode = w.fs.lstat(path)
      if st then
        w.problems["stat:" .. name] = nil
      end
      if st and st.type == "file" then
        local observed = tostring(st.size) .. ":" .. tostring(st.mtime)
        if w.seen[name] == observed then
          w.seen[name] = nil
          ingest(w, name, message, path)
        else
          w.seen[name] = observed
        end
      elseif st or scode == "ENOENT" then
        -- Not a regular file, or deleted between the listing and the look:
        -- nothing to read either way.
        w.seen[name] = nil
      else
        warn_once(w, "stat:" .. name, ("codriver: cannot stat %s: %s"):format(path, tostring(serr)))
      end
    end
  end

  -- Forget what is gone, so a later reply under the same name starts afresh.
  for _, tbl in ipairs({ w.seen, w.consumed, w.warned }) do
    for name in pairs(tbl) do
      if not listed[name] then
        tbl[name] = nil
      end
    end
  end
  for key in pairs(w.problems) do
    local name = key:match("^stat:(.*)$")
    if name and not listed[name] then
      w.problems[key] = nil
    end
  end
end

---One poll: ingest every reply seen stable since the last poll, then report a
---changed pending-message count.
---@param w CodriverRepliesWatcher
function M.tick(w)
  scan_replies(w)

  local pending, perr = inbox.pending(w.dir, { fs = w.fs })
  if perr then
    -- What could be read is not the count: keep the last one rather than
    -- report a folder that cannot be listed as empty.
    warn_once(w, "pending", "codriver: cannot count Claude's pending messages: " .. perr)
    return
  end
  w.problems.pending = nil
  if #pending ~= w.pending_count then
    w.pending_count = #pending
    w.on_pending(#pending)
  end
end

-- The one running poller: a Neovim serves one project at a time.
local active = nil

---Start polling an inbox folder, replacing any poller already running.
---
---A timer that cannot be created or started is said once at WARN and leaves
---no poller running, so running() never claims a poll that is not happening.
---@param opts CodriverRepliesOpts|table also `new_timer` (defaults to vim.uv.new_timer) and `schedule_wrap` (defaults to vim.schedule_wrap)
---@return CodriverRepliesWatcher|nil watcher
---@return string|nil err why no poller is running
function M.start(opts)
  M.stop()
  local w = M.new(opts)
  local new_timer = opts.new_timer or function()
    return (vim.uv or vim.loop).new_timer()
  end
  local schedule_wrap = opts.schedule_wrap or vim.schedule_wrap

  local function fail(err)
    local msg = "codriver: cannot watch for Claude's replies: " .. tostring(err)
    w.notify(msg, vim.log.levels.WARN)
    return nil, msg
  end

  local timer, terr = new_timer()
  if not timer then
    return fail(terr or "no timer")
  end
  local ok, serr = timer:start(
    0,
    M.INTERVAL_MS,
    schedule_wrap(function()
      M.tick(w)
    end)
  )
  if not ok then
    if timer.close then
      timer:close()
    end
    return fail(serr or "timer did not start")
  end
  active = { timer = timer, watcher = w }
  return w
end

---Stop the running poller, if any.
function M.stop()
  if not active then
    return
  end
  -- stop()'s result is not checked: close() below cancels the timer whether
  -- or not stop() did, and the poller is forgotten either way.
  active.timer:stop()
  if active.timer.close then
    active.timer:close()
  end
  active = nil
end

---Whether a poller is running.
---@return boolean
function M.running()
  return active ~= nil
end

return M
