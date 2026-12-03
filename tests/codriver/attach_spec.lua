require("tests.busted_setup")

local attach = require("codriver.attach")

-- codriver.attach is pure apart from run(), whose world comes in through deps.
-- Shell behaviour is checked against the real shells; the register/clipboard
-- path is checked once more in a headless Neovim, because only a real one has
-- has('clipboard') and a g:clipboard provider to deliver to.

local CORPUS = {
  "plain",
  "with space",
  "it's",
  '"double"',
  "back\\slash",
  "$HOME and ${x} and `cmd`",
  "ü and 日本",
  "''",
  "\\'",
  "trailing\\",
  "'leading",
  "a 'b' \"c\" $d \\ ü",
  "*?[glob]",
  "~tilde",
  "semi;colon|pipe&amp",
  "",
}

local SHELLS = { "sh", "bash", "zsh" }

local function have(shell)
  return os.execute("command -v " .. shell .. " >/dev/null 2>&1") == 0
end

local function sh_quote(word)
  return "'" .. word:gsub("'", "'\\''") .. "'"
end

---Run `script` under `shell` and return its stdout.
local function run_in(shell, script)
  local pipe = assert(io.popen(shell .. " -c " .. sh_quote(script)))
  local out = pipe:read("*a")
  pipe:close()
  return out
end

