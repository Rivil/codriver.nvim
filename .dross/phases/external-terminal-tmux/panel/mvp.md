# Planner draft — mvp lens

```
Phase external-terminal-tmux — 6 tasks across 2 waves

Wave 1
  t-1  Add tmux option and tmux terminal provider
       files:    lua/codriver/config.lua, lua/codriver/tmux.lua (new),
                 tests/codriver/tmux_spec.lua (new), tests/codriver/config_spec.lua
       covers:   c-1, c-2, c-3, c-6, c-10, c-11, c-12
       desc:     config.resolve accepts top-level `tmux` (`true` | `{ session = "..." }`), raises when it
                 is set alongside a user-supplied claudecode.terminal.provider (the merged "auto" default
                 doesn't count), and injects the provider table from the new lua/codriver/tmux.lua
                 as claudecode.terminal.provider. Without `tmux` it leaves the user's claudecode.terminal
                 untouched. The provider implements the vendored seven-function contract. Its default
                 session is `codriver-<basename>` with `.`/`:` → `_`, created detached if missing. Claude
                 opens via argv (no shell): new-window -c <session project dir> plus one -e KEY=VALUE
                 per env entry. The window is tracked by its @window_id, held in memory for this
                 Neovim only. open/focus_toggle/simple_toggle run select-window when that id still
                 exists instead of creating a window, and close() kills only that id. is_available()
                 always returns true. open() raises a reason that names :CodriverAttachCmd when tmux
                 is missing, `tmux -V` < 3.0, or the launch exits non-zero. tmux calls go through an
                 injectable runner.
       contract: - resolve({ tmux = true, claudecode = { terminal = { provider = "native" } } }) raises
                   naming both `tmux` and `claudecode.terminal.provider`; resolve({ tmux = true }) does not
                 - resolve({ claudecode = { terminal = { provider = "external", split_side = "left",
                   provider_opts = { external_terminal_cmd = "x %s" } } } }) returns those three values
                   verbatim (c-11)
                 - project dir "/tmp/my.proj:x" → session name "codriver-my_proj_x"
                 - open() with env value `a b'"$é` and cwd `/p q/'$é` → runner receives argv elements
                   `-c`, `/p q/'$é` and `-e`, `K=a b'"$é` unchanged (no quoting layer)
                 - second open() while the recorded @id still exists (fake list-windows) issues
                   select-window -t @id and no new-window (c-3)
                 - a window with the same name but a different @id in the session is never selected
                   or killed by focus_toggle/close (c-12)
                 - fake runner reporting "tmux 2.9" → open() raises, the message contains "2.9" and
                   ":CodriverAttachCmd"; is_available() still returns true so the vendor never
                   falls back to native (c-6)
       depends:  —

  t-2  Add :CodriverAttachCmd with shell-safe command builder
       files:    lua/codriver/attach.lua (new), lua/codriver/init.lua, tests/nvim/attach_cmd_check.lua (new)
       covers:   c-4, c-10
       desc:     New pure builder that turns (project dir, env table, "claude") into
                 `cd '<dir>' && env K='v' … claude`, using POSIX single-quote escaping
                 (' → '\''), never &shell-dependent shellescape. :CodriverAttachCmd, registered in
                 setup(), calls session.ensure_server(). It builds the env from the live port
                 (CLAUDE_CODE_SSE_PORT), ENABLE_IDE_INTEGRATION=true and the resolved
                 claudecode.env (CODRIVER_STATE_FILE, CODRIVER_NVIM_ADDRESS), writes the command to
                 `+` (unnamed register when has('clipboard') == 0) and echoes it.
       contract: - :CodriverAttachCmd from cold → session.snapshot().listening is true afterwards
                 - register holds a command that, run with `sh -c` from an unrelated cwd with a fake
                   `claude` first on PATH that dumps `pwd` and env to a file, yields pwd equal to a project
                   dir named `it's a $dir "é"` and CLAUDE_CODE_SSE_PORT, ENABLE_IDE_INTEGRATION,
                   CODRIVER_STATE_FILE, CODRIVER_NVIM_ADDRESS plus a claudecode.env value `x'"$é`
                   byte-equal to what Neovim holds (c-10)
                 - dropping the '\'' escape makes the `it's` dir case fail to cd
       depends:  —

  t-3  Name :CodriverAttachCmd in unlinked refusals
       files:    lua/codriver/hook/decision.lua, lua/codriver/hook/notify.lua, scripts/codriver-hook.lua,
                 tests/codriver/hook_decision_spec.lua, tests/codriver/hook_notify_spec.lua
       covers:   c-5, c-13
       desc:     Rewrite decision.UNLINKED_NOTE, its verbatim mirror in scripts/codriver-hook.lua and the
                 unlinked notification text in notify.lua so each offers :CodriverStart *or*
                 :CodriverAttachCmd as the way to link. prompt_context already appends
                 decision.UNLINKED_NOTE, so it changes too (c-13).
       contract: - decide_unlinked deny reason contains both ":CodriverStart" and ":CodriverAttachCmd"
                 - notify.refused for an unlinked call contains both
                 - prompt_context.build(kind = "unlinked") text contains ":CodriverAttachCmd"
                   (existing hook_prompt_context_spec assertion extended)
                 - the existing script-mirror check still finds decision.UNLINKED_NOTE verbatim in
                   scripts/codriver-hook.lua (the INDETERMINATE + unlinked path), so editing one copy
                   alone fails it
       depends:  —

  t-4  Scope bash_allow entries to projects
       files:    lua/codriver/config.lua, lua/codriver/hook/state.lua, lua/codriver/health.lua,
                 tests/codriver/config_spec.lua, tests/codriver/hook_state_spec.lua
       covers:   c-9
       desc:     config accepts each bash_allow.heads / git_subcommands entry as a non-empty string
                 or `{ head|subcommand = "...", projects = { ... } }`. state.write resolves them
                 against the serving project dir through test_commands.resolve (mapping head/subcommand
                 → command) and publishes flat string lists, so bash.lua and the hook stay unchanged.
                 health's allowlist report only gets those flat lists, plus scoped entries labelled
                 with their projects, so table keys never reach it.
       contract: - entry { head = "make", projects = { A } } published while serving B → record.bash_allow.heads
                   lacks "make"; serving A (or A/sub) → contains it
                 - plain "jq" is present in both A and B records
                 - before set_serving (no project dir) the scoped entry is absent (fails closed)
                 - { head = "make" } without projects, or { head = 1 } → config.resolve raises naming
                   bash_allow.heads[i]
                 - :checkhealth with a scoped entry configured does not raise (sorted_keys on a table key)
       depends:  —

  t-5  Follow Claude's real memory dir in write allowance
       files:    lua/codriver/hook/live.lua, lua/codriver/hook/decision.lua,
                 tests/codriver/hook_decision_spec.lua, tests/nvim/enforcement_memory_check.lua
       covers:   c-8
       desc:     live.ctx adds `memory_dirs` from two sources. The first is autoMemoryDirectory read
                 only from $CLAUDE_CONFIG_DIR (or ~/.claude)/settings.json and the managed-settings
                 file; project .claude/settings*.json is never read. The second is the git-root-keyed
                 dir `<projects dir of transcript>/<slug(git root)>/memory`, used when project_root is
                 below its git root. decision.writable_roots adds each as a kind="memory",
                 descendants_only root, with the same symlink/dangle rejection as today.
       contract: - autoMemoryDirectory=/X in sandboxed $CLAUDE_CONFIG_DIR/settings.json → navigator Write
                   to /X/note.md allowed
                 - the same value only in <repo>/.claude/settings.json or settings.local.json → Write to
                   /X/note.md refused (fails closed)
                 - Claude started in <repo>/sub with transcript under projects/<slug(repo/sub)>/ →
                   Write to projects/<slug(repo)>/memory/n.md allowed; projects/<slug(other)>/memory refused
                 - existing transcript-adjacent memory allowance still passes unchanged
       depends:  —

