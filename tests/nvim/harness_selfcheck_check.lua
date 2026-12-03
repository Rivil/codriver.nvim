-- Self-check for the headless runner and the harness itself.
--
-- Everything else under tests/nvim/ trusts two things: that a failing assertion
-- actually fails the build, and that `mise run test-nvim` finds and isolates the
-- checks. Neither is visible from inside a passing check — a harness that
-- printed its failures and returned would make every check here vacuous. So
-- this one drives both from the outside, with deliberately failing children.
--
-- It re-enters `mise run test-nvim`. The temporary checks it plants are named to
-- sort first, so the runner's stop-at-first-failure keeps the nested run to
-- three short nvim processes, and $CODRIVER_SELFCHECK stops the nested copy of
-- this file from recursing if it is ever reached.

local here = vim.fn.fnamemodify(vim.fn.resolve(debug.getinfo(1, "S").source:sub(2)), ":p:h")
local harness = dofile(here .. "/harness.lua").setup()

if vim.env.CODRIVER_SELFCHECK == "1" then
  harness.ok("nested runner invocation — assertions skipped")
  return
end

local repo = harness.repo_root
local harness_path = here .. "/harness.lua"
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

-- Files planted inside tests/nvim. The harness exits the process on a failed
-- assertion, so nothing may be asserted while these exist — gather evidence,
-- clean up, then assert. The autocmd is a backstop for a crash in between.
local planted = {}

local function plant(name, contents)
  local path = ("%s/%s"):format(here, name)
  harness.write(path, contents)
  table.insert(planted, path)
  return path
end

local function unplant()
  for _, path in ipairs(planted) do
    pcall(vim.fn.delete, path)
  end
  planted = {}
end

vim.api.nvim_create_autocmd("VimLeavePre", { callback = unplant })

---Run `mise run test-nvim` from the repo root.
---
---$HOME has to be handed back or mise resolves its own config out of the empty
---sandbox; $CLAUDE_CONFIG_DIR is cleared so each nested check sandboxes itself
---rather than sharing this process's lock directory.
---@param env table|nil extra environment
---@return vim.SystemCompleted
local function run_runner(env)
  local merged = vim.tbl_extend("force", {
    HOME = harness.real_home,
    -- mise's trust store lives under $XDG_STATE_HOME, which setup() has pointed
    -- into the sandbox; the nested mise needs the real one or it refuses to run.
    XDG_STATE_HOME = harness.real_xdg_state_home or (harness.real_home .. "/.local/state"),
    CLAUDE_CONFIG_DIR = "",
    CODRIVER_SELFCHECK = "1",
  }, env or {})
  local ok, res = pcall(harness.run, { "mise", "run", "test-nvim" }, { cwd = repo, env = merged })
  if not ok then
    unplant()
    harness.fail("could not run `mise run test-nvim`: %s", res)
  end
  return res
end

-- 1. A failed harness assertion must kill the process ------------------------

local function run_child(name, body)
  local path = ("%s/%s.lua"):format(tmp, name)
  harness.write(path, ("local harness = dofile(%q).setup()\n%s\n"):format(harness_path, body))
  return harness.run({ vim.v.progpath, "--clean", "--headless", "-l", path })
end

local failing = run_child("failing_expect", 'harness.expect(false, "deliberate failure: %s", "selfcheck")')
harness.expect(failing.code ~= 0, "a child whose harness assertion fails must exit non-zero, got %d", failing.code)
harness.expect_contains(failing.stderr, "deliberate failure: selfcheck", "the failure message must reach stderr")

local passing = run_child("passing_expect", 'harness.expect(true, "unreachable")\nharness.ok("fine")')
harness.expect_eq(passing.code, 0, "a child whose harness assertions hold must exit 0")

-- 2. The harness refuses a lock directory it does not own --------------------

local escaped = run_child("escaped_lock_dir", 'harness.ok("sandbox accepted %s", vim.env.CLAUDE_CONFIG_DIR)')
harness.expect_eq(escaped.code, 0, "sanity: the child template itself must pass")

local outside = ("%s/.claude"):format(harness.real_home)
local refused = harness.run({
  vim.v.progpath,
  "--clean",
  "--headless",
  "-l",
  ("%s/escaped_lock_dir.lua"):format(tmp),
}, { env = { CLAUDE_CONFIG_DIR = outside } })
harness.expect(refused.code ~= 0, "the harness must refuse a CLAUDE_CONFIG_DIR outside the temp root")
harness.expect_contains(refused.stderr, "refusing to run", "the refusal must say why")

