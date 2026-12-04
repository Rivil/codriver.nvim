---@brief codriver.nvim — Claude Code as a navigator, not an author.
---
--- This is the wrapper layer. The Claude Code IDE protocol (WebSocket server,
--- lockfile, MCP tools) is vendored from coder/claudecode.nvim under
--- `codriver.vendor.claudecode` and is not modified — see VENDOR.md. Codriver
--- behaviour belongs here, never in there.
---
--- `setup()` is where the wrapper's four pieces meet: options are split
--- (codriver.config), the vendored setup runs with its command registration
--- intercepted (codriver.commands), the resulting surface is re-exported under
--- `:Codriver*`, and the session is opened only if the user asked for it
--- (codriver.session). Turn-taking enforcement, ambient review on save, and
--- dross task binding are not implemented yet.

local M = {}

M.version = {
  major = 0,
  minor = 4,
  patch = 5,
}

---@return string
function M.version:string()
  return ("%d.%d.%d"):format(self.major, self.minor, self.patch)
end

M.role = require("codriver.role")

local attach = require("codriver.attach")
local autosave = require("codriver.review.autosave")
local commands = require("codriver.commands")
local config = require("codriver.config")
local dross = require("codriver.dross")
local inbox = require("codriver.inbox")
local keymaps = require("codriver.keymaps")
local ownership = require("codriver.ownership")
local replies = require("codriver.replies")
local send = require("codriver.send")
local session = require("codriver.session")
local state = require("codriver.hook.state")
local status = require("codriver.status")
local tasks = require("codriver.tasks")
local test_commands = require("codriver.test_commands")
local tmux_provider = require("codriver.tmux_provider")
local winbar = require("codriver.winbar")

---Guards the role listener against a second `setup()` call registering a
---second copy of it. The shutdown autocmd needs no such guard — the vendored
---setup recreates its augroup with `clear = true` on every call, which would
---wipe out an autocmd attached only once, so that one is (harmlessly)
---re-attached every time instead. Everything else in `setup()` — resolving
---options, capturing and re-registering commands — is already safe to repeat,
---per the existing "survives being set up twice" test.
local enforcement_hooked = false

---Reached at call time so that merely requiring codriver does not spin up the
---protocol layer — and so a spec can put a fake in `package.loaded`.
---@return table
local function vendor()
  return require("codriver.vendor.claudecode")
end

---@param message string
---@param level integer|nil defaults to INFO
local function notify(message, level)
  vim.notify(message, level or vim.log.levels.INFO)
end

---The test-commands file to read: the user's `test_commands_file` with a
---leading `~/` expanded, or test_commands.default_path(). Read through
---os.getenv for the same reason codriver.hook.state is: it is what a
---`vim.env.X = …` assignment reaches inside Neovim, and the only environment
---there is under busted.
---@param override string|nil config.resolve() has already checked its shape
---@return string|nil path nil when no path can be placed and nothing was asked for
---@return string|nil err a `~/` override with no $HOME to expand it against
local function test_commands_path(override)
  local home = os.getenv("HOME")
  if override == nil then
    return test_commands.default_path({ XDG_CONFIG_HOME = os.getenv("XDG_CONFIG_HOME"), HOME = home })
  end
  if override:sub(1, 2) ~= "~/" then
    return override
  end
  if type(home) ~= "string" or home:sub(1, 1) ~= "/" then
    return override, override .. ": cannot expand ~ without an absolute $HOME"
  end
  return home:gsub("/+$", "") .. override:sub(2)
end

