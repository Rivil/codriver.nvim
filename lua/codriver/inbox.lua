---@brief The message inbox: how codriver queues text for a Claude it cannot type into.
---
---Neovim and the hook scripts share this one module, so every reader agrees on
---the folder and the shape of a name (locked: message_file_format):
---
---  <project>/.codriver_messages/<UTC yyyymmddTHHMMSS>-<4-digit seq>.md
---  <project>/.codriver_messages/<UTC yyyymmddTHHMMSS>-<4-digit seq>.draft.md
---  <project>/.codriver_messages/replies/<message name>.reply.md
---
---A message is written to a dot-prefixed temp and renamed into place, and its
---`<stamp>-<seq>` stem is reserved with an O_EXCL `.<stem>.lock`, so only a
---non-dot `*.md` regular file directly in the folder ever counts as pending:
---Claude never sees a partial message (c-11), and two writes never land on the
---same name (c-12).
---
---Pure: nothing touches `vim` at require time. The filesystem and clock come in
---through `opts`; the default filesystem reaches for `vim.uv` only when called.

local M = {}

---The inbox folder's name, directly under the project root.
M.DIR = ".codriver_messages"

---The subfolder Claude writes its answers into.
M.REPLIES = "replies"

---A lock older than this many seconds is left over from a crashed write.
M.STALE_LOCK = 60

---The highest sequence number a name can carry within one second.
M.MAX_SEQ = 9999

---@class CodriverInboxStat
---@field type "file"|"directory"|"link"|string
---@field mtime number seconds since the epoch
---@field size number|nil

---@class CodriverInboxFs
---@field mkdir_p fun(path: string): boolean|nil, string|nil
---@field create fun(path: string, text: string): boolean|nil, string|nil, string|nil exclusive create; third value "EEXIST" when the path is taken
---@field rename fun(from: string, to: string): boolean|nil, string|nil
---@field unlink fun(path: string): boolean|nil, string|nil
---@field lstat fun(path: string): CodriverInboxStat|nil, string|nil, string|nil nil + err + code on failure; code "ENOENT" when nothing is there
---@field readdir fun(path: string): string[]|nil, string|nil, string|nil names directly in `path`; nil + err + code on failure
---@field now fun(): number seconds since the epoch
---@field pid (fun(): number)|nil

-- What this Neovim queued, by message name, so a reply can be headed by the
-- text it answers.
local sent_text = {}

-- The last stem this process reserved, so a message sent after Claude deleted
-- an earlier one in the same second still sorts after everything sent before.
local last_stamp, last_seq = nil, 0

-- Distinguishes temps written by this process within one second.
local temp_counter = 0

