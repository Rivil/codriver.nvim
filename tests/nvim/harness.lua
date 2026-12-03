-- Shared harness for the headless Neovim checks in this directory.
--
-- Every `*_check.lua` here runs in its own `nvim --clean --headless -l` process
-- (see `mise run test-nvim`). They all start the same way:
--
--   local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
--   local harness = dofile(here .. "/harness.lua").setup()
--
-- It is loaded with `dofile` rather than `require` because tests/nvim is not on
-- any package path, and putting it there would make the harness itself look
-- like a plugin module to the very loader these checks exercise.
--
-- Two jobs:
--
--   * Assertions that are *fatal*. A check that printed "expected X, got Y" and
--     carried on would still exit 0, and the runner would report it as a pass.
--     So every assertion here ends the process with a non-zero status.
--
--   * A sandboxed HOME/CLAUDE_CONFIG_DIR. The vendored lockfile module freezes
--     `lock_dir` at module load from $CLAUDE_CONFIG_DIR, and these checks delete
--     lockfiles. Pointed at the real ~/.claude/ide, that would unlink a live
--     session's lockfile out from under a real editor — so the harness refuses
--     to run unless the lock dir is a scratch directory under the system temp
--     root, and refuses again if it is not empty before anything has started.
--
-- Because the assertions exit immediately, a check that creates files outside
-- its own temp dir must gather its evidence first, clean up, and only then
-- assert on what it gathered.

local M = {}

local script = vim.fn.resolve(debug.getinfo(1, "S").source:sub(2))

---Repository root. tests/nvim/harness.lua sits three levels down.
M.repo_root = vim.fn.fnamemodify(script, ":p:h:h:h")

---The real $HOME, captured before `setup()` redirects it. Subprocesses that
---read the developer's configuration — `mise` above all — have to be handed
---this back explicitly, or they resolve their config out of an empty sandbox.
M.real_home = vim.env.HOME

---The real $XDG_STATE_HOME (nil when unset), captured before `setup()` points
---it into the sandbox. mise keeps its trust store under it, so a nested `mise`
---invocation has to be handed this back — the same reason as `real_home`.
M.real_xdg_state_home = vim.env.XDG_STATE_HOME

-- Inherited codriver session env that would link every hook subprocess to
-- whatever session the developer's own Claude is running under — a check run
-- from inside a codriver-launched Claude would otherwise be decided by that
-- live record instead of the one the check set up.
local SESSION_ENV = { "CLAUDE_PROJECT_DIR", "CODRIVER_STATE_FILE", "CODRIVER_NVIM_ADDRESS" }

---Name of the running check, for failure messages.
M.name = vim.fn.fnamemodify((_G.arg and _G.arg[0]) or script, ":t")

---Sandbox root for this process. Set by `setup()`.
M.sandbox_root = nil

---Lock directory the vendored lockfile module will compute. Set by `setup()`.
---Kept in the vendored module's own form (`expand()`, symlinks unresolved) so a
---check can compare paths against it literally.
M.lock_dir = nil

---Absolute, symlink-resolved, trailing-slash-free form of a path.
---@param path string
---@return string
local function resolved(path)
  return (vim.fn.resolve(vim.fn.fnamemodify(vim.fn.expand(path), ":p")):gsub("/+$", ""))
end

