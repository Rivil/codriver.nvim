# Panel synthesis: external-terminal-tmux

Drafts judged: risk.md (14 tasks / 4 waves), mvp.md (6 / 2), verification.md (12 / 4).
I checked these draft claims against the source:
- `get_provider` falls back to native: confirmed at vendor/claudecode/terminal.lua:113-131.
- `send_at_mention` calls `terminal.open()` while Claude is unconnected: confirmed at vendor/claudecode/init.lua:343-348.
- `session.start` wraps `terminal.open` in pcall: confirmed at session.lua:201.
- The mirror check for UNLINKED_NOTE lives in tests/nvim/unlinked_guard_check.lua:436, as risk cites.
- `prompt_context.shown_path` re-derives the memory dir through `decision.memory_dir(transcript_path)` (prompt_context.lua:59). So risk's claim that the prompt "inherits it via writable_roots" is **wrong**. prompt_context.lua has to be edited.
- health.lua:98-114 `sorted_keys` runs table.sort, which raises on table entries.

## Scores

| Draft | Criteria coverage | Test-contract specificity | Granularity | Wave correctness |
|---|---|---|---|---|
| risk | 13/13. Gap: t-9 leaves out lua/codriver/hook/prompt_context.lua, so its own "prompt lists the allowed memory root" parity contract cannot go green inside its file list. | Strongest. Each risk maps to a red test: a fake runner that prefix-matches (to catch a missing `=`), a recycled `@id` after a server restart, a regex that rejects fish-unsafe quoting, the ">= 2 argv elements" exec rule, runner timeout. | Good. t-4 has 5 files, but they mirror one string and must change together. t-6 covers no criterion but is justified: a check run from inside tmux could kill windows in the live session. | Mostly correct. t-11 (health) lands in wave 3 only because of a shared-file edge with t-8 (health.lua). By data dependencies it belongs in wave 2. |
| mvp | 13/13 on paper. t-5 leaves out prompt_context.lua. The attach env leaves out the vendored no_proxy and FORCE_CODE_TERMINAL. c-7 is tested only inside a single 8-criterion e2e. | Specific where present (verbatim argv, "2.9" + `:CodriverAttachCmd`). Thin on c-12: no case for a recycled id or a module reload. "Existing allowance still passes unchanged" is a no-regression line, not a contract. | Breaks the split rule twice. t-1 spans config, the CLI layer and the provider (3 layers, 7 criteria). t-6 spans session, init, health and every real-tmux e2e (8 criteria). | Correct for its own graph, but only because the graph is collapsed. No harness/sandbox task exists, so the tmux e2e in t-6 has no isolation from the developer's live tmux. |
| verification | 13/13 with the correct files: t-8 includes prompt_context.lua. Minor issues: t-8's contract cites navigator_parity_check, which is not in its files. t-5 claims coverage of c-1/c-2/c-10/c-12 for a harness-only task. | Very strong. Contracts take the form "if X breaks, test Y fails": read paths under `<project>/.claude/` are recorded, the provider module is re-required, `#{session_attached}==0`, an `nvim --server … getpid()` probe. | t-11 is overloaded: wiring, launch e2e and failure e2e in one task, 6 criteria. t-4 has 6 files. Everything else is well-sized. | Correct. Shared-file edges (t-8←t-4, t-11←t-7) are flagged as sequencing-only, and neither pushes a task into a later wave. |

**Skeleton: risk.** It is the finest decomposition that still respects the layer rule: wiring stays separate from the real-tmux e2e. It is also the only draft whose c-6 failure path covers the `:CodriverSend`/`:CodriverAdd` route without raising (see Disagreement 1). Its two defects are fixed by grafts from verification:
- prompt_context.lua and navigator_parity_check move into the memory-wiring task.
- Scoped-entry rendering moves from the state task into the health task, so health drops from wave 3 to wave 2.

## Merged plan