---The default filesystem, over `vim.uv`. Built on first use, never at require.
---@return CodriverInboxFs
function M.default_fs()
  local uv = vim.uv or vim.loop
  local fs = {}

  function fs.mkdir_p(path)
    local built = path:sub(1, 1) == "/" and "" or "."
    for part in path:gmatch("[^/]+") do
      built = built .. "/" .. part
      local st = uv.fs_stat(built)
      if not st then
        local ok, err, code = uv.fs_mkdir(built, 493)
        if not ok and code ~= "EEXIST" then
          return nil, err
        end
      elseif st.type ~= "directory" then
        return nil, built .. " is not a directory"
      end
    end
    return true
  end

  function fs.create(path, text)
    local fd, err, code = uv.fs_open(path, "wx", 420)
    if not fd then
      return nil, err, code
    end
    local written, werr = uv.fs_write(fd, text, 0)
    local closed, cerr = uv.fs_close(fd)
    if written ~= #text or not closed then
      -- Best effort: a leftover dot-prefixed temp never counts as pending, and
      -- the next write's stale sweep reclaims it.
      uv.fs_unlink(path)
      if written ~= #text then
        return nil, werr or ("short write to " .. path)
      end
      return nil, "cannot close " .. path .. ": " .. tostring(cerr)
    end
    return true
  end

  function fs.rename(from, to)
    return uv.fs_rename(from, to)
  end

  function fs.unlink(path)
    return uv.fs_unlink(path)
  end

  function fs.lstat(path)
    local st, err, code = uv.fs_lstat(path)
    if not st then
      return nil, err, code
    end
    return { type = st.type, mtime = st.mtime.sec, size = st.size }
  end

  function fs.readdir(path)
    local handle, err, code = uv.fs_scandir(path)
    if not handle then
      return nil, err, code
    end
    local names = {}
    while true do
      -- nil, nil at the end of the listing; nil, err, code on a failure.
      local name, nerr, ncode = uv.fs_scandir_next(handle)
      if not name then
        if nerr then
          return nil, nerr, ncode
        end
        break
      end
      names[#names + 1] = name
    end
    return names
  end

  function fs.now()
    return os.time()
  end

  function fs.pid()
    return uv.os_getpid()
  end

  return fs
end

---@param opts table|nil
---@return CodriverInboxFs
local function fs_of(opts)
  return (opts and opts.fs) or M.default_fs()
end

---The inbox folder for a project root.
---@param project_dir string
---@return string
function M.dir(project_dir)
  local root = project_dir:gsub("/+$", "")
  return root .. "/" .. M.DIR
end

---The replies subfolder of an inbox folder.
---@param dir string the inbox folder, as M.dir returns it
---@return string
function M.replies_dir(dir)
  return dir .. "/" .. M.REPLIES
end

---The `yyyymmddTHHMMSS` stamp for a time, always in UTC.
---@param now number|integer[] seconds since the epoch, or UTC `{ year, month, day, hour, min, sec }`
---@return string
function M.stamp(now)
  if type(now) == "table" then
    return string.format("%04d%02d%02dT%02d%02d%02d", now[1], now[2], now[3], now[4], now[5], now[6])
  end
  return os.date("!%Y%m%dT%H%M%S", now) --[[@as string]]
end

---A message file name.
---@param now number|integer[] see M.stamp
---@param seq integer 1..M.MAX_SEQ
---@param draft boolean|nil
---@return string
function M.name(now, seq, draft)
  return string.format("%s-%04d%s", M.stamp(now), seq, draft and ".draft.md" or ".md")
end

---Whether a message name is a draft (`:CodriverSendText!`).
---@param name string
---@return boolean
function M.is_draft(name)
  return name:match("%.draft%.md$") ~= nil
end

---The reply file name Claude writes for a message.
---@param message string
---@return string
function M.reply_name(message)
  return message .. ".reply.md"
end

---The message a reply file answers, or nil when the name is not a reply's.
---@param reply string
---@return string|nil
function M.message_for_reply(reply)
  return reply:match("^(.+%.md)%.reply%.md$")
end

---The text this Neovim queued under a message name, or nil.
---@param name string
---@return string|nil
function M.sent(name)
  return sent_text[name]
end

---Whether a name counts as a pending message: non-dot, ending in `.md`.
---@param name string
---@return boolean
local function message_like(name)
  return name:sub(1, 1) ~= "." and name:match("%.md$") ~= nil
end

---The pending messages, oldest first: non-dot `*.md` regular files directly
---in the folder. Temps, locks, the replies subfolder and anything else never
---count. A missing folder has none.
---
---The second value is nil unless the folder (or an entry in it) exists but
---could not be read: the list is then what could be read, and the caller
---decides how to surface the error.
---@param dir string
---@param opts table|nil `{ fs = CodriverInboxFs }`
---@return string[] names
---@return string|nil err
function M.pending(dir, opts)
  local fs = fs_of(opts)
  local out = {}
  local names, err, code = fs.readdir(dir)
  if not names then
    if code == "ENOENT" then
      return out
    end
    return out, "cannot list " .. dir .. ": " .. tostring(err)
  end
  local first_err
  for _, name in ipairs(names) do
    if message_like(name) then
      local st, serr, scode = fs.lstat(dir .. "/" .. name)
      if st then
        if st.type == "file" then
          out[#out + 1] = name
        end
      elseif scode ~= "ENOENT" and not first_err then
        -- ENOENT: Claude deleted it between the listing and the look, so it
        -- is answered, not pending.
        first_err = "cannot stat " .. dir .. "/" .. name .. ": " .. tostring(serr)
      end
    end
  end
  -- Every codriver name has a fixed-width stem, so a byte sort is send order.
  table.sort(out)
  return out, first_err
end

---Whether anything is at `path`: true, false (ENOENT only), or nil + err
---when the answer is unknown. A stem is free only on a definite false.
---@param fs CodriverInboxFs
---@param path string
---@return boolean|nil
---@return string|nil
local function exists(fs, path)
  local st, err, code = fs.lstat(path)
  if st then
    return true
  end
  if code == "ENOENT" then
    return false
  end
  return nil, "cannot stat " .. path .. ": " .. tostring(err)
end

---Unlink locks and temps a crashed write left behind more than
---M.STALE_LOCK seconds ago.
---
---Best effort throughout: an unreadable folder skips the sweep (the lock
---create that follows surfaces a real fault), and a lock that cannot be
---unlinked only makes write() skip its seq — it never overwrites anything.
---@param fs CodriverInboxFs
---@param dir string
---@param now number
local function sweep_stale(fs, dir, now)
  for _, name in ipairs(fs.readdir(dir) or {}) do
    if name:sub(1, 1) == "." and (name:match("%.lock$") or name:match("%.tmp$")) then
      local st = fs.lstat(dir .. "/" .. name)
      if st and st.type == "file" and now - st.mtime > M.STALE_LOCK then
        fs.unlink(dir .. "/" .. name)
      end
    end
  end
end

---Write `text` as a dot-prefixed temp; returns its path.
---@param fs CodriverInboxFs
---@param dir string
---@param stamp string
---@param text string
---@return string|nil path
---@return string|nil err
local function write_temp(fs, dir, stamp, text)
  local pid = fs.pid and fs.pid() or 0
  for _ = 1, 100 do
    temp_counter = temp_counter + 1
    local path = string.format("%s/.%s-%d-%d.tmp", dir, stamp, pid, temp_counter)
    local ok, err, code = fs.create(path, text)
    if ok then
      return path
    end
    if code ~= "EEXIST" then
      return nil, err or ("cannot write " .. path)
    end
  end
  return nil, "no free temp name in " .. dir
end

---Queue a message: write it under a fresh name in `dir`, atomically.
---
---Returns true and the message name once the file is renamed into place;
---false and a reason otherwise, with nothing non-dot left behind.
---@param dir string the inbox folder
---@param text string
---@param opts table|nil `{ draft = boolean, fs = CodriverInboxFs }`
---@return boolean ok
---@return string name_or_reason
function M.write(dir, text, opts)
  local fs = fs_of(opts)
  local draft = opts and opts.draft or false

  local made, merr = fs.mkdir_p(dir)
  if not made then
    return false, "cannot create " .. dir .. ": " .. tostring(merr)
  end

  local now = fs.now()
  sweep_stale(fs, dir, now)

  local stamp = M.stamp(now)
  local temp, terr = write_temp(fs, dir, stamp, text)
  if not temp then
    return false, tostring(terr)
  end

  -- Cleanup unlinks of the lock and temp below are best effort: both names
  -- are dot-prefixed, so a leftover never counts as pending, and the next
  -- write's stale sweep reclaims it after M.STALE_LOCK seconds.
  local start = (stamp == last_stamp) and (last_seq + 1) or 1
  for seq = start, M.MAX_SEQ do
    local stem = string.format("%s-%04d", stamp, seq)
    local lock = dir .. "/." .. stem .. ".lock"
    local locked, lerr, lcode = fs.create(lock, "")
    if locked then
      -- The stem is free only when both names are definitely absent: an
      -- lstat error other than ENOENT aborts rather than risk renaming over
      -- a message.
      local taken, xerr = exists(fs, dir .. "/" .. stem .. ".md")
      if taken == false then
        taken, xerr = exists(fs, dir .. "/" .. stem .. ".draft.md")
      end
      if taken == nil then
        fs.unlink(lock)
        fs.unlink(temp)
        return false, tostring(xerr)
      elseif taken then
        fs.unlink(lock)
      else
        local name = M.name(now, seq, draft)
        local renamed, rerr = fs.rename(temp, dir .. "/" .. name)
        fs.unlink(lock)
        if not renamed then
          fs.unlink(temp)
          return false, "cannot queue " .. name .. ": " .. tostring(rerr)
        end
        last_stamp, last_seq = stamp, seq
        sent_text[name] = text
        return true, name
      end
    elseif lcode ~= "EEXIST" then
      fs.unlink(temp)
      return false, "cannot reserve " .. stem .. ": " .. tostring(lerr)
    end
  end

  fs.unlink(temp)
  return false, "no free message name left in " .. stamp
end

---The watch script, relative to the plugin root.
M.WATCH_SCRIPT = "scripts/codriver-inbox-watch.lua"

---The plugin root this module was loaded from, symlinks resolved when a
---realpath is at hand. Neovim and the hook scripts must agree on it to the
---byte: the hook allows the watch command by exact string (locked:
---watch_command), and a plugin reached through a symlinked runtimepath entry
---would otherwise name the script two ways.
---@param realpath (fun(path: string): string|nil)|nil defaults to vim.uv.fs_realpath when there is one
---@return string
function M.plugin_root(realpath)
  local source = debug.getinfo(1, "S").source:gsub("^@", "")
  if source:sub(1, 1) ~= "/" then
    source = (os.getenv("PWD") or ".") .. "/" .. source
  end
  -- <root>/lua/codriver/inbox.lua
  local root = source:gsub("/[^/]+$", ""):gsub("/[^/]+$", ""):gsub("/[^/]+$", "")
  if realpath == nil and type(vim) == "table" then
    local uv = vim.uv or vim.loop
    realpath = uv and uv.fs_realpath
  end
  local resolved = realpath and realpath(root)
  return resolved or root
end

---Quote `s` for sh only when it needs it, so a plain path reads plainly.
---@param s string
---@return string
local function shell_quote(s)
  if s ~= "" and not s:find("[^%w%._/%-]") then
    return s
  end
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

---The one command Claude is told to run to wait for a message, and the one
---string the hook allows for it (c-5).
---@param project_dir string
---@param opts table|nil `{ root = string }` the plugin root; defaults to M.plugin_root()
---@return string
function M.watch_command(project_dir, opts)
  local root = (opts and opts.root) or M.plugin_root()
  return table.concat({
    "nvim",
    "--clean",
    "-l",
    shell_quote(root .. "/" .. M.WATCH_SCRIPT),
    shell_quote(M.dir(project_dir)),
  }, " ")
end

---Forget the in-process state (sent texts, the last reserved stem). For tests.
function M._reset()
  sent_text = {}
  last_stamp, last_seq = nil, 0
  temp_counter = 0
end

return M
