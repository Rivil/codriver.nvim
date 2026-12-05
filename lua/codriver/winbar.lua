---@brief Renders the role indicator into the built-in winbar.
---
--- Impure counterpart to codriver.statusline: registers the
--- CodriverNavigator/CodriverDriver/CodriverInbox highlight groups via
--- `nvim_set_hl` and writes codriver.statusline's text/highlight into the
--- winbar. Subscribed to codriver.role's on_change so the indicator repaints
--- itself with no polling of its own; the unanswered-message count arrives
--- through set_inbox(), which codriver.replies' poller drives.
---
--- `show()`/`hide()` are the public toggle, called on the session lifecycle
--- (the phase's no_session_lifecycle decision) — this module owns that state,
--- not codriver.init directly.

local M = {}

local role = require("codriver.role")
local statusline = require("codriver.statusline")

---@type fun()|nil unsubscribe from role.on_change, set while shown
local unsubscribe = nil

---Unanswered messages in the served inbox, as the poller last counted them.
local inbox_count = 0

---Register the highlight groups codriver.statusline names. Safe to call
---repeatedly — `nvim_set_hl` replaces a definition, it does not stack.
local function define_highlights()
  for name, attrs in pairs(statusline.highlights) do
    vim.api.nvim_set_hl(0, name, attrs)
  end
end

---Paint the winbar from the given role, or the currently held one, plus the
---inbox count when there is one — with none, exactly the role (c-8).
---@param current_role CodriverRole|nil
local function render(current_role)
  local part = statusline.component(current_role or role.get())
  local bar = ("%%#%s#%s"):format(part.highlight, part.text)
  local inbox = statusline.inbox_component(inbox_count)
  if inbox then
    bar = bar .. (" %%#%s#%s"):format(inbox.highlight, inbox.text)
  end
  vim.o.winbar = bar
end

---Show the role indicator, and keep it live across role changes.
function M.show()
  define_highlights()
  render()

  if not unsubscribe then
    unsubscribe = role.on_change(render)
  end
end

---Hide the role indicator and stop tracking role changes. The inbox count is
---forgotten with it: the next session's poller reports its own from zero.
function M.hide()
  vim.o.winbar = ""
  inbox_count = 0

  if unsubscribe then
    unsubscribe()
    unsubscribe = nil
  end
end

---Record the unanswered-message count, repainting only while shown — a count
---arriving with no session indicator up must not paint one.
---@param count integer
function M.set_inbox(count)
  inbox_count = count
  if unsubscribe then
    render()
  end
end

return M
