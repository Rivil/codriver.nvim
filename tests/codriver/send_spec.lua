require("tests.busted_setup")

local send = require("codriver.send")

-- codriver.send only decides where a send goes; every destination is a fake
-- that records what reached it.

---@param opts { tmux: boolean|nil, bufnr: integer|nil, valid: boolean|nil, connected: boolean|nil }|nil
local function world(opts)
  opts = opts or {}
  local w = { tmux_sent = {}, vendored_sent = {}, notified = {} }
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
    notify = function(message, level)
      table.insert(w.notified, { message = message, level = level })
    end,
  }
  return w
end

describe("codriver.send", function()
  before_each(function()
    _G.reset_vim_stub()
  end)

  it("sends through tmux when tmux is configured, whatever else is true", function()
    local w = world({ tmux = true, bufnr = 7, connected = true })

    assert.is_true(send.send("hi", { submit = false }, w.deps))

    assert.are.same({ { text = "hi", opts = { submit = false } } }, w.tmux_sent)
    assert.are.equal(0, #w.vendored_sent)
    assert.are.equal(0, #w.notified)
  end)

  it("leaves an in-editor Claude terminal to the vendored send, unchanged", function()
    local w = world({ bufnr = 7, connected = true })

    assert.is_true(send.send("hi", { submit = true }, w.deps))

    assert.are.same({ { text = "hi", opts = { submit = true } } }, w.vendored_sent)
    assert.are.equal(0, #w.tmux_sent)
    assert.are.equal(0, #w.notified)
  end)

  it("names an attached Claude outside Neovim, and the commands that do reach it, instead of 'no terminal'", function()
    local w = world({ connected = true })

    assert.is_false(send.send("hi", {}, w.deps))

    assert.are.equal(0, #w.vendored_sent, "the vendored send would say no Claude is running")
    assert.are.equal(0, #w.tmux_sent)
    assert.are.equal(1, #w.notified)
    assert.are.equal(vim.log.levels.WARN, w.notified[1].level)
    local message = w.notified[1].message
    assert.truthy(message:find("outside Neovim", 1, true))
    assert.truthy(message:find(":CodriverSend", 1, true))
    assert.truthy(message:find(":CodriverAdd", 1, true))
  end)

  it("treats a stale terminal buffer as no terminal", function()
    local w = world({ bufnr = 7, valid = false, connected = true })

    assert.is_false(send.send("hi", {}, w.deps))

    assert.are.equal(0, #w.vendored_sent)
    assert.truthy(w.notified[1].message:find("outside Neovim", 1, true))
  end)

  it("falls through to the vendored send, and its own warning, when no Claude is anywhere", function()
    local w = world({})

    assert.is_false(send.send("hi", { submit = true }, w.deps))

    assert.are.same({ { text = "hi", opts = { submit = true } } }, w.vendored_sent)
    assert.are.equal(0, #w.notified)
  end)
end)