-- 3. Discovery, per-check isolation, and stop-at-first-failure ---------------

local marker = tmp .. "/pids.txt"
local recorder = ([[
local harness = dofile(%q).setup()
local path = assert(vim.env.CODRIVER_SELFCHECK_MARKER, "marker path was not passed down")
local fh = assert(io.open(path, "a"))
fh:write(tostring(vim.fn.getpid()) .. "\n")
fh:close()
harness.ok("recorded pid")
]]):format(harness_path)

-- Sorted first, so the runner reaches the failure without spending a process on
-- every real check. Nothing registers them anywhere: being named *_check.lua in
-- this directory is the whole of their registration, which is what proves
-- discovery is glob-derived rather than a list in mise.toml.
plant("aaa_selfcheck_tmp1_check.lua", recorder)
plant("aab_selfcheck_tmp2_check.lua", recorder)
plant(
  "aac_selfcheck_tmp3_check.lua",
  ('local harness = dofile(%q).setup()\nharness.expect(false, "deliberate failure from the harness selfcheck")\n'):format(
    harness_path
  )
)

local nested = run_runner({ CODRIVER_SELFCHECK_MARKER = marker })
local nested_out = (nested.stdout or "") .. (nested.stderr or "")
local pids = vim.fn.filereadable(marker) == 1 and vim.fn.readfile(marker) or {}
unplant()

