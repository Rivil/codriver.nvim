# Planner draft — lens: risk

Failure modes drive the graph. Each risk below has exactly one owning task; the
contract names the test that goes red when that risk materialises.

Risk register (owner in brackets):

- R1 bad config input: wrong types, unknown keys, provider clash, false clash on codriver's own `provider = "auto"` default [t-1]
- R2 tmux CLI misuse: prefix-matched `-t` targets, duplicate-session race, Claude argv handed to tmux's default-shell, unparseable `tmux -V` [t-2]
- R3 shell quoting of the paste-ready attach command (`'`, `\`, `$`, spaces, non-ASCII; sh/bash/zsh/fish) [t-3]
- R4 refusal/prompt text drift between decision.UNLINKED_NOTE and the copy in scripts/codriver-hook.lua [t-4]
- R5 memory-dir trust boundary: a cloned repo widening navigator writes via its own `.claude/settings*.json` [t-5]
- R6 test blast radius: a check run inside the developer's tmux (`$TMUX` set) creating or killing windows in a live session [t-6]
- R7 double-launch: vendored `send_at_mention` calls `terminal.open()` on every un-connected send; vendored `get_provider` silently falls back to native when `is_available()` is false [t-7]
- R8 cross-instance damage: reusing, focusing or killing another Neovim's window, including after a tmux server restart recycles `@id`s [t-7 logic, t-13 e2e]
- R9 scoped bash_allow leaking into the wrong project, or crashing `:checkhealth` when a table entry reaches `table.sort` [t-8]
- R10 git-root memory slug mis-derived (non-ASCII, over-long) → allowance in another project's memory dir [t-9]
- R11 tmux wiring regressing the in-editor path (c-11), or a failed launch leaving the user with nothing to do [t-10]
- R12 env not reaching Claude when the tmux server predates Neovim; byte corruption of cwd/env [t-12]
- R13 attach env drifting from the env the vendored layer gives a provider (port, no_proxy loopback) [t-14]

```
Phase external-terminal-tmux — 14 tasks across 4 waves

Wave 1
  t-1  Validate tmux option and scoped bash_allow
       files:    lua/codriver/config.lua, tests/codriver/config_spec.lua, README.md, tests/codriver/readme_spec.lua
       covers:   c-9, c-11
       desc:     Add top-level `tmux` (`true` | `{ session = "..." }`, off when nil/false) to CODRIVER_KEYS with
                 validation; raise when the *user's* opts.claudecode.terminal.provider is set alongside it. Accept
                 bash_allow.heads/git_subcommands entries as string or `{ head|subcommand = "...", projects = {...} }`.
                 Document both in README Options.
       contract: - `tmux = "yes"`, `tmux = 1`, `tmux = { sesion = "x" }` each raise naming `tmux`
                 - `tmux = { session = "a:b" }` and `{ session = "a.b" }` and `{ session = "" }` raise (tmux rewrites
                   `.`/`:` itself, so an exact-match lookup would never find the session again)
                 - `tmux = true` + `claudecode = { terminal = { provider = "snacks" } }` raises naming both keys;
                   `tmux = true` with no user provider does NOT raise even though claudecode_defaults injects "auto"
                 - tmux unset: resolved.claudecode.terminal deep-equals the user's table (split_side, provider,
                   provider_opts.external_terminal_cmd function identity preserved) — c-11's config half
                 - bash_allow.heads `{ head = "cargo" }` (no projects), `{ head = "cargo", projects = {} }`,
                   `{ head = "", projects = {"/a"} }`, `{ subcommand = "push" }` under heads each raise with the index;
                   a mixed list of strings and scoped tables resolves unchanged
                 - readme_spec fails if README Options stops showing `tmux = {` or the `projects = {` bash_allow shape
       depends:  —
       status:   pending

  t-2  Add tmux CLI layer module
       files:    lua/codriver/tmux.lua (new), tests/codriver/tmux_spec.lua (new)
       covers:   c-1, c-7, c-10, c-12
       desc:     Pure-ish wrapper over the `tmux` binary with an injected argv runner (no vim.* at load, busted-safe):
                 version probe/predicate, default session name, ensure_session, launch_window, owner tag,
                 owned(id, token), select_window, kill_window. Every call is an argv list, never a shell string.
       contract: - version("tmux 3.7b") ok; "tmux 3.0" ok; "tmux next-3.6" ok; "tmux 2.9a" → too_old naming "2.9a";
                   "tmux master"/"" → unparseable error naming the raw string; runner "not found" → missing naming `tmux`
                 - session_name("/w/my.proj:x") == "codriver-my_proj_x"; trailing slash ignored; "/w/café" keeps its
                   UTF-8 bytes; "/" yields a non-empty valid name
                 - has-session/new-window argv targets `=name` (exact) — a fake runner that prefix-matches
                   "codriver-foobar" for "-t codriver-foo" would make the spec fail if `=` is dropped
                 - new-session failing with "duplicate session" is treated as success (two Neovims racing to create)
                 - launch argv: one `-e KEY=value` per env entry with values containing space, `'`, `"`, `$`, newline
                   and "ü" passed through unmodified; `-c <dir>` unmodified; Claude argv always >= 2 elements
                   (`env` prefix) so tmux execs it directly instead of via default-shell — a bare `{"claude"}` fails it
                 - `-P -F #{window_id}` output not matching ^@%d+$ → error result, no raise
                 - kill_window/select_window issue NO argv when the window's @codriver_owner differs from the token,
                   or when display-message reports the window gone
                 - runner timeout → error result, never a raise
       depends:  —
       status:   pending

  t-3  Build and deliver the attach command
       files:    lua/codriver/attach.lua (new), tests/codriver/attach_spec.lua (new)
       covers:   c-4, c-10
       desc:     attach.run(deps): ensure_server, assemble the session env (mirrors vendored
                 get_claude_command_and_env: ENABLE_IDE_INTEGRATION, FORCE_CODE_TERMINAL, CLAUDE_CODE_SSE_PORT,
                 claudecode.env incl. CODRIVER_*, loopback no_proxy/NO_PROXY), build `cd <dir> && env K=V … <cmd>`,
                 setreg `+` (unnamed `"` without clipboard) and echo it. Deps injected for busted.
       contract: - quote() emits `'` and `\` OUTSIDE single quotes (`\'`, `\\`), so no backslash ever sits inside a
                   single-quoted run — the fish incompatibility; spec asserts no `'[^']*\\[^']*'` in output for a
                   corpus of space/quote/backslash/`$`/newline/non-ASCII values
                 - ensure_server returning error → no register write, ERROR notify, nothing echoed
                 - has('clipboard') == 0 → register `"` written, `+` untouched; == 1 → `+` written
                 - CLAUDE_CODE_SSE_PORT is the port ensure_server just returned (cold start), not nil
                 - dir is state.serving(), not getcwd() after a `:cd` elsewhere
       depends:  —
       status:   pending

  t-4  Name :CodriverAttachCmd in unlinked text
       files:    lua/codriver/hook/decision.lua, scripts/codriver-hook.lua, lua/codriver/hook/notify.lua,
                 tests/nvim/unlinked_guard_check.lua, tests/nvim/prompt_hook_check.lua
       covers:   c-5, c-13
       desc:     Extend UNLINKED_NOTE (and its verbatim mirror in scripts/codriver-hook.lua, and the
                 notify.unlinked warning) to offer :CodriverAttachCmd alongside :CodriverStart.
       contract: - unlinked_guard_check: every unlinked deny (Write, Bash, dross) contains both ":CodriverAttachCmd"
                   and ":CodriverStart"
                 - the script-composed fallback (decision core raising after an unlinked match) contains
                   ":CodriverAttachCmd" — the existing source-text mirror check fails if only decision.lua is edited
                 - prompt_hook_check: unlinked prompt context contains ":CodriverAttachCmd"; a linked Claude's context
                   does not contain UNLINKED_NOTE
       depends:  —
       status:   pending

  t-5  Resolve trusted autoMemoryDirectory and git-root slug
       files:    lua/codriver/hook/memory_dir.lua (new), tests/codriver/hook_memory_dir_spec.lua (new)
       covers:   c-8
       desc:     memory_dir.resolve(ctx, deps): managed policy > user settings ($CLAUDE_CONFIG_DIR/settings.json, else
                 ~/.claude/settings.json) autoMemoryDirectory > git-root-keyed `projects/<slug(git root)>/memory`
                 (sibling of the transcript dir) > beside-transcript. Reads via injected fs/env; never raises.
       contract: - autoMemoryDirectory present ONLY in <project>/.claude/settings.json or settings.local.json →
                   result is not that path (fail closed)
                 - CLAUDE_CONFIG_DIR=/c set: /c/settings.json read, ~/.claude/settings.json ignored
                 - managed-settings value wins over user value
                 - relative value ignored; `~/m` expanded against HOME; corrupt JSON → next source, no raise
                 - project_root /repo/sub inside git root /repo (`.git` dir or `.git` file for worktrees), transcript
                   in projects/-repo-sub/ → projects/-repo/memory
                 - git root containing non-ASCII bytes, or slug > 200 chars → no git-root result (fail closed rather
                   than emulate Claude's UTF-16/hash truncation and risk naming another project's memory dir)
       depends:  —
       status:   pending

  t-6  Sandbox tmux in the headless check harness
       files:    tests/nvim/harness.lua, tests/nvim/harness_selfcheck_check.lua
       covers:   —
       desc:     sandbox() unsets TMUX/TMUX_PANE and points TMUX_TMPDIR into the sandbox; add harness.tmux(args)
                 (sandbox server), kill-server on exit, fake_claude(path) (sh wrapper exec'ing `nvim --clean -l`
                 that writes environ()+cwd as JSON) and tmux_shim(dir, {version, fail}) logging argv as JSON lines.
                 Fixtures are generated at runtime — tests/nvim may only hold harness.lua and *_check.lua.
       contract: - selfcheck fails if, after setup(), vim.env.TMUX is non-nil or TMUX_TMPDIR resolves outside
                   sandbox_root (a check run from a tmux pane would otherwise kill-window in the live session)
                 - selfcheck fails if a server started via harness.tmux survives harness cleanup
                   (`has-session` against the sandbox socket must fail afterwards)
                 - fake_claude round-trips an env value with newline + "ü" + `$HOME` byte-identically through JSON
       depends:  —
       status:   pending