---Load the test-commands file onto `cfg`, the resolved codriver config:
---`test_commands_file` becomes the path actually read, `test_commands` the
---entries (opts.test_command merged in as a plain string entry, so it applies
---in every project as it always has) and `test_commands_error` what stopped
---the file loading, if anything.
---
---Never raises (locked: malformed_file). A broken file is one ERROR naming it
---and contributes no entries; whoever calls this goes on to publish and
---enforce with opts.test_command alone. A missing file is no file, and silent.
---@param cfg table
local function load_test_commands(cfg)
  local path, err = test_commands_path(cfg.test_commands_file)
  local entries = {}
  if path and not err then
    entries, err = test_commands.load(path)
  end
  if err then
    entries = {}
    notify("codriver: test commands file not loaded, none of its entries apply — " .. err, vim.log.levels.ERROR)
  end

  local single = cfg.test_command
  if type(single) == "string" and single:match("%S") then
    entries[#entries + 1] = single
  end

  cfg.test_commands_file = path
  cfg.test_commands = entries
  cfg.test_commands_error = err
end

---Vendored commands whose handler opens a Claude terminal.
---
---Each one needs a listening server *before* the terminal comes up: the
---vendored terminal builds the CLI's environment as it opens, and with no
---server there is no `CLAUDE_CODE_SSE_PORT` to put in it — the user gets a
---Claude that can never connect back (c-2).
---
---`ClaudeCodeSendText` and `ClaudeCodeClose` are deliberately absent: they act
---on a terminal that already exists, so there is nothing to pre-flight.
---@type table<string, true>
local PREFLIGHT = {
  ClaudeCode = true,
  ClaudeCodeFocus = true,
  ClaudeCodeOpen = true,
  ClaudeCodeSelectModel = true,
}

---Load the test-commands file onto M.config and hand its entries to the state
---record, which resolves them against the served project at every write.
---Never raises: load_test_commands() turns a broken file into one ERROR.
local function apply_test_commands()
  load_test_commands(M.config)
  state.set_test_commands(M.config.test_commands, M.config.test_commands_file)
end

---What codriver.session needs told about the terminal: whether Claude opens
---in codriver's tmux window. Read at call time, so it follows the latest setup().
---@return CodriverSessionOptions
local function session_opts()
  return { tmux = M.config ~= nil and M.config.tmux ~= nil }
end

---The buffer :CodriverReplies shows, once made.
---@type integer|nil
local reply_buf = nil

---The reply buffer: one read-only scratch buffer holding every reply this
---Neovim has taken in, newest at the bottom (locked: reply_display). Made on
---first use, and again if the user wiped it.
---@return integer bufnr
local function reply_buffer()
  if reply_buf and vim.api.nvim_buf_is_valid(reply_buf) and vim.api.nvim_buf_is_loaded(reply_buf) then
    return reply_buf
  end
  -- Unlisted scratch: buftype=nofile, bufhidden=hide, no swapfile.
  reply_buf = vim.api.nvim_create_buf(false, true)
  -- The name is cosmetic: a leftover buffer holding it only costs the label.
  pcall(vim.api.nvim_buf_set_name, reply_buf, "codriver://replies")
  vim.bo[reply_buf].filetype = "markdown"
  vim.bo[reply_buf].modifiable = false
  vim.bo[reply_buf].readonly = true
  return reply_buf
end

---Append one reply block to the reply buffer. Touches no window: the user
---keeps typing wherever they were (c-16).
---@param lines string[]
local function append_reply(lines)
  local buf = reply_buffer()
  local first = vim.api.nvim_buf_line_count(buf) == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
  -- 'readonly' lifted too, or the first append warns W10 at the user.
  vim.bo[buf].modifiable = true
  vim.bo[buf].readonly = false
  -- The buffer goes back to read-only even if the append fails.
  local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, first and 0 or -1, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true
  if not ok then
    notify("codriver: could not add Claude's reply to the reply buffer — " .. tostring(err), vim.log.levels.ERROR)
  end
end

---`:CodriverReplies` — open the reply buffer in a split, or go to the window
---already showing it.
local function replies_command()
  local buf = reply_buffer()
  local win = vim.fn.bufwinid(buf)
  if win ~= -1 then
    vim.api.nvim_set_current_win(win)
    return
  end
  vim.cmd("split")
  vim.api.nvim_win_set_buf(0, buf)
end

---How many messages wait unanswered in the served inbox, read fresh from disk;
---nil while no project is served.
---@return integer|nil
local function inbox_pending()
  local dir = state.serving()
  if not dir then
    return nil
  end
  -- On a listing error the names are what could be read: the best count there is.
  local names = inbox.pending(inbox.dir(dir))
  return #names
end

---The session snapshot :CodriverStatus describes, with the inbox count (c-8).
---@return CodriverStatusSnapshot|table
local function snapshot()
  local snap = session.snapshot()
  snap.inbox_pending = inbox_pending()
  return snap
end

---Bring up what a running session shows: the winbar indicator, and the one
---poller that takes in Claude's replies and keeps the winbar's inbox count
---current. A poller already running is left alone — restarting it would
---forget a reply it took in but could not delete, and append it again.
local function serve_inbox()
  -- The indicator exists only while a session does (c-4, no_session_lifecycle).
  winbar.show()

  local dir = state.serving()
  if not dir or replies.running() then
    return
  end
  -- start() says why at WARN when it cannot run a timer; the session stands.
  replies.start({
    dir = inbox.dir(dir),
    sink = append_reply,
    notify = notify,
    on_pending = winbar.set_inbox,
  })
end

---Take down what serve_inbox() brought up.
local function unserve_inbox()
  replies.stop()
  winbar.hide()
end

---Open a session, and say where it is.
---@param reload boolean re-read the test-commands file first (reload_timing):
---every :CodriverStart does, already running or not; auto_start does not,
---because setup() read it a moment ago.
local function start_session(reload)
  if reload and M.config then
    apply_test_commands()
  end

  local result = session.start(session_opts())

  if result.error then
    notify("codriver: could not start a session — " .. result.error, vim.log.levels.ERROR)
    return
  end

  -- Separate from the status line below: this is about whether the *session*
  -- is tracked by a dross phase at all, not whether it started cleanly.
  -- dross.read() never raises (c-5), so this can never turn a good start into
  -- an error.
  if not dross.read().available then
    notify("codriver: no active dross phase — this session is running untracked", vim.log.levels.WARN)
  end

  -- Shared by :CodriverStart and auto_start, the paths that bring a session
  -- up with its terminal.
  serve_inbox()

  -- Reported through the same formatter as `:CodriverStatus`, so "started" and
  -- "already running" answer the question the user actually asked — which port,
  -- and is Claude on it — in one shape rather than two.
  local line = status.describe(snapshot())
  if result.already_running then
    line = line .. " (session already running)"
  end
  if result.terminal_error then
    line = line .. " (no terminal: " .. result.terminal_error .. ")"
  end
  -- Claude is in another terminal's tmux window: say which session, and how to
  -- get a terminal onto it, or the user has a Claude they cannot find.
  if result.tmux then
    if result.tmux.attach_hint then
      line = line
        .. (" (Claude is in tmux session %s — attach with: %s)"):format(result.tmux.session, result.tmux.attach_hint)
    else
      line = line
        .. (" (Claude is in tmux session %s, but tmux did not report its server: %s)"):format(
          result.tmux.session,
          tostring(result.tmux.err)
        )
    end
  end

  notify(line)
end

local function start_command()
  start_session(true)
end

---Shut the session down.
local function stop_command()
  -- A tmux window that could not be killed is not reported here: the provider
  -- has already said so at ERROR, and the session itself did stop.
  local result = session.stop(session_opts())

  if result.already_stopped then
    -- The server can go down without codriver (stopped directly, or died):
    -- the poller and indicator would then outlive it. Idempotent when nothing
    -- was served.
    unserve_inbox()
    -- Not an error: stopping what is already stopped is the state you wanted.
    notify("codriver: no session to stop")
    return
  end

  if result.error then
    notify("codriver: could not stop the session — " .. result.error, vim.log.levels.ERROR)
    return
  end

  -- Not on the error path above: there the server never came down, and the
  -- indicator and poller still serve a real session.
  unserve_inbox()

  notify(result.port and ("codriver: session on port %d stopped"):format(result.port) or "codriver: session stopped")
end

---Answer "is this thing on?" in one line.
local function status_command()
  notify(status.describe(snapshot()))
end

---Report who now holds the keyboard, in the one phrasing per role that every
---role-changing command shares.
---@param role CodriverRole
local function notify_role(role)
  notify(role == "driver" and "codriver: Claude is driving" or "codriver: you're driving")
end

---Hand the keyboard to Claude — or, if Claude already has it, take it back.
---
---A toggle so one command (and one keymap, if the user binds it) covers both
---directions; `:CodriverTakeback` stays as the unambiguous one-way return.
local function handover_command()
  notify_role(M.role.toggle())
end

---Take the keyboard back.
local function takeback_command()
  notify_role(M.role.set("navigator"))
end

---Claim or release a dross task, for the current phase.
---
---Bare `<id>` or `<id> claude` claims (unchanged from before the optional
---owner arg existed); `<id> human` releases back to the human instead. Both
---paths pass the current phase's task list through to ownership.claim/
---release so a stale entry for a task id no longer in plan.toml gets pruned
---on the same write (c-4). An unrecognized second argument WARNs and leaves
---ownership untouched — no claim, no release.
---@param args table
local function claim_command(args)
  local task_id = args.fargs[1]
  local owner_arg = args.fargs[2]

  if owner_arg ~= nil and owner_arg ~= ownership.CLAUDE and owner_arg ~= ownership.HUMAN then
    notify(
      ("codriver: unrecognized owner %q for :CodriverClaim — expected %q or %q"):format(
        owner_arg,
        ownership.CLAUDE,
        ownership.HUMAN
      ),
      vim.log.levels.WARN
    )
    return
  end

  local result = dross.read()
  if not result.available or not result.phase_id then
    notify("codriver: no active dross phase — nothing to claim", vim.log.levels.WARN)
    return
  end

  if owner_arg == ownership.HUMAN then
    ownership.release(result.phase_id, task_id, result.tasks)
    return
  end

  -- Recorded either way (c-3 is opt-in, not validated) — the WARN is
  -- information about a possible typo, not a refusal.
  ownership.claim(result.phase_id, task_id, result.tasks)

  if not ownership.is_known(task_id, result.tasks) then
    notify(
      ("codriver: claimed %s, but it is not in %s's current task list"):format(task_id, result.phase_id),
      vim.log.levels.WARN
    )
  end
end

---Vendored commands codriver answers itself rather than re-exporting.
---
---The vendored trio print through the vendored logger and conflate listening
---with connected; these route through `codriver.session` and
---`codriver.status` instead (c-4).
---@type table<string, { handler: fun(), desc: string }>
local OWNED = {
  ClaudeCodeStart = { handler = start_command, desc = "Open a codriver session and a terminal to talk to it" },
  ClaudeCodeStop = { handler = stop_command, desc = "Shut the codriver session down" },
  ClaudeCodeStatus = {
    handler = status_command,
    desc = "Report whether codriver is listening and whether Claude is attached",
  },
}

---Wrap a terminal-opening handler so the server is up before it runs.
---
---`ensure_server()`, never `start()`: the vendored handler owns the terminal,
---and a wrapper that opened one too would leave `:Codriver` from cold showing
---two terminals — or one it immediately toggles away.
---@param handler function
---@return fun(args: table)
local function with_server(handler)
  return function(args)
    local result = session.ensure_server()
    if result.error then
      notify("codriver: could not start a session — " .. result.error, vim.log.levels.ERROR)
      return
    end
    return handler(args)
  end
end

---`:CodriverSendText` — the vendored handler's contract (`!` inserts without
---submitting), sent through codriver.send so a Claude outside Neovim is
---reached in tmux, or named plainly when it cannot be.
---@param args { args: string, bang: boolean }
local function send_text_command(args)
  local text = args.args
  if not text or text == "" then
    notify("codriver: no text to send", vim.log.levels.WARN)
    return
  end
  send.send(text, { submit = not args.bang })