---The single-quoted runs of a quoted word, read the way a shell reads them:
---outside a run, `\x` is one escaped character; inside, everything up to the
---next `'` is the run's content.
local function single_quoted_runs(quoted)
  local runs = {}
  local i = 1
  while i <= #quoted do
    local c = quoted:sub(i, i)
    if c == "\\" then
      i = i + 2
    elseif c == "'" then
      local close = assert(quoted:find("'", i + 1, true), "unterminated quote in " .. quoted)
      runs[#runs + 1] = quoted:sub(i + 1, close - 1)
      i = close + 1
    else
      i = i + 1
    end
  end
  return runs
end

local function fake_deps(overrides)
  local d = {
    registers = {},
    notified = {},
    echoed = {},
    clipboard = true,
  }
  d.deps = {
    ensure_server = function()
      return { started = true, already_running = false, port = 4321 }
    end,
    serving = function()
      return "/srv/proj"
    end,
    claude_config = function()
      return { env = { CODRIVER_STATE_FILE = "/s/state.json", CODRIVER_NVIM_ADDRESS = "/tmp/nv.sock" } }
    end,
    getenv = function()
      return nil
    end,
    has_clipboard = function()
      return d.clipboard
    end,
    setreg = function(register, text)
      d.registers[register] = text
    end,
    notify = function(message, level)
      table.insert(d.notified, { message = message, level = level })
    end,
    echo = function(message)
      table.insert(d.echoed, message)
    end,
  }
  for k, v in pairs(overrides or {}) do
    d.deps[k] = v
  end
  return d
end

local function next_count(t)
  local n = 0
  for _ in pairs(t) do
    n = n + 1
  end
  return n
end

local tmp_dirs = {}

---A fresh temp dir, named `name` inside a fresh parent so hostile names work.
local function temp_dir(name)
  local parent = os.tmpname()
  os.remove(parent)
  local dir = parent .. "/" .. name
  assert(os.execute("mkdir -p " .. sh_quote(dir)) == 0)
  table.insert(tmp_dirs, parent)
  return dir
end

---A fake `claude` that records argv, `pwd -P` and the env it was given.
local function fake_claude(bin_dir, out)
  local path = bin_dir .. "/claude"
  local f = assert(io.open(path, "w"))
  f:write(([[#!/bin/sh
{
  printf 'argc=%%s\n' "$#"
  for a in "$@"; do printf 'arg=%%s\n' "$a"; done
  printf 'pwd=%%s\n' "$(pwd -P)"
  printf 'port=%%s\n' "$CLAUDE_CODE_SSE_PORT"
} > %s
]]):format(sh_quote(out)))
  f:close()
  os.execute("chmod +x " .. sh_quote(path))
end

local function read(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local text = f:read("*a")
  f:close()
  return text
end

describe("codriver.attach", function()
  before_each(function()
    _G.reset_vim_stub()
  end)

  teardown(function()
    for _, parent in ipairs(tmp_dirs) do
      os.execute("rm -rf " .. sh_quote(parent))
    end
  end)

  describe("quote", function()
    it("never leaves a backslash or a quote inside a single-quoted run (fish escapes both there)", function()
      for _, word in ipairs(CORPUS) do
        local quoted = attach.quote(word)
        for _, run in ipairs(single_quoted_runs(quoted)) do
          assert.is_nil(run:find("\\", 1, true), ("%q quoted as %s keeps a backslash in a run"):format(word, quoted))
        end
      end
    end)

    for _, shell in ipairs(SHELLS) do
      it("round-trips every corpus value byte-equal through " .. shell, function()
        if shell ~= "sh" and not have(shell) then
          pending(shell .. " not on PATH")
          return
        end
        for _, word in ipairs(CORPUS) do
          local out = run_in(shell, "printf %s " .. attach.quote(word))
          assert.are.equal(word, out, ("%s: %q quoted as %s"):format(shell, word, attach.quote(word)))
        end
      end)
    end

    it("quotes the empty string as a real empty word", function()
      assert.are.equal("''", attach.quote(""))
      assert.are.equal("[]", run_in("sh", "printf '[%s]' " .. attach.quote("")))
    end)
  end)

  describe("env", function()
    it("mirrors the vendored terminal env: IDE flags, port, config env, loopback no_proxy", function()
      local env = attach.env(4321, { CODRIVER_STATE_FILE = "/s", no_proxy = "corp.example" }, function(name)
        return ({ no_proxy = "a.example,localhost", NO_PROXY = "b.example" })[name]
      end)
      assert.are.same({
        ENABLE_IDE_INTEGRATION = "true",
        FORCE_CODE_TERMINAL = "true",
        CLAUDE_CODE_SSE_PORT = "4321",
        CODRIVER_STATE_FILE = "/s",
        no_proxy = "a.example,localhost,b.example,corp.example,127.0.0.1,::1",
        NO_PROXY = "a.example,localhost,b.example,corp.example,127.0.0.1,::1",
      }, env)
    end)

    it("leaves the port out when there is none", function()
      local env = attach.env(nil, {}, function() end)
      assert.is_nil(env.CLAUDE_CODE_SSE_PORT)
      assert.are.equal("localhost,127.0.0.1,::1", env.no_proxy)
    end)
  end)

  describe("command", function()
    it("is one line: cd to the dir, env, then claude", function()
      local cmd = assert(attach.command("/srv/p", { A = "1", B = "two words" }))
      assert.is_nil(cmd:find("\n", 1, true))
      assert.are.equal("cd -- /srv/p && env A=1 'B=two words' claude", cmd)
    end)

    it("carries a hostile dir and env value byte-equal into Claude, under every shell", function()
      local hostile = "a 'b' \"c\" $d \\ ü"
      local dir = temp_dir('it\'s "q" $x ü')
      local bin = temp_dir("bin")
      local out = bin .. "/seen"

      -- The fake claude reads the hostile value from the env it was handed.
      local probe = bin .. "/claude"
      local f = assert(io.open(probe, "w"))
      f:write(([[#!/bin/sh
printf '%%s' "$CODRIVER_PROBE" > %s.probe
pwd -P > %s.pwd
]]):format(sh_quote(out), sh_quote(out)))
      f:close()
      os.execute("chmod +x " .. sh_quote(probe))

      local cmd = assert(attach.command(dir, { CODRIVER_PROBE = hostile, PATH = bin .. ":/usr/bin:/bin" }, nil))
      for _, shell in ipairs(SHELLS) do
        if shell == "sh" or have(shell) then
          os.remove(out .. ".probe")
          os.remove(out .. ".pwd")
          run_in(shell, "cd / && " .. cmd)
          assert.are.equal(hostile, read(out .. ".probe"), shell)
          local real = run_in("sh", "cd -- " .. sh_quote(dir) .. " && pwd -P")
          assert.are.equal(real, read(out .. ".pwd"), shell)
        end
      end
    end)

    it("runs a shell-string terminal_cmd as shell words, so claude gets its flags as argv", function()
      local dir = temp_dir("proj")
      local bin = temp_dir("bin")
      local out = bin .. "/argv"
      fake_claude(bin, out)

      local cmd = assert(attach.command(dir, { PATH = bin .. ":/usr/bin:/bin" }, "claude --resume"))
      run_in("sh", cmd)
      local seen = assert(read(out), "claude never ran: " .. cmd)
      assert.truthy(seen:find("argc=1\n", 1, true), seen)
      assert.truthy(seen:find("arg=--resume\n", 1, true), seen)
    end)

    it("refuses a dir containing a newline, naming it", function()
      local cmd, err = attach.command("/srv/a\nb", { A = "1" })
      assert.is_nil(cmd)
      assert.truthy(err:find("project directory", 1, true))
      assert.truthy(err:find("a\\nb", 1, true), err)
    end)

    it("refuses an env value containing a newline, naming its key", function()
      local cmd, err = attach.command("/srv/p", { GOOD = "x", CODRIVER_PROBE = "line1\nline2" })
      assert.is_nil(cmd)
      assert.truthy(err:find("CODRIVER_PROBE", 1, true))
    end)
  end)

  describe("run", function()
    it("copies the command to + and echoes it when there is a clipboard", function()
      local d = fake_deps()
      local cmd = assert(attach.run(d.deps))
      assert.are.same({ ["+"] = cmd }, d.registers)
      assert.are.equal(1, #d.echoed)
      assert.truthy(d.echoed[1]:find(cmd, 1, true))
      assert.are.same({}, d.notified)
    end)

    it("falls back to the unnamed register without a clipboard, leaving + alone", function()
      local d = fake_deps()
      d.clipboard = false
      local cmd = assert(attach.run(d.deps))
      assert.are.same({ ['"'] = cmd }, d.registers)
      assert.truthy(d.echoed[1]:find(cmd, 1, true))
    end)

    it("uses the port ensure_server just returned on a cold start", function()
      local d = fake_deps()
      local cmd = assert(attach.run(d.deps))
      assert.truthy(cmd:find("CLAUDE_CODE_SSE_PORT=4321", 1, true), cmd)
    end)

    it("cds into the served directory, whatever the cwd", function()
      local d = fake_deps({
        serving = function()
          return "/srv/served dir"
        end,
      })
      local cmd = assert(attach.run(d.deps))
      assert.are.equal("cd -- '/srv/served dir' && ", cmd:sub(1, #"cd -- '/srv/served dir' && "))
    end)

    it("copies nothing and notifies one ERROR when the server cannot start", function()
      local d = fake_deps({
        ensure_server = function()
          return { started = false, already_running = false, error = "port in use" }
        end,
      })
      local cmd, err = attach.run(d.deps)
      assert.is_nil(cmd)
      assert.truthy(err:find("port in use", 1, true))
      assert.are.equal(0, next_count(d.registers))
      assert.are.same({}, d.echoed)
      assert.are.equal(1, #d.notified)
      assert.are.equal(vim.log.levels.ERROR, d.notified[1].level)
    end)

    it("copies nothing and notifies one ERROR for a newline it cannot carry", function()
      local d = fake_deps({
        claude_config = function()
          return { env = { CODRIVER_PROBE = "a\nb" } }
        end,
      })
      local cmd = attach.run(d.deps)
      assert.is_nil(cmd)
      assert.are.equal(0, next_count(d.registers))
      assert.are.same({}, d.echoed)
      assert.are.equal(vim.log.levels.ERROR, d.notified[1].level)
      assert.truthy(d.notified[1].message:find("CODRIVER_PROBE", 1, true))
    end)
  end)

  describe("run in a real Neovim", function()
    -- default_deps() against a real register and clipboard: a g:clipboard fake
    -- records what `+` was handed; with the provider disabled, has('clipboard')
    -- is 0 and the unnamed register takes it.
    local SCRIPT = [[
local root = arg[1]
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local mode = arg[2]
local copied = {}
if mode == "clipboard" then
  vim.g.clipboard = {
    name = "fake",
    copy = {
      ["+"] = function(lines) copied["+"] = lines end,
      ["*"] = function(lines) copied["*"] = lines end,
    },
    paste = { ["+"] = function() return {} end, ["*"] = function() return {} end },
  }
else
  vim.g.loaded_clipboard_provider = 1
end
vim.cmd.cd("/")
local attach = require("codriver.attach")
local deps = attach.default_deps()
local echoed = {}
deps.ensure_server = function() return { started = true, port = 4321 } end
deps.serving = function() return "/srv/proj" end
deps.claude_config = function() return { env = {} } end
deps.echo = function(m) echoed[#echoed + 1] = m end
local cmd = attach.run(deps)
-- One `key=value` line each, in a fixed order: every value is single-line.
local plus = copied["+"]
for _, kv in ipairs({
  { "cmd", cmd },
  { "has", vim.fn.has("clipboard") },
  { "copied_n", plus and #plus or "none" },
  { "copied_1", plus and plus[1] or "" },
  { "unnamed", vim.fn.getreg('"') },
  { "echoed_n", #echoed },
  { "echoed_1", echoed[1] or "" },
}) do
  io.stdout:write(kv[1] .. "=" .. tostring(kv[2]) .. "\n")
end
]]

    ---The script's `key=value` lines as a table.
    local function fields(out)
      local t = {}
      for line in out:gmatch("([^\n]*)\n") do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k then
          t[k] = v
        end
      end
      return t
    end

    local function in_nvim(mode)
      if not have("nvim") then
        return nil
      end
      local dir = temp_dir("nvim")
      local script = dir .. "/run.lua"
      local f = assert(io.open(script, "w"))
      f:write(SCRIPT)
      f:close()
      local root = assert(io.popen("pwd")):read("*l")
      local pipe =
        assert(io.popen(("nvim --clean --headless -l %s %s %s 2>&1"):format(sh_quote(script), sh_quote(root), mode)))
      local out = pipe:read("*a")
      pipe:close()
      return out
    end

    it("delivers exactly { command } to the + provider and echoes it", function()
      local out = in_nvim("clipboard")
      if not out then
        pending("nvim not on PATH")
        return
      end
      local got = fields(out)
      assert.truthy(got.cmd and got.cmd:find("^cd %-%- /srv/proj && "), out)
      assert.are.equal("1", got.has, out)
      assert.are.equal("1", got.copied_n, out)
      assert.are.equal(got.cmd, got.copied_1)
      assert.are.equal("1", got.echoed_n)
      assert.truthy(got.echoed_1:find("copied to the + register", 1, true), out)
      assert.truthy(got.echoed_1:find(got.cmd, 1, true), out)
    end)

    it("writes the unnamed register when has('clipboard') is 0", function()
      local out = in_nvim("none")
      if not out then
        pending("nvim not on PATH")
        return
      end
      local got = fields(out)
      assert.truthy(got.cmd and got.cmd:find("^cd %-%- /srv/proj && "), out)
      assert.are.equal("0", got.has, out)
      assert.are.equal("none", got.copied_n, out)
      assert.are.equal(got.cmd, got.unnamed)
      assert.truthy(got.echoed_1:find('copied to the " register', 1, true), out)
      assert.truthy(got.echoed_1:find(got.cmd, 1, true), out)
    end)
  end)
end)
