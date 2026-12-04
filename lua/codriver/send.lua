---@brief Where text typed at Claude's prompt goes: the one path behind
---`:CodriverSendText` and review-on-save.
---
---The vendored send_to_terminal writes to the PTY of a Claude terminal buffer
---inside Neovim. A Claude outside Neovim has no such buffer, so on its own the
---vendored send could only say "no Claude terminal is currently running" —
---wrong when Claude is right there, connected. This routes each send:
---
---  1. tmux configured: paste into this Neovim's Claude window (tmux_provider).
---  2. A Claude terminal buffer in Neovim: the vendored send, unchanged.
---  3. Claude connected but not in Neovim (started from :CodriverAttachCmd):
---     codriver holds no handle on that terminal, and the IDE protocol cannot
---     type into a prompt. Say so, and name what does reach it.
---  4. Nothing: the vendored send, for its own warning.
---
---Vendored code is wrapped, never edited (VENDOR.md).

local M = {}

---The slice of the vendored terminal module a send uses.
---@class CodriverSendTerminal
---@field get_active_terminal_bufnr fun(): integer|nil
---@field send_to_terminal fun(text: string, opts: table): boolean

---@class CodriverSendDeps
---@field tmux fun(): boolean whether the tmux provider is configured
---@field tmux_send fun(text: string, opts: table): boolean
---@field terminal CodriverSendTerminal
---@field connected fun(): boolean whether a Claude has completed the handshake
---@field buf_valid fun(bufnr: integer): boolean
---@field notify fun(message: string, level: integer)

---The warning for a Claude that runs outside Neovim, unreachable by a send.
M.OUTSIDE_WARNING = "codriver: Claude is connected but runs outside Neovim (started from :CodriverAttachCmd), "
  .. "so codriver cannot type into its prompt. Use :CodriverSend or :CodriverAdd to add context, "
  .. "then type in Claude's own terminal — or set `tmux = true` to have codriver send into a tmux window."

---Real deps, built per call so nothing loads at require time.
---@return CodriverSendDeps
local function default_deps()
  return {
    tmux = function()
      local codriver = package.loaded["codriver"]
      return codriver ~= nil and codriver.config ~= nil and codriver.config.tmux ~= nil
    end,
    tmux_send = function(text, opts)
      return require("codriver.tmux_provider").send(text, opts)
    end,
    terminal = require("codriver.vendor.claudecode.terminal") --[[@as CodriverSendTerminal]],
    connected = function()
      return require("codriver.session").snapshot().connected == true
    end,
    buf_valid = function(bufnr)
      return vim.api.nvim_buf_is_valid(bufnr)
    end,
    notify = function(message, level)
      vim.notify(message, level)
    end,
  }
end

---Send `text` to Claude's prompt, wherever Claude runs.
---@param text string
---@param opts { submit: boolean|nil }|nil `submit` defaults to true
---@param deps CodriverSendDeps|nil
---@return boolean sent
function M.send(text, opts, deps)
  deps = deps or default_deps()
  opts = opts or {}

  if deps.tmux() then
    return deps.tmux_send(text, opts)
  end

  local bufnr = deps.terminal.get_active_terminal_bufnr()
  if bufnr and deps.buf_valid(bufnr) then
    return deps.terminal.send_to_terminal(text, opts)
  end

  if deps.connected() then
    deps.notify(M.OUTSIDE_WARNING, vim.log.levels.WARN)
    return false
  end

  return deps.terminal.send_to_terminal(text, opts)
end

return M
