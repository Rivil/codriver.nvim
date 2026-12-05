require("tests.busted_setup")

local send = require("codriver.send")

-- codriver.send only decides where a send goes; every destination is a fake
-- that records what reached it.

---@param opts { tmux: boolean|nil, bufnr: integer|nil, valid: boolean|nil, connected: boolean|nil, serving: string|nil, gitignore_err: string|nil, write_err: string|nil }|nil
local function world(opts)
  opts = opts or {}
  local w = { tmux_sent = {}, vendored_sent = {}, notified = {}, written = {}, ignored = {} }
  w.deps = {
    tmux = function()
      return opts.tmux == true
    end,
    tmux_send = function(text, send_opts)
      table.insert(w.tmux_sent, { text = text, opts = send_opts })
      return true
    end,
    terminal = {
      get_active_terminal_bufnr = function()
        return opts.bufnr
      end,
      send_to_terminal = function(text, send_opts)
        table.insert(w.vendored_sent, { text = text, opts = send_opts })
        return opts.bufnr ~= nil
      end,
    },
    connected = function()
      return opts.connected == true
    end,
    buf_valid = function()
      return opts.valid ~= false
    end,
    serving = function()
      return opts.serving
    end,
    ensure_gitignore = function(project_dir)
      table.insert(w.ignored, project_dir)
      if opts.gitignore_err then
        return false, opts.gitignore_err
      end
      return true, true
    end,
    inbox_write = function(project_dir, text, write_opts)
      if opts.write_err then
        return false, opts.write_err
      end
      table.insert(w.written, { project_dir = project_dir, text = text, draft = write_opts.draft })
      return true, "20261204T101010-0001" .. (write_opts.draft and ".draft.md" or ".md")
    end,
    notify = function(message, level)
      table.insert(w.notified, { message = message, level = level })
    end,
  }
  return w
end

---@param w table
---@param needle string
---@return boolean
local function any_notified(w, needle)
  for _, n in ipairs(w.notified) do
    if n.message:find(needle, 1, true) then
      return true
    end
  end
  return false
end

describe("codriver.send", function()
  before_each(function()
    _G.reset_vim_stub()
  end)

  it("sends through tmux when tmux is configured, and never touches the inbox (c-13)", function()
    local w = world({ tmux = true, bufnr = 7, connected = true, serving = "/p" })

    assert.is_true(send.send("hi", { submit = false }, w.deps))

    assert.are.same({ { text = "hi", opts = { submit = false } } }, w.tmux_sent)
    assert.are.equal(0, #w.vendored_sent)
    assert.are.equal(0, #w.written)
    assert.are.equal(0, #w.ignored)
    assert.are.equal(0, #w.notified)
  end)

  it("leaves an in-editor Claude terminal to the vendored send, with no inbox write (c-13)", function()
    local w = world({ bufnr = 7, connected = true, serving = "/p" })

    assert.is_true(send.send("hi", { submit = true }, w.deps))

    assert.are.same({ { text = "hi", opts = { submit = true } } }, w.vendored_sent)
    assert.are.equal(0, #w.tmux_sent)
    assert.are.equal(0, #w.written)
    assert.are.equal(0, #w.ignored)
    assert.are.equal(0, #w.notified)
  end)

  it("queues the exact text for a connected Claude outside Neovim, instead of warning (c-1)", function()
    local w = world({ connected = true, serving = "/p" })
    local text = "line one\nline two — ünïcode\n"

    assert.is_true(send.send(text, {}, w.deps))

    assert.are.same({ { project_dir = "/p", text = text, draft = false } }, w.written)
    assert.are.same({ "/p" }, w.ignored)
    assert.are.equal(0, #w.vendored_sent, "the vendored send would say no Claude is running")
    assert.are.equal(0, #w.tmux_sent)
    assert.are.equal(1, #w.notified)
    assert.are.equal(vim.log.levels.INFO, w.notified[1].level)
    assert.truthy(w.notified[1].message:find("queued", 1, true))
    assert.is_false(any_notified(w, "cannot type into its prompt"))
    assert.is_false(any_notified(w, "no Claude connected"))
  end)

  it("treats a stale terminal buffer as no terminal, and queues", function()
    local w = world({ bufnr = 7, valid = false, connected = true, serving = "/p" })

    assert.is_true(send.send("hi", {}, w.deps))

    assert.are.equal(0, #w.vendored_sent)
    assert.are.equal(1, #w.written)
  end)

  it("still queues with a session up but no Claude connected, and says so (no_claude_send)", function()
    local w = world({ connected = false, serving = "/p" })

    assert.is_true(send.send("hi", {}, w.deps))

    assert.are.equal(1, #w.written)
    assert.are.equal(1, #w.notified)
    assert.are.equal(vim.log.levels.INFO, w.notified[1].level)
    assert.truthy(w.notified[1].message:find("queued", 1, true))
    assert.truthy(w.notified[1].message:find("no Claude connected yet", 1, true))
  end)

  it("falls through to the vendored send, and writes nothing, when no session is serving", function()
    local w = world({ connected = true })

    assert.is_false(send.send("hi", { submit = true }, w.deps))

    assert.are.same({ { text = "hi", opts = { submit = true } } }, w.vendored_sent)
    assert.are.equal(0, #w.written)
    assert.are.equal(0, #w.ignored)
    assert.are.equal(0, #w.notified)
  end)

  it("queues a draft for submit=false and a message for submit=true or unset (c-14)", function()
    local w = world({ serving = "/p" })

    send.send("a", { submit = false }, w.deps)
    send.send("b", { submit = true }, w.deps)
    send.send("c", nil, w.deps)

    assert.are.same({ true, false, false }, { w.written[1].draft, w.written[2].draft, w.written[3].draft })
    assert.truthy(w.notified[1].message:find("draft", 1, true))
    assert.is_nil(w.notified[2].message:find("draft", 1, true))
  end)

  it("returns false and names the error when the inbox write fails, never saying queued (c-2)", function()
    local w = world({ connected = true, serving = "/p", write_err = "cannot create /p/.codriver_messages: EACCES" })

    assert.is_false(send.send("hi", {}, w.deps))

    assert.are.equal(1, #w.notified)
    assert.are.equal(vim.log.levels.ERROR, w.notified[1].level)
    assert.truthy(w.notified[1].message:find("EACCES", 1, true))
    assert.is_false(any_notified(w, "queued "))
  end)

  it("writes no message and returns false when the .gitignore entry cannot be ensured (c-9)", function()
    local w = world({ connected = true, serving = "/p", gitignore_err = "cannot write /p/.gitignore: EROFS" })

    assert.is_false(send.send("hi", {}, w.deps))

    assert.are.equal(0, #w.written)
    assert.are.equal(1, #w.notified)
    assert.are.equal(vim.log.levels.ERROR, w.notified[1].level)
    assert.truthy(w.notified[1].message:find("EROFS", 1, true))
    assert.is_false(any_notified(w, "queued "))
  end)
end)