Wave 2 (depends t-1)
  t-6  Wire tmux window lifetime, health, end-to-end check
       files:    lua/codriver/session.lua, lua/codriver/init.lua, lua/codriver/health.lua,
                 tests/nvim/tmux_check.lua (new)
       covers:   c-1, c-2, c-3, c-6, c-7, c-10, c-11, c-12
       desc:     session.stop() and the VimLeavePre autocmd call tmux.close(), which kills only this
                 Neovim's window and does nothing when tmux is off. check_terminal_provider reports
                 "tmux (session S)" with OK when tmux is on PATH at >= 3.0, or an ERROR naming the
                 missing binary or the version found. Without tmux it reports the in-editor provider as
                 today. The new check drives a real tmux in a sandboxed TMUX_TMPDIR, with TMUX unset
                 and claudecode.terminal_cmd set to a fake claude script. The script dumps pwd and env,
                 runs scripts/codriver-hook.lua on a navigator Write payload, then sleeps without
                 connecting.
       contract: - :CodriverStart with no session existing → `tmux has-session -t codriver-<base>` succeeds
                   and the new window's dumped pwd equals the session project dir (c-1)
                 - tmux server started *before* the nvim → dumped env still has CLAUDE_CODE_SSE_PORT ==
                   the live port and CODRIVER_STATE_FILE/CODRIVER_NVIM_ADDRESS == Neovim's; the hook run
                   from inside the window denies with the linked navigator reason and its output
                   lacks UNLINKED_NOTE (c-2)
                 - project dir with spaces, `'`, `"`, `$`, `é` → dumped pwd/env byte-equal (c-10)
                 - while the fake Claude is still unconnected, :CodriverStart, :CodriverSend, :CodriverAdd
                   and :CodriverFocus leave `list-windows` count at 1 (c-3)
                 - a second nvim (spawned via vim.system) pointed at the same session gets its own
                   window (count 2); the first's :CodriverFocus selects its own @id and its :CodriverStop
                   leaves the other window alive (c-12)
                 - :CodriverStop kills the window; nvim exit (VimLeavePre) kills it too
                 - PATH containing only a fake `tmux` that prints "tmux 2.9" → :CodriverStart notify line
                   contains "2.9" and ":CodriverAttachCmd", the server is still listening and no buffer
                   with buftype=terminal exists (c-6); with no tmux on PATH the line names "tmux"
                 - health output with tmux configured contains OK + the version; with the fake 2.9 an
                   ERROR containing "2.9"; with no tmux an ERROR naming "tmux" (c-7)
                 - with tmux unset :CodriverStart opens a buftype=terminal buffer and no tmux session
                   is created (c-11)
       preconditions: tmux >= 3.0 on PATH for the real-tmux scenarios — run `tmux -V`, exit 0 required
       depends:  t-1