---True when `path` is inside `dir`.
---@param path string
---@param dir string
---@return boolean
local function is_inside(path, dir)
  return path:sub(1, #dir + 1) == dir .. "/"
end

---Abort the check with a non-zero exit status. Never returns.
---
---Do not wrap harness assertions in `pcall` — this exits the process, and a
---check that swallows it reports a failure as a pass.
---@param fmt string
---@param ... any
function M.fail(fmt, ...)
  local msg = select("#", ...) > 0 and fmt:format(...) or fmt
  io.stderr:write(("%s: %s\n"):format(M.name, msg))
  io.stderr:flush()
  vim.cmd("cquit 1")
  -- Unreachable in practice; a backstop if :cquit is ever prevented from
  -- running, so a failed assertion can never exit 0.
  os.exit(1, false)
end

---@param cond any
---@param fmt string
---@param ... any
function M.expect(cond, fmt, ...)
  if not cond then
    M.fail(fmt, ...)
  end
  return cond
end

---@param actual any
---@param expected any
---@param what string
function M.expect_eq(actual, expected, what)
  if actual ~= expected then
    M.fail("%s: expected %s, got %s", what, vim.inspect(expected), vim.inspect(actual))
  end
end

---@param haystack string
---@param needle string literal substring
---@param what string
function M.expect_contains(haystack, needle, what)
  if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
    M.fail(
      "%s: expected to contain %s\n--- actual ---\n%s\n--------------",
      what,
      vim.inspect(needle),
      tostring(haystack)
    )
  end
end

---@param haystack string
---@param needle string literal substring
---@param what string
function M.expect_not_contains(haystack, needle, what)
  if type(haystack) == "string" and haystack:find(needle, 1, true) then
    M.fail("%s: expected NOT to contain %s\n--- actual ---\n%s\n--------------", what, vim.inspect(needle), haystack)
  end
end

---@param haystack string
---@param pattern string Lua pattern
---@param what string
function M.expect_match(haystack, pattern, what)
  if type(haystack) ~= "string" or not haystack:match(pattern) then
    M.fail(
      "%s: expected to match %s\n--- actual ---\n%s\n--------------",
      what,
      vim.inspect(pattern),
      tostring(haystack)
    )
  end
end

---Report the check as passed. Purely informational — the exit status is what
---the runner reads.
---@param fmt string
---@param ... any
function M.ok(fmt, ...)
  local msg = select("#", ...) > 0 and fmt:format(...) or fmt
  print(("%s: %s"):format(M.name, msg))
end

---Write `contents` to `path`, creating parent directories.
---@param path string
---@param contents string
function M.write(path, contents)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  vim.fn.writefile(vim.split(contents, "\n"), path)
end

---Run a command to completion.
---
---`opts.env` entries are merged over the inherited environment. Anything that
---reads the developer's configuration needs `HOME = harness.real_home` passed
---back, because `setup()` has pointed $HOME at an empty sandbox.
---@param cmd string[]
---@param opts table|nil
---@return vim.SystemCompleted
function M.run(cmd, opts)
  return vim.system(cmd, vim.tbl_extend("force", { text = true }, opts or {})):wait()
end

---Run the REGISTERED PreToolUse hook command against `payload`, JSON-encoded
---onto its stdin exactly as Claude Code feeds a hook — the same command
---codriver's own claude_settings.install() writes into .claude/settings.local.json
---(`nvim --clean -l <repo>/scripts/codriver-hook.lua`). Every headless check
---in t-10..t-14 drives the hook through this one spawner rather than growing
---its own, so a change to the registered command only has to land here.
---@param payload table
---@param env table|nil merged over the inherited environment, see M.run
---@return { code: integer, stdout: string, stderr: string }
function M.run_hook(payload, env)
  local result = M.run({ "nvim", "--clean", "-l", M.repo_root .. "/scripts/codriver-hook.lua" }, {
    env = env,
    stdin = vim.json.encode(payload),
  })
  return { code = result.code, stdout = result.stdout, stderr = result.stderr }
end

---Run the UserPromptSubmit hook (`nvim --clean -l
---<repo>/scripts/codriver-prompt-hook.lua`) against `payload`, JSON-encoded
---onto its stdin, or against `payload` verbatim when it is a string — so a
---check can feed it bytes that do not parse.
---@param payload table|string
---@param env table|nil merged over the inherited environment, see M.run
---@return { code: integer, stdout: string, stderr: string }
function M.run_prompt_hook(payload, env)
  local result = M.run({ "nvim", "--clean", "-l", M.repo_root .. "/scripts/codriver-prompt-hook.lua" }, {
    env = env,
    stdin = type(payload) == "string" and payload or vim.json.encode(payload),
  })
  return { code = result.code, stdout = result.stdout, stderr = result.stderr }
end

---Lockfiles currently in the sandboxed lock directory.
---@return string[]
function M.lock_files()
  return vim.fn.glob(M.lock_dir .. "/*.lock", false, true)
end

---Install the HOME/CLAUDE_CONFIG_DIR sandbox.
---
---An externally supplied $CLAUDE_CONFIG_DIR is honoured — that is how a check
---hands a shared lock directory to a child process — but only after it is
---proven to be scratch space under the system temp root. Otherwise a fresh
---per-process directory is created.
function M.sandbox()
  if package.loaded["codriver.vendor.claudecode.lockfile"] then
    M.fail(
      "codriver.vendor.claudecode.lockfile was loaded before the sandbox was installed — its lock_dir is "
        .. "frozen at module load, so it is still pointing at the real ~/.claude/ide"
    )
  end

  local sys_tmp = resolved(vim.env.TMPDIR or "/tmp")
  local supplied = vim.env.CLAUDE_CONFIG_DIR
  local config

  if supplied and supplied ~= "" then
    config = supplied
    if not is_inside(resolved(config), sys_tmp) then
      M.fail(
        "$CLAUDE_CONFIG_DIR is %s, which is outside the temp root %s — refusing to run, because these checks "
          .. "delete lockfiles and that path may belong to a live Claude session",
        resolved(config),
        sys_tmp
      )
    end
    M.sandbox_root = config
  else
    M.sandbox_root = vim.fn.tempname()
    config = M.sandbox_root .. "/claude"
    local home = M.sandbox_root .. "/home"
    vim.fn.mkdir(home, "p", tonumber("700", 8))
    vim.fn.mkdir(config, "p", tonumber("700", 8))
    vim.env.HOME = home
    vim.env.CLAUDE_CONFIG_DIR = config
  end

  -- Mirrors get_lock_dir() in the vendored lockfile module.
  M.lock_dir = vim.fn.expand(config .. "/ide")

  local root = resolved(M.sandbox_root)
  if not is_inside(resolved(M.lock_dir), root) then
    M.fail("lock dir %s resolves outside the sandbox %s — refusing to run", resolved(M.lock_dir), root)
  end

  local existing = M.lock_files()
  if #existing > 0 then
    M.fail("lock dir %s is not empty before anything started: %s", M.lock_dir, table.concat(existing, ", "))
  end

  -- Cleared in this process, so nothing spawned from it (run_hook above all)
  -- inherits them; a check that wants one passes it explicitly.
  for _, name in ipairs(SESSION_ENV) do
    vim.env[name] = nil
  end

  -- Session records are scanned out of $XDG_STATE_HOME/codriver, so a check
  -- left on the real one would see — and be enforced by — the developer's live
  -- codriver Neovims, and could publish into the directory they scan.
  local state_home = M.sandbox_root .. "/state"
  vim.fn.mkdir(state_home, "p", tonumber("700", 8))
  vim.env.XDG_STATE_HOME = state_home

  M.sandbox_tmux(supplied ~= nil and supplied ~= "", sys_tmp)

  return M
end

-- --------------------------------------------------------------------- tmux ---

---The TMUX_TMPDIR every tmux call from this process (and its children) uses.
---Set by `sandbox()`.
M.tmux_tmpdir = nil

---Whether this process created the sandboxed tmux server's directory, and so
---kills the server when it exits. A child handed its parent's sandbox shares
---the parent's server and must leave it running.
M.owns_tmux = false

-- A unix socket path is capped at 104 bytes on macOS (108 on Linux); tmux
-- reports "File name too long" past it. The sandbox's tmux dir is kept short
-- (`<sandbox>/t`) for this reason.
local SOCKET_PATH_MAX = 103

---Point tmux at a server inside the sandbox.
---
---Without this, a check's tmux calls would reach the developer's own server:
---TMUX (set inside any tmux pane) names its socket outright, and with TMUX
---unset tmux falls back to $TMUX_TMPDIR, then /tmp/tmux-<uid>/default. Both are
---cleared or redirected here, before anything in this process can spawn tmux.
---@param shared_sandbox boolean this process was handed its parent's sandbox
---@param sys_tmp string resolved system temp root
function M.sandbox_tmux(shared_sandbox, sys_tmp)
  vim.env.TMUX = nil
  vim.env.TMUX_PANE = nil

  local inherited = vim.env.TMUX_TMPDIR
  if shared_sandbox and inherited and inherited ~= "" and is_inside(resolved(inherited), sys_tmp) then
    M.tmux_tmpdir = inherited
    M.owns_tmux = false
    return
  end

  M.tmux_tmpdir = M.sandbox_root .. "/t"
  vim.fn.mkdir(M.tmux_tmpdir, "p", tonumber("700", 8))
  vim.env.TMUX_TMPDIR = M.tmux_tmpdir
  M.owns_tmux = true

  -- Teardown: a check that started a server and never killed it, or one that
  -- failed mid-way (harness.fail exits through :cquit, which still fires
  -- VimLeavePre), would otherwise leave a tmux server — and every fake Claude
  -- in it — running after the check is gone.
  --
  -- The server is named by its socket, never found through the environment: a
  -- check that changed TMUX_TMPDIR (or set TMUX) would otherwise point a bare
  -- `tmux kill-server` at the developer's own server.
  --
  -- The tmux binary is captured now, not looked up at exit, so a check that
  -- narrowed PATH after starting a server cannot make teardown skip it. A kill
  -- that fails is reported on stderr: the check is already ending, so that is
  -- the only place left to say a server was left running.
  local tmux_exe = vim.fn.exepath("tmux")
  vim.api.nvim_create_autocmd("VimLeavePre", {
    callback = function()
      local socket = M.tmux_socket()
      if not vim.uv.fs_stat(socket) then
        return
      end
      local exe = tmux_exe ~= "" and tmux_exe or vim.fn.exepath("tmux")
      local why
      if exe == "" then
        why = "no tmux binary to kill it with"
      else
        local ran, res = pcall(M.run, { exe, "-S", socket, "kill-server" })
        if not ran then
          why = tostring(res)
        elseif res.code ~= 0 then
          why = ("kill-server exited %d: %s"):format(res.code, vim.trim(res.stderr or ""))
        end
      end
      if why then
        io.stderr:write(
          ("%s: teardown left the sandboxed tmux server at %s running — %s\n"):format(M.name, socket, why)
        )
        io.stderr:flush()
      end
    end,
  })
end

---Where the sandboxed tmux server's socket is (or would be). tmux resolves
---TMUX_TMPDIR through realpath, so this does too.
---@return string
function M.tmux_socket()
  return ("%s/tmux-%d/default"):format(resolved(M.tmux_tmpdir), vim.uv.getuid())
end

---Run `tmux <argv>` against the sandboxed server.
---
---Resolved through the environment, exactly as codriver's own tmux calls are,
---so a check sees the server codriver uses. That makes the environment
---load-bearing: if it no longer names the sandbox (TMUX set, or TMUX_TMPDIR
---moved), this fails before spawning anything rather than reach whatever
---server the developer has running.
---@param argv string[]
---@param opts table|nil passed to M.run
---@return vim.SystemCompleted
function M.tmux(argv, opts)
  if vim.env.TMUX ~= nil or vim.env.TMUX_TMPDIR ~= M.tmux_tmpdir then
    M.fail(
      "the tmux sandbox is not in place (TMUX=%s, TMUX_TMPDIR=%s, expected %s) — refusing to reach a real server",
      tostring(vim.env.TMUX),
      tostring(vim.env.TMUX_TMPDIR),
      tostring(M.tmux_tmpdir)
    )
  end
  local socket = M.tmux_socket()
  if #socket > SOCKET_PATH_MAX then
    M.fail(
      "the sandboxed tmux socket %s is %d bytes, over the %d a unix socket allows — set a shorter TMPDIR",
      socket,
      #socket,
      SOCKET_PATH_MAX
    )
  end
  local cmd = { "tmux" }
  for _, a in ipairs(argv) do
    cmd[#cmd + 1] = a
  end
  return M.run(cmd, opts)
end

---Fail the check unless tmux >= 3.0 is on PATH. Never a silent skip: a tmux
---check that passed without tmux would be reported green having tested nothing.
---The version is parsed here independently of codriver.tmux, which is code
---under test.
---@return string version
function M.require_tmux()
  if vim.fn.exepath("tmux") == "" then
    M.fail("tmux >= 3.0 required: tmux is not on PATH (mise.toml pins it — run `mise install`)")
  end
  local ok, res = pcall(M.run, { "tmux", "-V" })
  local out = ok and vim.trim(res.stdout or "") or ""
  -- >= 3.0 is a major-version test: every 3.x qualifies.
  local major = out:match("^tmux%s+next%-(%d+)%.%d+") or out:match("^tmux%s+(%d+)%.%d+")
  if not major then
    M.fail("tmux >= 3.0 required: could not read a version from %s", vim.inspect(out))
  end
  if tonumber(major) < 3 then
    M.fail("tmux >= 3.0 required: found %s", out)
  end
  local socket = M.tmux_socket()
  if #socket > SOCKET_PATH_MAX then
    M.fail(
      "the sandboxed tmux socket %s is %d bytes, over the %d a unix socket allows — set a shorter TMPDIR",
      socket,
      #socket,
      SOCKET_PATH_MAX
    )
  end
  return out
end

---@param word string
---@return string
local function sh_quote(word)
  return "'" .. word:gsub("'", "'\\''") .. "'"
end

---Write a fake `claude` at `path`: a sh script that records what it was started
---with — `pwd -P`, its whole environment (NUL-separated, so values may hold
---newlines), its argv and, when `probe` is given, that shell command's output —
---then stays alive without ever connecting to codriver's server, until
---release_fake_claude(path). With `opts.linger = false` it exits at once.
---
---Records go beside the script (`<path>.pwd`, `.env`, `.argv`, `.probe`), and
---`<path>.done` is written last, so a reader can wait for a complete record.
---@param path string
---@param probe string|nil shell command run inside the fake; output kept
---@param opts { linger: boolean|nil }|nil
---@return string path
function M.fake_claude(path, probe, opts)
  local linger = not (opts and opts.linger == false)
  local out = sh_quote(path)
  -- Every recording step exits on failure, so `.done` only ever marks a
  -- complete record (an `env` without -0, say, never yields an empty one).
  local lines = {
    "#!/bin/sh",
    ("rm -f %s.done %s.exit"):format(out, out),
    ("pwd -P > %s.pwd || exit 70"):format(out),
    ("env -0 > %s.env || exit 70"):format(out),
    ('for a in "$@"; do printf \'%%s\\0\' "$a"; done > %s.argv || exit 70'):format(out),
  }
  if probe then
    lines[#lines + 1] = ("( %s ) > %s.probe 2>&1"):format(probe, out)
  end
  lines[#lines + 1] = (": > %s.done"):format(out)
  if linger then
    lines[#lines + 1] = ("while [ ! -e %s.exit ]; do sleep 0.1; done"):format(out)
  end
  M.write(path, table.concat(lines, "\n") .. "\n")
  vim.fn.setfperm(path, "rwx------")
  return path
end

---Let a lingering fake Claude exit.
---@param path string
function M.release_fake_claude(path)
  M.write(path .. ".exit", "")
end

---@param path string
---@return string|nil
local function slurp(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

---@param s string
---@return string[]
local function split_nul(s)
  local parts = {}
  for part in s:gmatch("([^%z]*)%z") do
    parts[#parts + 1] = part
  end
  return parts
end

---What the fake Claude at `path` recorded, once it has (waits up to
---`timeout_ms`, default 10s).
---
---Never a partial record: a missing `.pwd`, `.env` or `.argv`, or an empty
---environment, is an error, not an empty value — a check asserting that some
---variable is ABSENT from Claude's env would otherwise pass having read
---nothing. Only `.probe` is optional (no probe was asked for).
---@param path string
---@param timeout_ms integer|nil
---@return { pwd: string, env: table<string,string>, argv: string[], probe: string|nil }|nil record
---@return string|nil err why there is no record
function M.read_fake_claude(path, timeout_ms)
  local done = vim.wait(timeout_ms or 10000, function()
    return vim.uv.fs_stat(path .. ".done") ~= nil
  end, 50)
  if not done then
    return nil, ("the fake claude at %s never finished recording"):format(path)
  end

  local raw = {}
  for _, ext in ipairs({ "pwd", "env", "argv" }) do
    raw[ext] = slurp(path .. "." .. ext)
    if raw[ext] == nil then
      return nil, ("the fake claude's %s.%s is missing"):format(path, ext)
    end
  end

  local env = {}
  local count = 0
  for _, entry in ipairs(split_nul(raw.env)) do
    local k, v = entry:match("^([^=]*)=(.*)$")
    if k then
      env[k] = v
      count = count + 1
    end
  end
  if count == 0 then
    return nil, ("the fake claude at %s recorded an empty environment"):format(path)
  end

  return {
    pwd = (raw.pwd:gsub("\n$", "")),
    env = env,
    argv = split_nul(raw.argv),
    probe = slurp(path .. ".probe"),
  }
end

---Plant a `tmux` shim in `dir` (put `dir` first on PATH to use it). It logs
---every argv as one JSON line to `<dir>/tmux.log`, answers `-V` with
---`opts.version` when given, fails `opts.fail.cmd` with `opts.fail.stderr` and
---exit `opts.fail.code` (default 1), and passes everything else to the real
---tmux found on PATH now — against the sandboxed server.
---@param dir string
---@param opts { version: string|nil, fail: { cmd: string, stderr: string|nil, code: integer|nil }|nil }|nil
---@return { path: string, log: string }
function M.tmux_shim(dir, opts)
  opts = opts or {}
  vim.fn.mkdir(dir, "p")
  local log = dir .. "/tmux.log"
  local real = vim.fn.exepath("tmux")
  M.write(
    dir .. "/shim.json",
    vim.json.encode({
      log = log,
      real = real ~= "" and real or vim.NIL,
      version = opts.version or vim.NIL,
      fail = opts.fail or vim.NIL,
    })
  )
  M.write(
    dir .. "/shim.lua",
    [[
local here = vim.fn.fnamemodify(_G.arg[0], ":p:h")
local cfg = vim.json.decode(table.concat(vim.fn.readfile(here .. "/shim.json"), "\n"))
local args = {}
for i = 1, #_G.arg do
  args[i] = _G.arg[i]
end
local f = assert(io.open(cfg.log, "a"))
f:write(vim.json.encode(args) .. "\n")
f:close()
local function finish(stdout, stderr, code)
  io.stdout:write(stdout or "")
  io.stderr:write(stderr or "")
  io.stdout:flush()
  io.stderr:flush()
  os.exit(code, false)
end
if args[1] == "-V" and cfg.version ~= vim.NIL then
  finish(cfg.version .. "\n", "", 0)
end
if cfg.fail ~= vim.NIL and args[1] == cfg.fail.cmd then
  finish("", cfg.fail.stderr or "", cfg.fail.code or 1)
end
if cfg.real == vim.NIL then
  finish("", "tmux shim: no real tmux to pass through to\n", 127)
end
local cmd = { cfg.real }
for _, a in ipairs(args) do
  cmd[#cmd + 1] = a
end
local r = vim.system(cmd):wait()
finish(r.stdout, r.stderr, r.code)
]]
  )
  local path = dir .. "/tmux"
  M.write(
    path,
    ('#!/bin/sh\nexec %s --clean --headless -l %s "$@"\n'):format(
      sh_quote(vim.v.progpath),
      sh_quote(dir .. "/shim.lua")
    )
  )
  vim.fn.setfperm(path, "rwx------")
  return { path = path, log = log }
end

---Every argv the shim in `dir` was called with, in order.
---@param dir string
---@return string[][]
function M.read_tmux_shim_log(dir)
  local calls = {}
  for _, line in ipairs(vim.fn.readfile(dir .. "/tmux.log")) do
    if line ~= "" then
      calls[#calls + 1] = vim.json.decode(line)
    end
  end
  return calls
end

---Put the plugin on runtimepath and install the sandbox. Idempotent.
---@return table harness
function M.setup()
  if M.sandbox_root then
    return M
  end
  vim.opt.runtimepath:prepend(M.repo_root)
  vim.opt.swapfile = false
  return M.sandbox()
end

return M
