local M = {}

local last_notified = {}
-- Claude session ids already announced by unlinked(), for the life of this
-- Neovim. A set, never a time window: one unlinked Claude is one notification.
local unlinked_seen = {}
function M._reset()
  last_notified = {}
  unlinked_seen = {}
end
---@class CodriverRefusal
---@field tool string Name of the tool whose call was blocked
---@field path string Path the call would have written to.

local function one_line(value)
  return (value:gsub("%c", " "))
end

---Announce a refused write in the editor.
---
---Called over RPC by the hook process, so the payload is untrusted data
---from another process rather than something this plugin constructed.
---@param payload CodriverRefusal
---@param now? fun(): integer Monotonic milliseconds. Defaults to vim.uv.now().
function M.refused(payload, now)
  payload = type(payload) == "table" and payload or {}
  local tool = type(payload.tool) == "string" and one_line(payload.tool) or "unknown"
  local path = type(payload.path) == "string" and one_line(payload.path) or "unknown"
  local msg = ("codriver tool %s was blocked on %s"):format(tool, path)
  now = now or vim.uv.now
  local key = tool .. "\0" .. path
  local at = now()
  if last_notified[key] and at - last_notified[key] < 1000 then
    return
  end
  last_notified[key] = at
  vim.notify(msg, vim.log.levels.WARN)
end

-- Long enough to tell two Claude sessions apart, short enough that a hostile
-- session_id cannot turn the notification into a wall.
local MAX_SESSION_ID = 64

---Announce, once per Claude session, that a Claude not linked to this codriver
---session is working in its project and is held to the current role (c-3).
---
---Called over RPC by the hook process on every matched call, so the payload is
---untrusted data from another process. Keyed on the payload's session_id; a
---missing or non-string one shares a single "unknown" key rather than raising.
---@param payload { session_id: string? }
function M.unlinked(payload)
  payload = type(payload) == "table" and payload or {}
  local id = payload.session_id
  if type(id) ~= "string" or id == "" then
    id = "unknown"
  end
  if unlinked_seen[id] then
    return
  end
  unlinked_seen[id] = true

  local shown = one_line(id)
  if #shown > MAX_SESSION_ID then
    shown = shown:sub(1, MAX_SESSION_ID) .. "…"
  end
  vim.notify(
    (
      "codriver: Claude session %s is not linked to this codriver session but is working in its project — "
      .. "it is held to the current role. Start Claude from :CodriverStart, or run the command "
      .. ":CodriverAttachCmd copies in any terminal, to link it."
    ):format(shown),
    vim.log.levels.WARN
  )
end

return M