harness.expect(nested.code ~= 0, "the runner must exit non-zero when a check fails, got %d", nested.code)
harness.expect_contains(nested_out, "aaa_selfcheck_tmp1_check.lua", "the runner must discover checks by glob")
harness.expect_contains(nested_out, "aac_selfcheck_tmp3_check.lua", "the runner must name the check that failed")
harness.expect_not_contains(nested_out, "vendor_smoke_check.lua", "the runner must stop at the first failing check")
harness.expect_eq(#pids, 2, "both planted passing checks must have run")
harness.expect(pids[1] ~= pids[2], "each check needs its own nvim process (both reported pid %s)", tostring(pids[1]))

-- 4. The naming convention is enforced before anything runs -----------------

plant("aaa_selfcheck_tmp_spec.lua", "-- deliberately misnamed; the runner must refuse to start\n")
local misnamed = run_runner()
local misnamed_out = (misnamed.stdout or "") .. (misnamed.stderr or "")
unplant()

harness.expect(misnamed.code ~= 0, "the runner must refuse a tests/nvim file that is not a *_check.lua")
harness.expect_contains(misnamed_out, "aaa_selfcheck_tmp_spec.lua", "the refusal must name the offending file")
harness.expect_not_contains(misnamed_out, "all checks passed", "the runner must not run anything after refusing")

-- 5. The two suites stay on their own side of the naming line ---------------

local mise = table.concat(vim.fn.readfile(repo .. "/mise.toml"), "\n")
harness.expect_contains(
  mise,
  [[find tests -type f \( -name "*_test.lua" -o -name "*_spec.lua" \)]],
  "[tasks.test] must parenthesise the -o group, or -type f binds to the first -name only"
)

harness.expect_eq(
  vim.fn.filereadable(here .. "/vendor_smoke_check.lua"),
  1,
  "the vendored-require-resolution check must be discoverable under its *_check.lua name"
)
harness.expect_eq(
  vim.fn.filereadable(here .. "/vendor_smoke.lua"),
  0,
  "the pre-rename vendor_smoke.lua path must be gone, not left behind as a second copy"
)

-- 6. Hook subprocesses are hermetic --------------------------------------------
--
-- A child check is started with codriver session env and a real-looking
-- $XDG_STATE_HOME exported, as it would be from inside a codriver-launched
-- Claude. Its harness.run_hook is pointed at a stand-in hook script that
-- reports the environment it was started with.

local env_out = tmp .. "/hook_env.json"
local hook_out = tmp .. "/hook_env.json.hook"
local REAL_LOOKING_STATE = harness.real_home .. "/.local/state"

harness.write(
  tmp .. "/hermetic_child.lua",
  ([[
local harness = dofile(%q).setup()
local fake = vim.fn.tempname()
harness.write(fake .. "/scripts/codriver-hook.lua", table.concat({
  "local f = assert(io.open(os.getenv('CODRIVER_SELFCHECK_HOOK_OUT'), 'w'))",
  "f:write(vim.json.encode({",
  "  CLAUDE_PROJECT_DIR = os.getenv('CLAUDE_PROJECT_DIR') or '<unset>',",
  "  CODRIVER_STATE_FILE = os.getenv('CODRIVER_STATE_FILE') or '<unset>',",
  "  CODRIVER_NVIM_ADDRESS = os.getenv('CODRIVER_NVIM_ADDRESS') or '<unset>',",
  "  XDG_STATE_HOME = os.getenv('XDG_STATE_HOME') or '<unset>',",
  "}))",
  "f:close()",
}, "\n"))
harness.repo_root = fake
local hook = harness.run_hook({})
local f = assert(io.open(%q, "w"))
f:write(vim.json.encode({
  code = hook.code,
  sandbox_root = harness.sandbox_root,
  real_xdg_state_home = harness.real_xdg_state_home or "<unset>",
}))
f:close()
harness.ok("reported")
]]):format(harness_path, env_out)
)

local hermetic = harness.run({ vim.v.progpath, "--clean", "--headless", "-l", tmp .. "/hermetic_child.lua" }, {
  env = {
    CLAUDE_PROJECT_DIR = "/tmp/selfcheck-leaked-project",
    CODRIVER_STATE_FILE = "/tmp/selfcheck-leaked-state.json",
    CODRIVER_NVIM_ADDRESS = "/tmp/selfcheck-leaked.sock",
    XDG_STATE_HOME = REAL_LOOKING_STATE,
    CODRIVER_SELFCHECK_HOOK_OUT = hook_out,
  },
})
harness.expect_eq(hermetic.code, 0, "the hermetic child failed:\n" .. tostring(hermetic.stderr))

local child = vim.json.decode(table.concat(vim.fn.readfile(env_out), "\n"))
local seen = vim.json.decode(table.concat(vim.fn.readfile(hook_out), "\n"))
harness.expect_eq(child.code, 0, "the stand-in hook did not run cleanly under run_hook")

for _, name in ipairs({ "CLAUDE_PROJECT_DIR", "CODRIVER_STATE_FILE", "CODRIVER_NVIM_ADDRESS" }) do
  harness.expect_eq(
    seen[name],
    "<unset>",
    name .. " leaked from the parent env into a run_hook subprocess — the hook would be linked to a live session"
  )
end

local child_root = vim.fn.resolve(child.sandbox_root)
local child_state = vim.fn.resolve(seen.XDG_STATE_HOME)
harness.expect(
  child_state:sub(1, #child_root + 1) == child_root .. "/",
  "the run_hook subprocess's XDG_STATE_HOME is %s, outside the child's sandbox %s — the parent's real one leaked",
  seen.XDG_STATE_HOME,
  child.sandbox_root
)
harness.expect_eq(
  child.real_xdg_state_home,
  REAL_LOOKING_STATE,
  "harness.real_xdg_state_home must be the value the process started with, captured before setup() redirects it"
)

-- 6. tmux is sandboxed, torn down, and required rather than skipped ----------
--
-- Each tmux case runs in a child: teardown is only observable once a process
-- has exited, and require_tmux() ends the process on failure. Children are
-- given CLAUDE_CONFIG_DIR = "" and TMUX_TMPDIR = "" so each sandboxes itself
-- and owns its own tmux server, rather than sharing this process's.

harness.require_tmux()

---@param name string
---@param body string
---@param env table|nil
---@return vim.SystemCompleted
local function run_tmux_child(name, body, env)
  local path = ("%s/%s.lua"):format(tmp, name)
  harness.write(path, ("local harness = dofile(%q).setup()\n%s\n"):format(harness_path, body))
  return harness.run(
    { vim.v.progpath, "--clean", "--headless", "-l", path },
    { env = vim.tbl_extend("force", { CLAUDE_CONFIG_DIR = "", TMUX_TMPDIR = "" }, env or {}) }
  )
end

---Whether a tmux server answers on `socket`. list-sessions, not a bare
---has-session: with no client attached, has-session has no current session to
---test and fails even against a live server.
local function server_alive(socket)
  return harness.run({ "tmux", "-S", socket, "list-sessions" }).code == 0
end

-- What a tmux child reports about the server it started: its socket, the
-- sandbox root, and the server's pid. Liveness is judged by the pid, never the
-- socket: Neovim deletes its temp dir — socket file and all — on exit, so a
-- server that outlived its check is unreachable by socket yet still running.
local REPORT_SERVER = [[
harness.expect_eq(harness.tmux({ "new-session", "-d", "-s", "selfcheck" }).code, 0, "new-session in the sandbox")
local shown = harness.tmux({ "display", "-p", "-t", "=selfcheck:", "#{socket_path}\t#{pid}" }).stdout or ""
local socket, pid = vim.trim(shown):match("^(.*)\t(%%d+)$")
local f = assert(io.open(%q, "w"))
f:write(vim.json.encode({ socket = socket, pid = tonumber(pid), root = vim.fn.resolve(harness.sandbox_root) }))
f:close()
]]

---The child's report, or a failure naming why the child never wrote one.
---@param path string
---@param run vim.SystemCompleted the child's completed run
---@return { socket: string, pid: integer, root: string }
local function read_report(path, run)
  if vim.fn.filereadable(path) ~= 1 then
    harness.fail("the tmux child never reported its server (exit %d):\n%s", run.code, tostring(run.stderr))
  end
  return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
end

---Whether the server with `pid` is still running, after giving it a moment to
---finish exiting. A survivor is killed here, before anything is asserted, so
---a failing selfcheck leaves no server behind either.
---@param pid integer
---@return boolean survived
local function survived(pid)
  local gone = vim.wait(3000, function()
    return vim.uv.kill(pid, 0) ~= 0
  end, 50)
  if not gone then
    vim.uv.kill(pid, "sigterm")
  end
  return not gone
end

-- 6a. TMUX / TMUX_PANE never reach a check, and the server lives in the sandbox.
local clean_out = tmp .. "/tmux_clean.json"
local sandboxed = run_tmux_child(
  "tmux_sandboxed",
  ([[
harness.require_tmux()
harness.expect_eq(vim.env.TMUX, nil, "TMUX after setup()")
harness.expect_eq(vim.env.TMUX_PANE, nil, "TMUX_PANE after setup()")
]] .. REPORT_SERVER .. [[
-- Deliberately no kill-server: teardown has to do it.
harness.ok("server started")
]]):format(clean_out),
  -- What a check started from inside a developer's tmux pane inherits.
  { TMUX = "/tmp/tmux-0/default,1,0", TMUX_PANE = "%0" }
)
local clean = read_report(clean_out, sandboxed)
local clean_survived = survived(clean.pid)
harness.expect_eq(sandboxed.code, 0, "the tmux sandbox child failed:\n" .. tostring(sandboxed.stderr))
harness.expect(
  vim.startswith(clean.socket, clean.root .. "/"),
  "the sandboxed tmux server's socket %s is outside the sandbox %s — without TMUX_TMPDIR it lands in /tmp/tmux-UID",
  clean.socket,
  clean.root
)

-- 6b. Teardown kills a server the check never killed — on a clean exit (above)
-- and on a failed assertion alike.
harness.expect(not clean_survived, "the tmux server (pid %d) survived its check's clean exit", clean.pid)

local failed_out = tmp .. "/tmux_failed.json"
local failed = run_tmux_child(
  "tmux_failed",
  (REPORT_SERVER .. [[
harness.expect(false, "deliberate failure with a tmux server running")
]]):format(failed_out)
)
local failed_report = read_report(failed_out, failed)
local failed_survived = survived(failed_report.pid)
harness.expect(failed.code ~= 0, "the deliberately failing tmux child exited 0")
harness.expect(not failed_survived, "the tmux server (pid %d) survived a failed check", failed_report.pid)

-- 6c. A fake Claude records cwd and env byte-for-byte.
local hostile = "a 'b' \"c\" $d \\ ü"
local multiline = "line one\nü " .. "$HOME"
local fake_cwd = tmp .. '/it\'s a "cwd"'
vim.fn.mkdir(fake_cwd, "p")
local fake = harness.fake_claude(tmp .. "/fake claude", "printf probed", { linger = false })
local ran = harness.run({ fake, "--resume", "x y" }, {
  cwd = fake_cwd,
  env = { CODRIVER_PROBE = hostile, CODRIVER_MULTILINE = multiline },
})
harness.expect_eq(ran.code, 0, "the fake claude failed: " .. tostring(ran.stderr))
local record, record_err = harness.read_fake_claude(fake, 5000)
harness.expect(record ~= nil, "no fake claude record: %s", tostring(record_err))
harness.expect_eq(record.env.CODRIVER_PROBE, hostile, "CODRIVER_PROBE as the fake recorded it")
harness.expect_eq(record.env.CODRIVER_MULTILINE, multiline, "CODRIVER_MULTILINE as the fake recorded it")
harness.expect_eq(record.pwd, vim.uv.fs_realpath(fake_cwd), "the fake's pwd -P")
harness.expect_eq(table.concat(record.argv, "|"), "--resume|x y", "the fake's argv")
harness.expect_eq(record.probe, "probed", "the fake's probe output")

-- A record missing one of its files is refused, never read as empty.
vim.fn.delete(fake .. ".env")
local partial, partial_err = harness.read_fake_claude(fake, 1000)
harness.expect(partial == nil, "read_fake_claude returned a record with its .env missing")
harness.expect_contains(partial_err, ".env is missing", "read_fake_claude's error for a missing .env")

-- 6d. require_tmux() fails — never skips — without tmux, or with one too old.
local no_tmux_dir = tmp .. "/no-tmux"
vim.fn.mkdir(no_tmux_dir, "p")
local old_shim_dir = tmp .. "/old-tmux"
harness.tmux_shim(old_shim_dir, { version = "tmux 2.9a" })

local REQUIRE = 'harness.require_tmux()\nharness.ok("tmux accepted")'
for label, path in pairs({ ["PATH without tmux"] = no_tmux_dir, ['a shim reporting "tmux 2.9a"'] = old_shim_dir }) do
  local res = run_tmux_child("require_tmux_" .. label:gsub("%W", "_"), REQUIRE, { PATH = path })
  harness.expect(res.code ~= 0, "require_tmux() returned success with %s — a silent skip", label)
  harness.expect_contains(res.stderr, "tmux >= 3.0 required", "require_tmux() with " .. label)
end
local accepted = run_tmux_child("require_tmux_real", REQUIRE)
harness.expect_eq(accepted.code, 0, "require_tmux() refused the real tmux:\n" .. tostring(accepted.stderr))

-- 6e. The shim logs argv and passes through to the sandboxed server.
local shim_dir = tmp .. "/shim"
harness.tmux_shim(shim_dir, { fail = { cmd = "new-window", stderr = "boom" } })
local through = harness.run({ shim_dir .. "/tmux", "new-session", "-d", "-s", "shimmed" })
harness.expect_eq(through.code, 0, "the shim's pass-through new-session: " .. tostring(through.stderr))
local shim_refused = harness.run({ shim_dir .. "/tmux", "new-window", "-t", "=shimmed:" })
harness.expect_eq(shim_refused.code, 1, "the shim's configured new-window failure")
harness.expect_contains(shim_refused.stderr, "boom", "the shim's configured stderr")
local calls = harness.read_tmux_shim_log(shim_dir)
harness.expect_eq(#calls, 2, "argv lines in the shim log")
harness.expect_eq(table.concat(calls[2], " "), "new-window -t =shimmed:", "the logged argv")
harness.expect(server_alive(harness.tmux_socket()), "the shim did not reach the sandboxed server")

-- 6f. mise provisions tmux >= 3.0 for this repo.
local mise_ls = harness.run({ "mise", "ls", "--current", "tmux" }, {
  cwd = repo,
  env = {
    HOME = harness.real_home,
    XDG_STATE_HOME = harness.real_xdg_state_home or (harness.real_home .. "/.local/state"),
  },
})
local pinned = (mise_ls.stdout or ""):match("tmux%s+(%d+)%.%d+")
harness.expect(
  pinned and tonumber(pinned) >= 3,
  "`mise ls --current tmux` does not report a tmux >= 3.0 pin:\n%s%s",
  mise_ls.stdout,
  mise_ls.stderr
)

harness.ok(
  "runner discovery, process isolation, fail-fast, fatal assertions, hermetic hook env and the tmux sandbox all hold"
)