Wave 2
  t-7  Implement tmux terminal provider
       files:    lua/codriver/tmux_provider.lua (new), tests/codriver/tmux_provider_spec.lua (new)
       covers:   c-3, c-6, c-12
       desc:     Vendored 7-function custom provider over codriver.tmux. Tracks own `@id` + owner token (address+pid),
                 launches synchronously, open/ensure_visible/simple_toggle never launch while an owned window lives,
                 focus_toggle selects it, close kills only it; failures recorded for take_error() and notified.
                 cwd is state.serving(); effective_config.cwd and getcwd() are ignored.
       contract: - is_available() returns true even when tmux is missing (vendored get_provider would otherwise fall
                   back to a native pane — c-6)
                 - open() x5 with the window alive and owned → exactly one new-window argv in the fake log
                 - ensure_visible() never launches; simple_toggle() never kills (vendored external's toggle does)
                 - stored @id whose @codriver_owner is another token (recycled id after server restart) → not
                   selected, not killed, a fresh window launched
                 - window reported gone → next open() launches exactly one new window
                 - tmux missing / too old / new-window non-zero → no new-window (or one failed), take_error() names the
                   cause AND ":CodriverAttachCmd", and no vendored native module is required
                 - serving nil → error, no launch; serving "/p" with effective_config.cwd "/x" → `-c /p`
       depends:  t-2
       precond:  { run = "git diff --quiet -- lua/codriver/vendor", max = 0 }
       status:   pending

  t-8  Scope bash_allow entries to projects
       files:    lua/codriver/hook/state.lua, lua/codriver/health.lua, tests/codriver/hook_state_spec.lua,
                 tests/nvim/enforcement_bash_check.lua
       covers:   c-9
       desc:     At every state write, resolve scoped bash_allow entries against the served project via
                 test_commands.resolve (mapping head/subcommand → command), publishing plain here-only lists — the
                 hook and prompt context stay unchanged. Health renders scoped entries with their projects.
       contract: - hook_state_spec: `{ head = "cargo", projects = {"/w/a"} }` published under heads when serving /w/a,
                   absent when serving /w/b, absent when serving nil; plain "make" present in all three
                 - `/w/a` does not match serving `/w/ab` (segment boundary); a symlink to /w/a does match
                 - same for git_subcommands `{ subcommand = "push", projects = … }`
                 - enforcement_bash_check: navigator in project B is denied `cargo build`, allowed it in A; `make`
                   allowed in both
                 - `:checkhealth codriver` with a scoped entry does not raise (unresolved tables reaching
                   effective_allowlist → table.sort on tables) and names the entry's projects
       depends:  t-1
       status:   pending

  t-9  Wire memory resolver into writable roots
       files:    lua/codriver/hook/decision.lua, tests/codriver/hook_decision_spec.lua, tests/nvim/enforcement_memory_check.lua
       covers:   c-8
       desc:     decision.writable_roots takes its memory root from memory_dir.resolve (os.getenv/io deps by default),
                 keeping the existing symlinked-out/dangling rejection; prompt context inherits it via writable_roots.
       contract: - enforcement_memory_check: user-settings autoMemoryDirectory /m → navigator Write /m/x.md allowed;
                   same value set in the repo's .claude/settings.local.json only → denied
                 - Claude started in <git root>/sub → Write into projects/<slug(root)>/memory allowed
                 - existing "memory/ symlinked out of its parent gets no allowance" spec still red when broken
                 - prompt context's listed memory root equals the root decide() allows (parity)
       depends:  t-4 (shares decision.lua), t-5
       status:   pending

Wave 3
  t-10 Wire tmux provider into session lifecycle
       files:    lua/codriver/init.lua, lua/codriver/session.lua, tests/codriver/session_spec.lua,
                 tests/nvim/tmux_wiring_check.lua (new)
       covers:   c-4, c-6, c-11
       desc:     When config.tmux is set, inject tmux_provider into resolved.claudecode.terminal.provider; session.start
                 turns take_error() into terminal_error; session.stop and VimLeavePre kill the owned window
                 synchronously; register :CodriverAttachCmd → attach.run.
       contract: - tmux_wiring_check (tmux_shim on PATH): shim reports "tmux 2.9a" → :CodriverStart line contains
                   "2.9a" and ":CodriverAttachCmd", snapshot.listening stays true, no buffer has buftype=terminal
                 - PATH without tmux → line names `tmux` and ":CodriverAttachCmd"; :CodriverAdd <file> afterwards opens
                   no terminal buffer (send_at_mention's terminal.open() path)
                 - shim new-window exit 1 with stderr → that stderr text appears in the start line
                 - :CodriverStop → shim log has `kill-window` for the owned @id; a child nvim's exit (VimLeavePre)
                   logs `kill-window` before the process ends
                 - tmux unset: shim log stays EMPTY across :CodriverStart/:CodriverAdd/:CodriverStop, and the user's
                   custom provider receives open() with split_side "left" (c-11 runtime half)
                 - :CodriverAttachCmd exists after setup()
       depends:  t-1, t-3, t-6, t-7
       precond:  { run = "git diff --quiet -- lua/codriver/vendor", max = 0 }
       status:   pending

  t-11 Report Claude's terminal in checkhealth
       files:    lua/codriver/health.lua, tests/nvim/health_check.lua
       covers:   c-7
       desc:     Replace check_terminal_provider with a "Claude opens in" report: in-editor provider, or tmux session
                 name + server socket path; with tmux configured, OK/ERROR from tmux.version().
       contract: - shim "tmux 3.0" → OK line; "tmux 2.9a" → ERROR containing "2.9a"; no tmux on PATH → ERROR naming
                   `tmux` and PATH
                 - tmux unset → report names the in-editor provider and contains no tmux line
                 - tmux set → report names the session (`codriver-<basename>` or configured) and the socket path
                 - health and :CodriverStart agree: a version health errors on also fails start (same predicate)
       depends:  t-1, t-2, t-6, t-8 (shares health.lua)
       status:   pending

Wave 4
  t-12 Verify tmux launch env and placement
       files:    tests/nvim/tmux_launch_check.lua (new)
       covers:   c-1, c-2, c-10
       desc:     Real tmux on the sandbox socket, started BEFORE setup() with poisoned CODRIVER_*/CLAUDE_CODE_SSE_PORT
                 in its global env; project dir `it's "a" $x ü`; fake_claude as terminal_cmd.
       contract: - session `codriver-<sanitised basename>` absent → created detached; Claude window is a new window in it
                 - captured cwd == fs_realpath(served dir) byte-for-byte; each of the 4 session env values equals
                   Neovim's (not the poisoned server env)
                 - captured CLAUDE_CODE_SSE_PORT == snapshot().port and its lockfile exists
                 - run_hook with the captured env: decision is linked, reason never contains UNLINKED_NOTE
       depends:  t-10
       precond:  { run = "tmux -V | grep -Eq 'tmux (next-)?([3-9]|[1-9][0-9])\\.'", max = 0 }
       status:   pending

  t-13 Verify single window per Neovim
       files:    tests/nvim/tmux_reuse_check.lua (new), tests/nvim/tmux_multi_instance_check.lua (new)
       covers:   c-3, c-12
       desc:     Real tmux, fake_claude that never connects. Reuse: hammer the commands while "starting". Multi:
                 a runtime-generated child nvim shares `{ session = "shared" }` with the parent.
       contract: - reuse: :CodriverStart, :CodriverSend, :CodriverAdd, :CodriverFocus, :CodriverStart, :Codriver in one
                   tick before any connect → exactly 1 window tagged with this Neovim's owner token, @id unchanged
                 - reuse: after the fake Claude exits (window gone), :CodriverStart → exactly 1 new window
                 - multi: two windows with distinct owner tags; parent :CodriverFocus makes the parent's @id the
                   session's active window; child :CodriverStop kills only the child's; parent exit kills only its own
       depends:  t-10
       precond:  { run = "tmux -V | grep -Eq 'tmux (next-)?([3-9]|[1-9][0-9])\\.'", max = 0 }
       status:   pending

  t-14 Verify attach command end to end
       files:    tests/nvim/attach_cmd_check.lua (new)
       covers:   c-4, c-10
       desc:     From a cold Neovim (no server), :CodriverAttachCmd; run the register contents under sh, bash and zsh
                 (fish when found) with fake_claude as terminal_cmd in a hostile project dir.
       contract: - server listening after the command; headless (no clipboard) → `"` register holds the command
                 - per shell: captured cwd and the 4 session env values byte-identical to Neovim's
                 - drift: attach env equals the env a recording provider receives from vendored terminal.open()
                   for every key (incl. no_proxy loopback, FORCE_CODE_TERMINAL)
                 - run_hook with the captured env → linked, no UNLINKED_NOTE
       depends:  t-10
       precond:  { run = "command -v sh && command -v bash", max = 0 }
       status:   pending
```

## Coverage

| Criterion | Tasks |
|---|---|
| c-1 tmux window in configured/created session, cwd | t-2 (naming, ensure_session), t-12 (e2e) |
| c-2 session env even with pre-existing server, linked | t-12 (owner); t-2 (`-e` argv) |
| c-3 never a second Claude, incl. while starting | t-7 (logic), t-13 (e2e) |
| c-4 :CodriverAttachCmd | t-3 (builder/delivery), t-10 (registration), t-14 (e2e) |
| c-5 refusals name :CodriverAttachCmd | t-4 |
| c-6 failure reporting, no native fallback | t-7 (provider), t-10 (start line, e2e) |
| c-7 checkhealth terminal + tmux version | t-2 (predicate), t-11 |
| c-8 memory dir follows autoMemoryDirectory / git root | t-5 (trust + slug), t-9 (wiring, e2e) |
| c-9 project-scoped bash_allow | t-1 (shape), t-8 (resolution, enforcement, health) |
| c-10 byte-for-byte cwd/env | t-2 (argv), t-3 (quoting), t-12 (tmux e2e), t-14 (attach e2e) |
| c-11 tmux off = today | t-1 (config untouched), t-10 (runtime: zero tmux calls) |
| c-12 two Neovims, one session | t-2 (owner-tag primitives), t-7 (owner checks), t-13 (e2e) |
| c-13 unlinked prompt context names :CodriverAttachCmd | t-4 |

Locked decisions: tmux_config → t-1/t-10; tmux_session → t-1/t-2; window_lifetime → t-10; bash_allow_scope → t-1/t-8;
memory_dir_trust → t-5. Unlocked: attach_cmd_delivery → t-3; tmux_focus → t-7.

## Judgment calls

- tmux as a vendored custom-table provider injected by the wrapper; rejected bypassing the vendored terminal in session.start — :CodriverSend/Add/Focus/Open all reach `terminal.open()` inside vendor, so a bypass leaves them opening native panes (breaks c-3/c-6) with no vendor edit allowed (r-02).
- Provider `is_available()` always true; rejected reporting real availability — vendored get_provider silently falls back to native on false, which is exactly c-6's forbidden outcome.
- Synchronous tmux calls with a timeout; rejected async vim.system — single-threaded sync launch makes "while still starting" idempotency race-free without an in-flight flag; cost is a bounded UI stall.
- Window identity = `@window_id` + `@codriver_owner` user-option tag checked before every select/kill; rejected window names (collide across Neovims) and bare ids (recycled after a tmux server restart).
- Bare `new-session -d` then `new-window -e`; rejected creating the session with Claude as its first window — one launch path through the tmux 3.0 `-e` flag, and a duplicate-session race degrades to success. Cost: a stray shell window in a freshly created session.
- Exact `=name` targets everywhere; rejected plain `-t name`, which prefix-matches `codriver-foo` to `codriver-foobar`.
- Claude argv always exec'd directly (`env` prefix forces >= 2 args); rejected a single shell-string argument, which tmux runs via the user's default-shell (fish/zsh parsing, broken paths with spaces).
- User-given `session` containing `.`/`:` is a config error; rejected sanitising it — tmux rewrites those itself, so the exact-match lookup would miss and reopen forever.
- Unparseable `tmux -V` ("tmux master") is an error naming the string; accepted `next-X.Y` by number. Rejected optimistic acceptance — can't prove >= 3.0, and :CodriverAttachCmd remains as the way out.
- No `socket` option: the locked tmux_config shape is `true | { session }`. FLAG FOR HUMAN: this user's interactive shell aliases `tmux` to `tmux -L ld`; with Neovim outside tmux, codriver will create the session on the default socket and `tmux attach` from that shell will not see it. Mitigation in-plan: health reports the socket path (t-11). A fix needs a decision change, not a planner choice.
- Window cwd = the served project dir; `claudecode.terminal.cwd`/`git_repo_cwd`/`cwd_provider` ignored under tmux, rejected honouring them — c-1 says the session's project dir, and hooks are armed there.
- `:Codriver` (simple_toggle) under tmux opens-or-selects and never kills; rejected mirroring the vendored external provider's kill-on-toggle — a toggle that ends the conversation is a data-loss footgun.
- Attach command quoting keeps `'` and `\` outside single quotes so one string is valid in sh/bash/zsh/fish; rejected plain POSIX `'\''` (fish treats `\\` inside single quotes as an escape).
- Attach command honours `claudecode.terminal_cmd` (default `claude`) rather than a literal `claude` — same binary the tmux launch uses; and its env mirrors the vendored env including the no_proxy loopback (#70), owned by a drift check (t-14).
- Memory root is one source by precedence (managed > user > git-root > beside-transcript); rejected a union, which widens navigator writes for no criterion. Git-root slug fails closed on non-ASCII or > 200 chars rather than emulating Claude's UTF-16/hash rules.
- Scoped bash_allow resolved at state-write time in state.lua (same as test_commands); rejected resolving in decision at call time — keeps the hook, prompt context and unlinked path unchanged and fail-closed before :CodriverStart.
- t-6 (harness tmux sandbox) covers no criterion; kept as its own task because a check run from a tmux pane inherits `$TMUX` and would kill-window in the developer's live session — the highest blast-radius failure in the phase.
- Real-tmux e2e lives in dedicated wave-4 check tasks (t-12/13/14) and FAILS (precondition, not skip) when tmux >= 3.0 is absent; rejected skip-on-missing, which reports green without observing anything.
- t-9 sequenced after t-4 and t-11 after t-8 purely for shared files (decision.lua, health.lua); no data dependency, chosen to avoid same-wave edit conflicts.
