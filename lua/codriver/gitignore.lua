---@brief Keep the message inbox out of git (c-9, locked: gitignore_mechanism).
---
---When codriver first queues a message it makes sure the project's own root
---`.gitignore` ignores `.codriver_messages/`, appending the entry (creating
---the file when there is none) and leaving every existing line byte-identical.
---An entry already there in any equivalent spelling means nothing is written,
---so later sends never add a duplicate.
---
---Pure: nothing touches `vim` at require time. The filesystem comes in through
---`opts`; the default reaches for `vim.uv` only when called. Never raises.

local inbox = require("codriver.inbox")

local M = {}

---The line codriver appends.
M.ENTRY = inbox.DIR .. "/"

-- Spellings that already ignore the folder at the repo root, once trimmed.
local EQUIVALENT = {
  [inbox.DIR] = true,
  [inbox.DIR .. "/"] = true,
  ["/" .. inbox.DIR] = true,
  ["/" .. inbox.DIR .. "/"] = true,
}

---The new `.gitignore` text with the inbox entry appended, or nil when the
---folder is already ignored.
---@param text string|nil the current contents; nil when there is no file
---@return string|nil
function M.ensure(text)
  if text == nil or text == "" then
    return M.ENTRY .. "\n"
  end
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local trimmed = line:match("^%s*(.-)%s*$")
    if EQUIVALENT[trimmed] then
      return nil
    end
  end
  local eol = text:find("\r\n", 1, true) and "\r\n" or "\n"
  if text:sub(-1) ~= "\n" then
    text = text .. eol
  end
  return text .. M.ENTRY .. eol
end

---@class CodriverGitignoreFs
---@field lstat fun(path: string): { type: string, mode: integer }|nil, string|nil, string|nil
---@field realpath fun(path: string): string|nil, string|nil
---@field read fun(path: string): string|nil, string|nil
---@field create fun(path: string, text: string, mode: integer): boolean|nil, string|nil, string|nil exclusive create; code "EEXIST" when taken
---@field chmod fun(path: string, mode: integer): boolean|nil, string|nil
---@field rename fun(from: string, to: string): boolean|nil, string|nil
---@field unlink fun(path: string): boolean|nil, string|nil
---@field pid (fun(): integer)|nil

---The default filesystem, over `vim.uv`. Built on first use, never at require.
---@return CodriverGitignoreFs
function M.default_fs()
  local uv = vim.uv or vim.loop
  local fs = {}

  function fs.lstat(path)
    local st, err, code = uv.fs_lstat(path)
    if not st then
      return nil, err, code
    end
    return { type = st.type, mode = st.mode % 4096 }
  end

  function fs.realpath(path)
    return uv.fs_realpath(path)
  end

  function fs.read(path)
    local fd, err = uv.fs_open(path, "r", 0)
    if not fd then
      return nil, err
    end
    local st, serr = uv.fs_fstat(fd)
    if not st then
      uv.fs_close(fd) -- read-only and already failing: the fstat error is the one to report
      return nil, serr
    end
    local data, rerr = uv.fs_read(fd, st.size, 0)
    uv.fs_close(fd) -- read-only: a failed close loses nothing
    if not data then
      return nil, rerr
    end
    return data
  end

  function fs.create(path, text, mode)
    local fd, err, code = uv.fs_open(path, "wx", mode)
    if not fd then
      return nil, err, code
    end
    local written, werr = uv.fs_write(fd, text, 0)
    local closed, cerr = uv.fs_close(fd)
    if written ~= #text or not closed then
      uv.fs_unlink(path) -- best effort: the temp is dot-prefixed and ignored by git anyway
      return nil, werr or cerr or ("short write to " .. path)
    end
    return true
  end

  function fs.chmod(path, mode)
    return uv.fs_chmod(path, mode)
  end

  function fs.rename(from, to)
    return uv.fs_rename(from, to)
  end

  function fs.unlink(path)
    return uv.fs_unlink(path)
  end

  function fs.pid()
    return uv.os_getpid()
  end

  return fs
end

---@param path string
---@return string
local function dirname(path)
  return path:match("^(.*)/[^/]*$") or "."
end

---Write `text` onto `target` atomically: a sibling temp carrying `mode`,
---renamed over the target.
---@param fs CodriverGitignoreFs
---@param target string
---@param text string
---@param mode integer
---@return boolean ok
---@return string|nil err
local function write_atomic(fs, target, text, mode)
  local pid = fs.pid and fs.pid() or 0
  local temp
  for n = 1, 100 do
    local candidate = string.format("%s/.gitignore.codriver-%d-%d.tmp", dirname(target), pid, n)
    local ok, err, code = fs.create(candidate, text, mode)
    if ok then
      temp = candidate
      break
    end
    if code ~= "EEXIST" then
      return false, "cannot write " .. candidate .. ": " .. tostring(err)
    end
  end
  if not temp then
    return false, "no free temp name beside " .. target
  end
  -- create's mode is filtered through the umask; set it outright.
  local chmodded, cerr = fs.chmod(temp, mode)
  if not chmodded then
    fs.unlink(temp) -- best effort, as below
    return false, "cannot set the mode of " .. temp .. ": " .. tostring(cerr)
  end
  local renamed, rerr = fs.rename(temp, target)
  if not renamed then
    fs.unlink(temp) -- best effort: a leftover dot-temp changes nothing git tracks
    return false, "cannot replace " .. target .. ": " .. tostring(rerr)
  end
  return true
end

---Make sure `<project_dir>/.gitignore` ignores the inbox folder.
---
---Creates the file when absent. Otherwise writes through a symlinked
---`.gitignore` onto its resolved target, keeping the link and the target's
---mode. Returns true and whether anything changed, or false and a reason.
---@param project_dir string
---@param opts table|nil `{ fs = CodriverGitignoreFs }`
---@return boolean ok
---@return boolean|string changed_or_reason
function M.ensure_file(project_dir, opts)
  local fs = (opts and opts.fs) or M.default_fs()
  local path = project_dir:gsub("/+$", "") .. "/.gitignore"

  local st, serr, scode = fs.lstat(path)
  if not st then
    if scode ~= "ENOENT" then
      return false, "cannot stat " .. path .. ": " .. tostring(serr)
    end
    -- An exclusive create, not temp + rename: a .gitignore that appears
    -- between the lstat and here is never clobbered. The entry is one short
    -- line, so there is no partial file worth hiding; the mode is the
    -- umask's, as for any new file.
    local created, cerr, ccode = fs.create(path, M.ensure(nil) --[[@as string]], 420)
    if created then
      return true, true
    end
    if ccode ~= "EEXIST" then
      return false, "cannot create " .. path .. ": " .. tostring(cerr)
    end
    -- Someone else created it meanwhile: fall through and append to theirs.
  end

  local target, perr = fs.realpath(path)
  if not target then
    return false, "cannot resolve " .. path .. ": " .. tostring(perr)
  end
  local tst, terr = fs.lstat(target)
  if not tst then
    return false, "cannot stat " .. target .. ": " .. tostring(terr)
  end
  if tst.type ~= "file" then
    return false, path .. " is not a regular file"
  end

  local text, rerr = fs.read(target)
  if not text then
    return false, "cannot read " .. target .. ": " .. tostring(rerr)
  end
  local updated = M.ensure(text)
  if not updated then
    return true, false
  end
  local ok, err = write_atomic(fs, target, updated, tst.mode)
  if not ok then
    return false, err --[[@as string]]
  end
  return true, true
end

return M