end

---Decide what each captured vendored command becomes under its `:Codriver*`
---name.
---@param name string The vendored command name
---@param entry CodriverCapturedCommand
---@return CodriverCapturedCommand
local function decorate(name, entry)
  local owned = OWNED[name]
  if owned then
    return { name = name, handler = owned.handler, opts = { desc = owned.desc } }
  end

  if name == "ClaudeCodeSendText" then
    return { name = name, handler = send_text_command, opts = entry.opts }
  end

  -- Bound to a local so the `function|string` handler type narrows: a command
  -- registered as a string of Vimscript has nothing to wrap.
  local handler = entry.handler
  if PREFLIGHT[name] and type(handler) == "function" then
    return { name = name, handler = with_server(handler), opts = entry.opts }
  end

  return entry
end

---Set up codriver.
---
---Codriver's own options go at the top level, the vendored layer's under
---`claudecode` — see codriver.config.
---@param opts table|nil
---@return table module
function M.setup(opts)
  local first_setup = not enforcement_hooked
  enforcement_hooked = true

  -- Established before config.resolve() is called, so the channel it injects
  -- into the vendored env carries real values rather than nil (c-6). A headless
  -- `nvim --clean -l` has an empty v:servername, which is exactly the case that
  -- must not fall through to a missing address — every hook-process refusal
  -- would have nowhere to notify.
  local address = vim.v.servername
  if address == nil or address == "" then
    address = vim.fn.serverstart()
  end

  local resolved = config.resolve(opts, { state_file = state.path(), nvim_address = address })

  -- tmux replaces the terminal provider (locked: tmux_config); config.resolve
  -- has already refused a user provider alongside it, so the only provider
  -- overwritten here is claudecode_defaults' "auto". Configured before the
  -- vendored setup below, which hands the provider its terminal config. Left
  -- alone without `tmux`: the user's own terminal settings stand (c-11).
  if resolved.codriver.tmux then
    tmux_provider.configure({ session = resolved.codriver.tmux.session })
    resolved.claudecode.terminal = resolved.claudecode.terminal or {}
    resolved.claudecode.terminal.provider = tmux_provider
  end

  -- Exposed on the module itself (not only the state file) so health.lua can
  -- read the resolved bash_allow directly — the state file is a channel to the
  -- hook subprocess, not the only place setup()'s output should live.
  M.config = resolved.codriver

  -- Before the first publish below, and unable to raise: a broken file must
  -- not leave setup() half-done with no navigator record on disk (c-6).
  apply_test_commands()

  -- A `setup()` re-run or plugin hot-reload resets this Lua module's
  -- in-memory role back to the "navigator" default even when a driver session
  -- is still live on disk. Restore from this pid's own record first, before
  -- anything below republishes — a reload must never silently end an active
  -- handover the human didn't ask to end (c-4).
  local existing = state.read(state.path())
  if existing and existing.role and existing.role ~= M.role.get() then
    M.role.set(existing.role)
  end

  ---Publish the role, keeping the resolved test_command, bash_allow and
  ---write_allow that were here before — the on_change republish must not drop
  ---a field it is not changing, or c-5's allowlisted test command (or a
  ---bash_allow/write_allow addition) silently stops working after the first
  ---handover.
  ---
  ---`address` goes out on every publish too: the unlinked guard only trusts a
  ---record whose Neovim still accepts a connection on it (c-9). `project_dir`
  ---is not this function's to write — codriver.session sets it only while a
  ---session is actually running (liveness_means_session_running).
  ---@param role string
  local function publish_role(role)
    state.publish({
      role = role,
      test_command = resolved.codriver.test_command,
      bash_allow = resolved.codriver.bash_allow,
      write_allow = resolved.codriver.write_allow,
      -- The Stop hook renders a review only when the live record says so.
      review_on_save = resolved.codriver.review_on_save,
      address = address,
    })
  end

  -- Before the vendored setup runs, so the state file is already a readable
  -- navigator record by the time Claude could reach it (c-6).
  publish_role(M.role.get())

  if first_setup then
    M.role.on_change(publish_role)
  end

  -- The vendored setup wants to register fifteen `:ClaudeCode*` commands. They
  -- are intercepted rather than deleted afterwards, because deleting them would
  -- delete the real claudecode.nvim's commands if the user has it installed
  -- (c-6). Scoped to this call and nothing else: `auto_start` is forced off in
  -- config.resolve, so nothing inside here reaches the selection or diff
  -- augroups the shim deliberately leaves alone.
  local captured = commands.capture(function()
    vendor().setup(resolved.claudecode)
  end)

  commands.register(captured, vim.api, decorate)

  -- Pure codriver commands, not sourced from the vendored capture above: no
  -- OWNED entry and no PREFLIGHT wrapping applies to them.
  vim.api.nvim_create_user_command(
    "CodriverHandover",
    handover_command,
    { desc = "Hand the keyboard to Claude, or take it back if Claude has it" }
  )
  vim.api.nvim_create_user_command(
    "CodriverTakeback",
    takeback_command,
    { desc = "Take the keyboard back from Claude" }
  )
  vim.api.nvim_create_user_command(
    "CodriverClaim",
    claim_command,
    { nargs = "+", desc = "Claim (default/'claude') or release ('human') a dross task, for the current phase" }
  )
  vim.api.nvim_create_user_command("CodriverTasks", tasks.open, { desc = "List the current dross phase's tasks" })
  -- Wrapped, not handed attach.run directly: the command's own args table
  -- would arrive as run()'s `deps`. run() brings the server up itself (c-4).
  -- That Claude runs outside Neovim — the inbox's own case — so the session it
  -- brings up gets the reply poller and indicator a :CodriverStart one does.
  -- Served on the server, not on run()'s result: the server comes up before
  -- the command is built, and a build that fails still leaves it listening.
  vim.api.nvim_create_user_command("CodriverAttachCmd", function()
    attach.run()
    if session.snapshot().listening then
      serve_inbox()
    end
  end, { desc = "Copy a shell command that starts a Claude linked to this Neovim" })
  vim.api.nvim_create_user_command(
    "CodriverReplies",
    replies_command,
    { desc = "Open the read-only buffer of Claude's replies to queued messages" }
  )

  -- After every command above is registered, so a keymap never fires into a
  -- command that does not exist yet.
  keymaps.apply(resolved.codriver.keys)

  -- Off unless the project opted in (c-5); gated again per-save on live role
  -- inside autosave.install() itself, since role can flip after setup() runs.
  autosave.install({ review_on_save = resolved.codriver.review_on_save, send_to_terminal = send.send })

  -- Not guarded by first_setup: the vendored setup above just (re-)created the
  -- shutdown augroup with `clear = true`, which wipes any autocmd a previous
  -- call attached to it. Re-attaching every time is correct rather than
  -- redundant — it has to come after the vendored setup either way, since
  -- attaching to a group by name before it exists raises.
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = "CodriverShutdown",
    callback = function()
      state.clear()
      unserve_inbox()
      -- Not session.stop(): the vendored shutdown autocmd in this same group
      -- has already stopped the server by now, so stop() would find nothing to
      -- do. The window is killed directly, synchronously, before Neovim goes
      -- (locked: window_lifetime).
      if M.config and M.config.tmux then
        -- A tmux window that could not be killed is not reported here: the
        -- provider has already said so at ERROR.
        session.kill_tmux_window()
      end
    end,
    desc = "Clear codriver's session role record, and kill its tmux Claude window, when Neovim exits",
  })

  -- Last, and only on request. Everything the session might notify about now
  -- has a `:Codriver*` command behind it.
  if resolved.codriver.auto_start then
    start_session(false)
  end

  return M
end

---Version of codriver itself, and of the vendored protocol layer it wraps.
---@return { codriver: string, claudecode: string }
function M.get_version()
  return {
    codriver = M.version:string(),
    claudecode = vendor().get_version().version,
  }
end

return M