```

## Coverage

| Criterion | Tasks |
|---|---|
| c-1 | t-1, t-6 |
| c-2 | t-1, t-6 |
| c-3 | t-1, t-6 |
| c-4 | t-2 |
| c-5 | t-3 |
| c-6 | t-1, t-6 |
| c-7 | t-6 |
| c-8 | t-5 |
| c-9 | t-4 |
| c-10 | t-1, t-2, t-6 |
| c-11 | t-1, t-6 |
| c-12 | t-1, t-6 |
| c-13 | t-3 |

13/13 covered.

## Judgment calls

- **Provider seam.** Chose to inject a codriver-owned table into the vendored custom-provider slot (`claudecode.terminal.provider`, validated in vendor terminal.lua). Rejected wrapping or forking vendor terminal calls, because r-02 forbids vendor edits and the table slot is the documented contract.
- **c-3 needs no Send/Add/Focus wrappers.** Chose to put "never a second Claude" in provider.open(), keyed on window id. Rejected per-command guards, because every vendor path (send_at_mention unconnected → terminal.open, ensure_visible → open(…, false), focus_toggle) already goes through the provider.
- **is_available() is always true.** The vendor silently falls back to native when a custom provider says unavailable, which would break c-6's "no in-editor pane". So failures raise from open(), and session.start's existing pcall turns them into `terminal_error` on the result line. No new session.lua error path is needed.
- **Env via `-e` argv, not shell-quoted.** Chose tmux `new-window -c/-e` argv through vim.system. Rejected `set-environment` or a quoted `env …` window command: argv removes the quoting surface for c-10, and per-window `-e` beats a server env that predates Neovim (c-2). Risk the executor must resolve: `new-session -e` needs tmux 3.2, so on 3.0–3.1 the session's initial shell window has to be created bare.
- **Attach-cmd env is rebuilt, not shared with the vendor.** The vendor's `get_claude_command_and_env` is a local, so it can't be reached without editing vendor/. Rejected exposing it via a vendor patch (r-02). The duplication is pinned by t-2's byte-equality contract.
- **c-9 resolved at publish time in state.lua.** Mirrors how test_commands is resolved against the serving dir, leaving bash.lua, decision.lua and prompt_context untouched. Rejected resolving in the hook (bash.effective_allowlist with project_dir), which would touch the enforcement core for no criterion gain.
- **c-8 computed in live.ctx, consumed in decision.writable_roots.** Filesystem reads stay in the hook-process layer and the decision core stays pure. The git-root dir is derived from the transcript's projects dir, so CLAUDE_CONFIG_DIR is honoured automatically.
- **Health merged into t-6, not its own task.** Its c-7 assertions sit in tmux_check.lua next to the fake-tmux PATH setup they need. Rejected a separate health task that would rebuild the same fake-tmux scaffolding.
- **No README / ARCHITECTURE task.** No criterion requires docs. readme_spec checks only existing keys, so adding `tmux` breaks nothing. Dropped under the mvp lens; ship can update ARCHITECTURE.
- **Wave 1 file overlaps accepted.** config.lua (t-1/t-4), decision.lua and hook_decision_spec (t-3/t-5), init.lua (t-2/t-6) and health.lua (t-4/t-6) overlap only in disjoint regions. Rejected serialising them into extra waves, because no task needs another's output — only sequential execution order.
- **t-4 spans 5 files (2 are specs).** Kept as one task because health must stop seeing table keys in the same change that introduces them. Splitting would leave a commit where :checkhealth raises.