```
Phase external-terminal-tmux — 14 tasks across 4 waves

Wave 1
  t-1  Validate tmux option and scoped bash_allow   [risk+verification]
       files:    lua/codriver/config.lua, tests/codriver/config_spec.lua, README.md,
                 tests/codriver/readme_spec.lua
       desc:     Add top-level `tmux` (`true` | `{ session = "..." }`, off when nil/false) to CODRIVER_KEYS. Raise
                 when the *user's* opts.claudecode.terminal.provider is set alongside it. Accept bash_allow.heads /
                 git_subcommands entries as string or `{ head|subcommand = "...", projects = {...} }`. Document
                 both in README Options.
       covers:   c-9, c-11
       depends:  —
       contract:
         - `tmux = "yes"`, `tmux = 1`, `tmux = { sesion = "x" }` each raise naming `tmux`.
         - `tmux = { session = "a:b" }`, `{ session = "a.b" }`, `{ session = "" }` each raise. tmux rewrites
           `.`/`:` itself, so an exact-match lookup would never find the session again.
         - resolve({ tmux = true }) succeeds even though claudecode_defaults injects terminal.provider = "auto"
           (config.lua:81). A clash check that reads the merged table instead of opts.claudecode fails this.
         - resolve({ tmux = true, claudecode = { terminal = { provider = "native" } } }) raises naming both
           `tmux` and `claudecode.terminal.provider`.
         - tmux unset: resolved.claudecode.terminal deep-equals the user's { provider = "external",
           split_side = "left", provider_opts = { external_terminal_cmd = … } }. external_terminal_cmd keeps
           function identity when it is a function. resolved.tmux == nil. (This is c-11's config half.)
         - bash_allow.heads = { "rg", { head = "make", projects = { "~/p" } } } resolves unchanged. Each of these
           raises naming bash_allow.heads[i]: { head = "make" }, { head = "make", projects = {} },
           { head = "", projects = { "/a" } }, projects = { "rel/p" }, { subcommand = "x", projects = … } under
           heads, { head = "make", projects = …, extra = 1 }. git_subcommands gets the mirror cases with `subcommand`.
         - readme_spec fails if the Options block stops showing `tmux = `, the `projects = {` bash_allow shape,
           or the name :CodriverAttachCmd.

  t-2  Add tmux CLI layer module   [risk+verification]
       files:    lua/codriver/tmux.lua (new), tests/codriver/tmux_spec.lua (new)
       desc:     Argv-only wrapper over `tmux`, with an injected runner and exepath. It uses no vim.* at load and runs
                 synchronously with a timeout. It provides: version probe/predicate, default session name,
                 ensure_session (bare `new-session -d`, then the window is added separately; cost: a stray shell
                 window in a fresh session), launch_window (`new-window -P -F #{window_id} -c -e…`, tagging
                 @codriver_owner), own_window (live lookup by owner token), select_window, kill_window.
       covers:   c-1, c-7, c-10, c-12
       depends:  —
       contract:
         - version: "tmux 3.0", "tmux 3.7b", "tmux next-3.6" → supported. "tmux 2.9a" → too_old, with err containing
           "2.9a" and "3.0". "tmux master" or "" → err quoting the raw string.
         - exepath("tmux") == "" → {ok=false}, err names "tmux" and "PATH", and the runner is never called.
         - session_name("/w/my.proj:x") == "codriver-my_proj_x". A trailing slash is ignored. "/w/café" keeps its
           UTF-8 bytes. "/" yields a non-empty valid name.
         - Every `-t` target begins with "=". A fake runner that prefix-matches "codriver-foobar" for
           "-t codriver-foo" makes the spec fail if `=` is dropped.
         - new-session failing with "duplicate session" is treated as success (two Neovims racing to create).
         - launch argv has `-c <dir>` verbatim and one `-e KEY=value` per entry. Values containing space, `'`,
           `"`, `$`, `\`, newline and "ü" arrive byte-equal. The Claude argv always has >= 2 elements (`env` prefix):
           a bare {"claude"} fails the spec.
         - launch_window sets @codriver_owner to the given token.
         - `-P -F` output not matching ^@%d+$ → error result, no raise.
         - own_window over list-windows lines owned by A and B returns only A's id. With only B's window it
           returns nil.
         - kill_window/select_window issue NO argv when the window's @codriver_owner differs from the token,
           or when display-message reports the window gone.
         - new-window exiting 1 with stderr "boom" → {ok=false, err containing "boom"}.
         - runner timeout → error result, never a raise.

  t-3  Build and deliver the attach command   [risk+verification]
       files:    lua/codriver/attach.lua (new), tests/codriver/attach_spec.lua (new)
       desc:     attach.env() mirrors the vendored get_claude_command_and_env: ENABLE_IDE_INTEGRATION,
                 FORCE_CODE_TERMINAL, CLAUDE_CODE_SSE_PORT, claudecode.env including CODRIVER_*, and loopback
                 no_proxy/NO_PROXY. attach.command() emits `cd -- <dir> && env K=V … <terminal_cmd or claude>`.
                 attach.run(deps) calls ensure_server, writes the `+` register (unnamed when there is no
                 clipboard) and echoes. Deps are injected.
       covers:   c-4, c-10
       depends:  —
       contract:
         - quote() never leaves a backslash inside a single-quoted run: no `'[^']*\\[^']*'` in output for a corpus
           of space, `'`, `"`, `\`, `$`, newline and non-ASCII values. This keeps the command fish-safe.
         - quote() round-trips `it's "x" $HOME \ ü` and the empty string byte-equal through
           `sh -c 'printf %s …'`. The command is a single line.
         - ensure_server returning an error → no register write, ERROR notify, nothing echoed.
         - has('clipboard') == 0 → `"` written and `+` untouched. == 1 → a g:clipboard fake's copy["+"] receives
           exactly { command }. The echo contains the command in both cases.
         - CLAUDE_CODE_SSE_PORT is the port ensure_server just returned on a cold start, not nil.
         - dir is state.serving(), not getcwd() after a `:cd` elsewhere.
         - with claudecode.terminal_cmd set, the command runs it, not a literal `claude`.

  t-4  Name :CodriverAttachCmd in unlinked text   [risk+mvp+verification]
       files:    lua/codriver/hook/decision.lua, lua/codriver/hook/notify.lua, scripts/codriver-hook.lua,
                 tests/codriver/hook_decision_spec.lua, tests/codriver/hook_notify_spec.lua,
                 tests/codriver/hook_prompt_context_spec.lua, tests/nvim/unlinked_guard_check.lua
       desc:     Reword decision.UNLINKED_NOTE, its verbatim mirror in scripts/codriver-hook.lua:59 and the
                 notify.unlinked WARN so each offers :CodriverAttachCmd alongside :CodriverStart. prompt_context
                 appends UNLINKED_NOTE, so c-13 comes through the same string. The task stays whole despite
                 7 files (every draft kept it whole): splitting it leaves the mirror check red between commits.
       covers:   c-5, c-13
       depends:  —
       contract:
         - decide_unlinked deny reason contains both ":CodriverStart" and ":CodriverAttachCmd". A linked decide()
           deny contains neither UNLINKED_NOTE nor ":CodriverAttachCmd".
         - unlinked_guard_check: every unlinked deny through the real hook (Write, Bash, dross) contains both.
         - unlinked_guard_check's source-text mirror assertion (~line 436) fails if only decision.lua is edited.
           The scripts/codriver-hook.lua fallback must equal UNLINKED_NOTE byte-for-byte.
         - hook_notify_spec: the notify.unlinked WARN contains both. This extends the existing ":CodriverStart"
           assertion at line 214.
         - hook_prompt_context_spec: build(kind = "unlinked") contains ":CodriverAttachCmd" and
           kind = "linked" does not. This catches a refactor that stops appending UNLINKED_NOTE.

  t-5  Resolve trusted Claude memory directory   [risk+verification]
       files:    lua/codriver/hook/memory_dir.lua (new), tests/codriver/hook_memory_dir_spec.lua (new)
       desc:     Pure resolve(ctx, deps) with injected fs/env/platform. It returns ONE source, in precedence order:
                 managed policy, then user settings ($CLAUDE_CONFIG_DIR or ~/.claude settings.json)
                 autoMemoryDirectory, then git-root-keyed `<projects>/<slug(git root)>/memory`, then
                 beside-transcript. It never reads project settings and never raises.
       covers:   c-8
       depends:  —
       contract:
         - autoMemoryDirectory present ONLY in <project>/.claude/settings.json or settings.local.json → the result
           is never that path. The fake fs records reads, and the spec fails if any path under
           <project>/.claude/ is opened.
         - CLAUDE_CONFIG_DIR=/c → /c/settings.json is read and $HOME/.claude/settings.json is ignored. With it
           unset, $HOME/.claude/settings.json is read.
         - A managed-settings value (darwin "/Library/Application Support/ClaudeCode/", linux
           "/etc/claude-code/") wins over the user value.
         - "~/m" expands against HOME. A relative or non-string value is ignored. Corrupt JSON falls through to
           the next source without raising.
         - project_root /r/sub with `.git` at /r (dir, or file for worktrees) and transcript
           /c/projects/-r-sub/t.jsonl → "/c/projects/-r/memory". Slug fixture: "/Users/x/my.repo" →
           "-Users-x-my-repo".
         - A git root containing non-ASCII bytes, or a slug > 200 chars → no git-root result (fail closed rather
           than emulate Claude's truncation and name another project's memory dir).
         - No git root and no setting → "/c/projects/-r-sub/memory" (today's behaviour). No transcript and no
           setting → nil.

  t-6  Sandbox tmux in the headless check harness   [risk+verification]
       files:    tests/nvim/harness.lua, tests/nvim/harness_selfcheck_check.lua
       desc:     sandbox() unsets TMUX/TMUX_PANE and points TMUX_TMPDIR into the sandbox. Adds harness.tmux(argv),
                 kill-server at teardown, fake_claude(path, probe?) (records `pwd -P`, env and the probe's output,
                 then sleeps without connecting), read_fake_claude, and tmux_shim(dir, {version, fail}) that
                 logs argv as JSON lines. Fixtures are generated at runtime, because tests/nvim may only hold
                 harness.lua and *_check.lua.
       covers:   — (enabling: every real-tmux and shim contract below runs through it)
       depends:  —
       contract:
         - selfcheck: after setup(), vim.env.TMUX is nil and `harness.tmux({"display","-p","#{socket_path}"})`
           resolves inside sandbox_root. Without TMUX_TMPDIR the socket lands in /tmp/tmux-UID and the check fails.
         - selfcheck: a server started via harness.tmux does not survive teardown, even when the check never
           called kill. `has-session` against the sandbox socket fails afterwards.
         - selfcheck: fake_claude run with env values `a 'b' "c" $d \ ü` and newline+"ü"+`$HOME`, and a cwd
           containing a space and a quote, reads both back byte-equal via read_fake_claude.

Wave 2 (depends t-1, t-2, t-5, t-6)
  t-7  Implement tmux terminal provider   [risk+verification+mvp]
       files:    lua/codriver/tmux_provider.lua (new), tests/codriver/tmux_provider_spec.lua (new)
       desc:     The vendored 7-function custom provider over codriver.tmux. Ownership is looked up live by
                 @codriver_owner = this Neovim's address+pid token, with no in-memory @id trusted.
                 open/ensure_visible/simple_toggle never launch while an owned window lives. focus_toggle
                 selects it. close kills only it. Failures are notified and recorded for take_error(), never
                 raised. cwd is state.serving().
       covers:   c-3, c-6, c-12
       depends:  t-2
       precond:  { run = "git diff --quiet -- lua/codriver/vendor", max = 0 }
       contract:
         - is_available() returns true even when tmux is missing or too old. Otherwise vendored get_provider
           (terminal.lua:113-131) falls back to a native pane, which c-6 forbids.
         - open() ×5 with an owned window alive → exactly one new-window argv in the fake log.
         - After package.loaded["codriver.tmux_provider"] = nil and a re-require, open/simple_toggle/
           focus_toggle with an own window present issue select-window and zero new-window. No in-memory
           ownership is involved.
         - A window carrying another owner token → never selected, never killed. This covers a same-named
           window and a recycled @id after a tmux server restart. open launches exactly one window tagged
           with this token.
         - ensure_visible() never launches. simple_toggle() never kills (the vendored external provider's
           toggle does).
         - When the window is reported gone, the next open() launches exactly one new window.
         - tmux missing / too old / new-window non-zero → open() does not raise. It notifies ERROR, and
           take_error() names the cause and ":CodriverAttachCmd". get_active_bufnr() returns nil. No vendored
           native module is required.
         - serving nil → error and no launch. serving "/p" with effective_config.cwd "/x" → `-c /p`.

  t-8  Scope bash_allow entries to projects   [risk+verification+mvp]
       files:    lua/codriver/hook/state.lua, tests/codriver/hook_state_spec.lua, tests/nvim/enforcement_bash_check.lua
       desc:     At every state write, resolve scoped entries against the served project via test_commands.resolve
                 (mapping head/subcommand to command). Publish flat here-only string lists, so bash.lua, the hook
                 and the prompt context stay unchanged.
       covers:   c-9
       depends:  t-1
       contract:
         - Serving P with heads = { "rg", { head = "make", projects = { P } }, { head = "cargo", projects = { Q } } }
           → published bash_allow.heads == { "rg", "make" }. Serving nil → { "rg" }. Serving "/w/ab" when
           P = "/w/a" → "make" absent (segment boundary). A symlink to P, or P/sub → present.
         - The same holds for git_subcommands { subcommand = "push", projects = … }.
         - enforcement_bash_check: serving P, the real hook allows `make` and `git stash list` (stash scoped to P).
           Serving Q, it refuses both. A plain-string entry is allowed in Q.
         - A role-flip republish keeps the resolution. A publish path that skips resolving writes tables into
           bash_allow, and the hook then refuses `make` in P.

  t-9  Wire memory resolver into hook and prompt   [verification+risk+mvp]
       files:    lua/codriver/hook/live.lua, lua/codriver/hook/decision.lua, lua/codriver/hook/prompt_context.lua,
                 tests/nvim/enforcement_memory_check.lua, tests/nvim/navigator_parity_check.lua
       desc:     live.ctx() computes ctx.memory_dir via memory_dir.resolve with real fs deps, so the decision core
                 stays pure. writable_roots and prompt_context.shown_path (today prompt_context.lua:59 calls
                 decision.memory_dir(transcript_path)) consume ctx.memory_dir. The existing symlinked-out/dangling
                 rejection stays.
       covers:   c-8
       depends:  t-5. Sequenced after t-4 for the shared file decision.lua only; no data dependency.
       contract:
         - enforcement_memory_check: sandbox $CLAUDE_CONFIG_DIR/settings.json autoMemoryDirectory = <sandbox>/mem
           → a navigator Write to <sandbox>/mem/note.md through the real hook is allowed.
         - The same value only in <project>/.claude/settings.local.json → the Write is denied, and the file does
           not exist afterwards.
         - Claude started in <repo>/sub (git root <repo>) → Write to projects/<slug(repo)>/memory/x.md allowed.
           projects/<slug(other)>/memory refused. projects/<slug(repo/sub)>/memory is no longer the allowance.
         - The existing "memory/ symlinked out of its parent gets no allowance" assertion stays red when that
           guard (decision.lua:205-214) is removed.
         - navigator_parity_check: the prompt context lists exactly the memory dir decide() allows. It fails if
           shown_path still re-derives the dir from transcript_path.

  t-10 Report Claude's terminal in checkhealth   [verification+risk]
       files:    lua/codriver/health.lua, tests/nvim/health_check.lua
       desc:     Replace check_terminal_provider with a "Claude opens in" report: the in-editor provider, or the tmux
                 session name plus server socket path. With tmux configured, OK or ERROR comes from tmux.version().
                 check_bash_allowlist lists scoped entries with their projects instead of feeding tables to
                 sorted_keys.
       covers:   c-7, c-9
       depends:  t-1, t-2, t-6
       contract:
         - tmux unset → output contains "in-editor" and the configured provider name, and no tmux line.
         - tmux = { session = "w" }, shim printing "tmux 3.4" → OK line containing "tmux", "3.4", "w" and the
           server socket path. tmux = true → names `codriver-<basename>`.
         - shim "tmux 3.0" → OK. "tmux 2.9a" → ERROR containing "2.9a" and "3.0". No tmux on PATH → ERROR
           naming "tmux" and "PATH".
         - Health and :CodriverStart share tmux.version: a version health errors on also fails start.
         - bash_allow.heads with { head = "make", projects = { "/p" } } → `:checkhealth codriver` completes without
           a Lua error (today health.lua:98-114 table.sorts tables) and lists "make" with "/p".

Wave 3 (depends t-1, t-3, t-6, t-7)
  t-11 Wire tmux provider into session lifecycle   [risk+verification]
       files:    lua/codriver/init.lua, lua/codriver/session.lua, tests/codriver/session_spec.lua,
                 tests/nvim/tmux_wiring_check.lua (new)
       desc:     When config.tmux is set, setup() injects tmux_provider as resolved.claudecode.terminal.provider.
                 session.start keeps its pcall(terminal.open) and then turns take_error() into terminal_error.
                 session.stop and VimLeavePre kill the owned window synchronously. Registers
                 :CodriverAttachCmd → attach.run.
       covers:   c-4, c-6, c-11
       depends:  t-1, t-3, t-6, t-7
       precond:  { run = "git diff --quiet -- lua/codriver/vendor", max = 0 }
       contract:
         - tmux_wiring_check, shim reporting "tmux 2.9a": the :CodriverStart line contains "2.9a" and
           ":CodriverAttachCmd", snapshot().listening stays true, and no buffer has buftype=terminal.
         - PATH without tmux: the line names "tmux" and ":CodriverAttachCmd". A following :CodriverAdd <file>
           (send_at_mention's unconnected terminal.open() path) opens no terminal buffer and raises no Lua error.
         - shim new-window exits 1 with stderr "boom" → "boom" appears in the start line.
         - :CodriverStop → the shim log has `kill-window` for the owned @id. A child nvim's exit (VimLeavePre) logs
           `kill-window` before the process ends.
         - tmux unset: the shim log stays EMPTY across :CodriverStart/:CodriverAdd/:CodriverStop. A user custom
           provider receives open() with split_side "left". terminal_env_check's recording provider still
           receives exactly one open on :CodriverStart. (This is c-11's runtime half.)
         - :CodriverAttachCmd exists after setup() and dispatches to attach.run.

Wave 4 (depends t-11)
  t-12 Verify tmux launch env and placement   [risk+verification]
       files:    tests/nvim/tmux_launch_check.lua (new)
       desc:     Real tmux on the sandbox socket. The server is started BEFORE setup() with poisoned
                 CODRIVER_*/CLAUDE_CODE_SSE_PORT in its global env. fake_claude is the terminal_cmd.
       covers:   c-1, c-2, c-10
       depends:  t-11
       precond:  { run = "tmux -V | grep -Eq 'tmux (next-)?([3-9]|[1-9][0-9])\\.'", max = 0 }
       contract:
         - tmux = true, project basename "my.proj", no session → "codriver-my_proj" is created with
           #{session_attached} == 0, and Claude is in a new window carrying this Neovim's owner tag.
         - tmux = { session = "work" } with "work" pre-created → the window lands in "work" and no codriver-*
           session is created. A pre-existing "codriver-my_proj-old" is never reused.
         - fake_claude's CLAUDE_CODE_SSE_PORT == snapshot().port and its lockfile exists. ENABLE_IDE_INTEGRATION ==
           "true". CODRIVER_STATE_FILE and CODRIVER_NVIM_ADDRESS equal Neovim's, not the poisoned server env.
         - The probe `nvim --server $CODRIVER_NVIM_ADDRESS --remote-expr 'getpid()'` returns this Neovim's pid.
         - The hook run with the captured env on a navigator Edit → the decision is linked, the reason never
           contains UNLINKED_NOTE, and no unlinked WARN reached Neovim.
         - Project dir `it's "a" $x ü` and claudecode.env.CODRIVER_PROBE = `a 'b' "c" $d \ ü` → the captured
           `pwd -P` == fs_realpath(dir), and every env value is byte-equal.

  t-13 Verify single window per Neovim   [risk+verification]
       files:    tests/nvim/tmux_reuse_check.lua (new), tests/nvim/tmux_multi_instance_check.lua (new)
       desc:     Real tmux, with a fake_claude that never connects. Reuse: hammer the commands while Claude is
                 starting. Multi: the check process (A) and a runtime-spawned child nvim (B) share
                 { session = "shared" }.
       covers:   c-3, c-12
       depends:  t-11
       precond:  { run = "tmux -V | grep -Eq 'tmux (next-)?([3-9]|[1-9][0-9])\\.'", max = 0 }
       contract:
         - Reuse: :CodriverStart, :CodriverSend, :CodriverAdd <file>, :CodriverFocus, :CodriverStart, :Codriver
           before any connect → exactly 1 window tagged with this Neovim's owner token, @id unchanged.
           :CodriverFocus makes it #{window_active}.
         - Reuse: after the fake Claude exits (window gone), :CodriverStart → exactly 1 new window.
         - Multi: A and B each :CodriverStart → "shared" holds 2 windows with distinct owner tags. B :CodriverStart
           again → still 2. Ownership keyed on session or window name would give 1.
         - Multi: A :CodriverFocus → A's @id is the active window, and B's still exists.
         - Multi: A :CodriverStop → A's window is gone and B's is present. A :CodriverStart again. B exits
           (VimLeavePre) → B's window is gone and A's re-created window survives.

  t-14 Verify attach command end to end   [risk+verification]
       files:    tests/nvim/attach_cmd_check.lua (new)
       desc:     From a cold Neovim (no server), run :CodriverAttachCmd. Then run the register contents under
                 sh, bash and zsh (fish when found) in a hostile project dir, with fake_claude as `claude`.
       covers:   c-4, c-10
       depends:  t-11
       precond:  { run = "command -v sh && command -v bash", max = 0 }
       contract:
         - The server is listening after the command. Headless (no clipboard), the `"` register holds the
           command, whose CLAUDE_CODE_SSE_PORT == snapshot().port.
         - For each shell, run from an unrelated cwd: the recorded `pwd -P` == realpath(`it's "q" $x ü`), and
           CLAUDE_CODE_SSE_PORT, ENABLE_IDE_INTEGRATION, CODRIVER_STATE_FILE, CODRIVER_NVIM_ADDRESS and a
           claudecode.env value `a 'b' "c" $d \ ü` are byte-equal to Neovim's.
         - Drift: the attach env equals, key for key, the env a recording provider receives from vendored
           terminal.open() with tmux unset, including no_proxy loopback and FORCE_CODE_TERMINAL. If attach
           omits a key, this fails.
         - The hook run with the captured env → linked, with no UNLINKED_NOTE.
```

## Coverage

| Criterion | Tasks |
|---|---|
| c-1 tmux window in configured/created session, cwd | t-1, t-2, t-12 |
| c-2 session env with pre-existing server, linked | t-2, t-12 |
| c-3 never a second Claude, incl. while starting | t-7, t-13 |
| c-4 :CodriverAttachCmd | t-3, t-11, t-14 |
| c-5 refusals name :CodriverAttachCmd | t-4 |
| c-6 failure reported, no native fallback, server up | t-7, t-11 |
| c-7 checkhealth terminal + tmux version | t-2, t-10 |
| c-8 memory dir via autoMemoryDirectory / git root | t-5, t-9 |
| c-9 project-scoped bash_allow | t-1, t-8, t-10 |
| c-10 byte-for-byte cwd/env | t-2, t-3, t-12, t-14 |
| c-11 tmux off = today | t-1, t-11 |
| c-12 two Neovims, one session | t-2, t-7, t-13 |
| c-13 unlinked prompt context names :CodriverAttachCmd | t-4 |

Locked decisions:
- tmux_config → t-1, t-11
- tmux_session → t-1, t-2
- window_lifetime → t-11, t-13
- bash_allow_scope → t-1, t-8
- memory_dir_trust → t-5, t-9

Unlocked decisions:
- attach_cmd_delivery → t-3
- tmux_focus → t-7, t-13

## Disagreements

1. **How a tmux failure reaches the user (c-6).**
   - **What diverged:**
     - mvp: provider.open() raises, and session.start's existing pcall (session.lua:201) turns the raise into terminal_error.
     - risk: the provider never raises. It notifies, records the failure for take_error(), and session.start reads take_error() after its pcall.
     - verification: session.start bypasses vendored terminal.open and calls the provider's launch directly, because vendored M.open (terminal.lua:593-597) discards the provider's return value.
   - **Default:** risk (t-7, t-11).
   - **Why it matters:**
     - `:CodriverSend`/`:CodriverAdd` are the vendored commands renamed. While Claude is unconnected they reach `terminal.open()` from send_at_mention (vendor init.lua:348) with no pcall. Under mvp a broken tmux becomes a Lua error thrown from a user command.
     - verification's direct call gives Start a second launch path beside the vendored one, so the c-3 guard has to hold on two routes.
     - risk keeps one route. Its cost is a small piece of out-of-band state (take_error).

2. **Window ownership identity (c-3, c-12).**
   - **What diverged:**
     - mvp: the provider holds the window's `@window_id` in memory.
     - risk: the provider caches the `@id`, plus an `@codriver_owner` token (address+pid) that is checked before every select or kill.
     - verification: no in-memory state at all. Ownership is a live lookup by `@codriver_owner = v:servername`.
   - **Default:** the merged plan combines two of these: verification's live lookup with risk's address+pid token (t-2, t-7). No single draft proposed exactly this.
   - **Why it matters:**
     - A cached id fails c-3 after a module reload (verification) and can point at a recycled `@id` after a tmux server restart (risk).
     - A bare servername can be reused by a later Neovim started with a fixed `--listen` address. That Neovim would adopt, focus or kill a crashed predecessor's orphan Claude, whose port is dead.
     - Reviewers may prefer one draft's scheme whole.

3. **Memory-dir resolution (c-8): which sources count, and where the I/O lives.**
   - **What diverged:**
     - mvp adds autoMemoryDirectory AND the git-root dir as separate writable roots (a union). risk and verification pick one dir by precedence: managed, then user, then git-root, then beside-transcript.
     - risk does the settings I/O inside decision.writable_roots, using default io deps. mvp and verification do it in live.ctx and keep decision pure.
     - Only risk fails closed when the git root is non-ASCII or the slug is over 200 chars.
   - **Default:** precedence, live.ctx, and risk's fail-closed slug rule (t-5, t-9).
   - **Why it matters:**
     - Every root here becomes navigator-writable. The union widens the write surface beyond what c-8 asks.
     - I/O inside decision would make the pure decision specs depend on the filesystem.
     - Getting the slug wrong grants writes into another project's memory dir.

4. **Decomposition size and where e2e lives.**
   - **What diverged:**
     - mvp: 6 tasks. One task covers config + CLI + provider; one task covers wiring + health + every real-tmux e2e (8 criteria). There is no harness task.
     - verification: 12 tasks. Launch e2e and failure e2e are folded into the wiring task (6 criteria).
     - risk: 14 tasks. Wiring has a shim-based check, and real-tmux e2e is split into three wave-4 tasks.
   - **Default:** risk's structure.
   - **Why it matters:**
     - mvp's t-1 and t-6 break the more-than-2-layers split rule, and one red e2e there blocks c-1…c-12 at once.
     - Without a harness task, nothing guarantees that a check run from inside tmux won't create or kill windows in the developer's live session.
     - The cost is 14 commits instead of 6.

5. **Attach-command quoting and fish.**
   - **What diverged:**
     - risk keeps `'` and `\` outside single quotes. The result is valid in sh, bash, zsh and fish, and fish is exercised when present.
     - mvp and verification use plain POSIX `'\''`. verification explicitly declares fish unverified.
   - **Default:** risk's quoting, plus verification's sh/bash/zsh round-trip (t-3, t-14).
   - **Why it matters:** c-4 says "any terminal on this host". A fish user pasting a value that contains `\` gets corrupted bytes under POSIX-only quoting, which breaks c-10.

6. **Scope of the attach env (c-4).**
   - **What diverged:**
     - mvp builds only the 4 session vars plus claudecode.env.
     - risk and verification mirror the vendored get_claude_command_and_env (FORCE_CODE_TERMINAL, loopback no_proxy/NO_PROXY) and pin it with a drift or parity check against a recording provider.
   - **Default:** mirror plus parity (t-3, t-14).
   - **Why it matters:** for a user with HTTP(S)_PROXY set, a Claude lacking the loopback no_proxy cannot reach the localhost server. The attach command would then yield a Claude that never links, which fails c-4.

7. **Atomicity of scoped bash_allow, and where health renders it.**
   - **What diverged:**
     - mvp does config + state + health in one task, so no commit exists in which the new shape is accepted but unhandled.
     - risk and verification split config (wave 1) from state (wave 2). risk puts the health rendering in the state task, which pushes health to wave 3 through a shared-file edge. verification puts it in the health task.
   - **Default:** split, with verification's placement (t-1, t-8, t-10).
   - **Why it matters:** between t-1 and t-8/t-10, a user who configures a scoped entry gets raw tables published to the hook and a crashing `:checkhealth` (health.lua:98-114). This is acceptable on a phase branch, but it is a real intermediate breakage.

8. **tmux socket visibility (raised only by risk).**
   - **What diverged:** risk flags that this user's shell aliases `tmux` to `tmux -L ld`. A codriver started outside tmux creates its session on the default socket, which `tmux attach` from that shell won't see. mvp and verification are silent on this.
   - **Default:** health reports the server socket path (t-10). No `socket` option is added, because the locked tmux_config shape is `true | { session }`.
   - **Why it matters:** this breaks the decision's own "attach once from another terminal" story for the plan's primary user. A real fix needs the human to reopen a locked, one-way decision.

9. **README in scope.**
   - **What diverged:** risk and verification document `tmux`, the scoped bash_allow shape and :CodriverAttachCmd in the README, pinned by readme_spec. mvp drops docs because no criterion requires them and readme_spec (lines 49-75) checks only the four existing keys.
   - **Default:** include (t-1).
   - **Why it matters:** this is low risk either way. Without it, two user-facing config shapes ship undocumented. One of them is a one-way locked decision (bash_allow_scope).
