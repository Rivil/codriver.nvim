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
---  3. A session serving a project, but no terminal codriver can type into
---     (Claude started from :CodriverAttachCmd, or not connected yet): queue
---     the text as a message file in the project's inbox (codriver.inbox),
---     which the linked Claude is told to watch and answer. `submit = false`
---     queues a draft, which Claude only shows (locked: bang_semantics).
---  4. Nothing: the vendored send, for its own warning.
---
---A queued send reports success only once the message file is renamed into
---place, so review-on-save advances its snapshot only for a review that was
---actually queued (c-2).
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
---@field serving fun(): string|nil the project directory a session is serving, or nil
---@field ensure_gitignore fun(project_dir: string): boolean, boolean|string|nil codriver.gitignore.ensure_file's contract
---@field inbox_write fun(project_dir: string, text: string, opts: { draft: boolean }): boolean, string ok + message name, or false + reason
---@field notify fun(message: string, level: integer)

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
    serving = function()
      return require("codriver.hook.state").serving()
    end,
    ensure_gitignore = function(project_dir)
      return require("codriver.gitignore").ensure_file(project_dir)
    end,
    inbox_write = function(project_dir, text, opts)
      local inbox = require("codriver.inbox")
      return inbox.write(inbox.dir(project_dir), text, { draft = opts.draft })
    end,
    notify = function(message, level)
      vim.notify(message, level)
    end,
  }
end

---Queue `text` in the inbox of the project being served.
---
---The .gitignore entry comes first: a message file must never show up in
---`git status` (c-9), so a .gitignore that cannot be updated stops the send
---before anything is written.
---@param text string
---@param draft boolean
---@param project_dir string
---@param deps CodriverSendDeps
---@return boolean queued
local function queue(text, draft, project_dir, deps)
  local ignored, ierr = deps.ensure_gitignore(project_dir)
  if not ignored then
    deps.notify(
      "codriver: did not queue the message for Claude — cannot add the inbox to .gitignore: " .. tostring(ierr),
      vim.log.levels.ERROR
    )
    return false
  end

  local written, name_or_reason = deps.inbox_write(project_dir, text, { draft = draft })
  if not written then
    deps.notify(
      "codriver: could not queue the message for Claude: " .. tostring(name_or_reason),
      vim.log.levels.ERROR
    )
    return false
  end

  local what = draft and "a draft" or "the message"
  local message = ("codriver: queued %s for Claude as %s"):format(what, name_or_reason)
  if not deps.connected() then
    message = message .. " — no Claude connected yet; the next linked Claude picks it up"
  end
  deps.notify(message, vim.log.levels.INFO)
  return true
end

---Send `text` to Claude's prompt, wherever Claude runs.
---@param text string
---@param opts { submit: boolean|nil }|nil `submit` defaults to true
---@param deps CodriverSendDeps|nil
---@return boolean sent true once the text reached a terminal or was queued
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

  local project_dir = deps.serving()
  if project_dir then
    return queue(text, opts.submit == false, project_dir, deps)
  end

  return deps.terminal.send_to_terminal(text, opts)
end

return M
