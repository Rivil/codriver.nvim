# external-terminal-tmux — verification lens

Built backward from test contracts: for each criterion the ideal failing test
was written first, then the smallest task that makes it satisfiable. Two facts
found while writing contracts shaped the whole graph:

- The vendored `terminal.get_provider()` (vendor/claudecode/terminal.lua:113-131)
  **falls back to `native`** when a custom table provider's `is_available()`
  returns false. A tmux provider that reports "unavailable" when tmux is
  missing would therefore open an in-editor pane, which c-6 forbids. The c-6
  contract has to observe "no `buftype=terminal` buffer exists". The contract
  for t-6 pins `is_available() == true` no matter what.
- Vendored `send_at_mention` (vendor/claudecode/init.lua:343-348) calls
  `terminal.open()` whenever Claude is **not yet connected**. So c-3's
  "while still starting" case reaches `provider.open` on every
  `:CodriverSend`/`:CodriverAdd`. The contract uses a fake `claude` that
  never connects.

Phase external-terminal-tmux: 12 tasks across 4 waves

```
Wave 1
  t-1  Add tmux CLI operations module
       files:    lua/codriver/tmux.lua (new), tests/codriver/tmux_spec.lua (new)
       covers:   c-1, c-6, c-7, c-10, c-12
       desc:     Pure module with an injected runner/exepath: parse and gate the version (>= 3.0), derive the
                 default session name, and build argv lists for has-session/new-session -d/new-window/
                 list-windows/select-window/kill-window. It also finds this Neovim's own window by a
                 `@codriver_owner` window option and turns a non-zero exit into {ok=false, err=<stderr>}.
       contract: - "tmux 2.9a" → {supported=false} with err containing "2.9a" and "3.0"; "tmux 3.0", "tmux 3.7b",
                   "tmux next-3.6" → supported; unparseable `-V` output → err quoting that output.
                 - exepath("tmux") == "" → {ok=false, err} naming "tmux" and "PATH"; the runner is never called.
                 - default_session("/x/my.app:v2") == "codriver-my_app_v2"; a non-ASCII basename passes through.
                 - every `-t` argument begins with "=" (exact match). If dropped, the spec asserting
                   `-t =codriver-app` fails, and so does the session "codriver-app-old" being matched for "codriver-app".
                 - new-window argv is a Lua list carrying `-c <dir>` verbatim and one `-e KEY=VALUE` per env
                   entry, values verbatim (`a 'b' "c" $d \ ü` byte-equal, no quoting added); it sets
                   `@codriver_owner` to the owner id given.
                 - own_window() given list-windows lines owned by "A" and "B" returns only A's id; with only
                   B's window it returns nil.
                 - new-window exiting 1 with stderr "boom" → {ok=false, err} containing "boom".
       depends:  —

  t-2  Add tmux option, scoped bash_allow to config
       files:    lua/codriver/config.lua, tests/codriver/config_spec.lua, README.md, tests/codriver/readme_spec.lua
       covers:   c-9, c-11
       desc:     Add top-level `tmux` (true | { session = "..." }, off when unset) and raise when it is set alongside
                 a user-supplied claudecode.terminal.provider. bash_allow.heads/git_subcommands entries may be a string
                 or { head|subcommand = "...", projects = {...} } (the test_commands shape). Document both in README Options.
       contract: - resolve({ tmux = true }) succeeds, even though claudecode_defaults sets terminal.provider = "auto".
                   A clash check that reads the merged table instead of opts.claudecode fails this.
                 - resolve({ tmux = true, claudecode = { terminal = { provider = "native" } } }) raises naming both
                   `tmux` and `claudecode.terminal.provider`.
                 - tmux = "yes", { session = "" }, { session = "a.b" }, { session = "a:b" }, { sesion = "x" } each raise.
                 - tmux unset: resolve({ claudecode = { terminal = { provider = "external", split_side = "left",
                   provider_opts = { external_terminal_cmd = "alacritty -e %s" } } } }).claudecode.terminal is
                   deep-equal to that input, and codriver.tmux == nil (c-11).
                 - bash_allow.heads = { "rg", { head = "make", projects = { "~/p" } } } accepted. These raise:
                   { head = "make" } (no projects), { head = "make", projects = {} }, projects = { "rel/p" },
                   { subcommand = "x", projects = {...} } under heads, { head = "make", projects = {...}, extra = 1 }.
                 - readme_spec: the Options block shows `tmux = ` and `projects = {` under bash_allow and names
                   :CodriverAttachCmd. If the README drifts, readme_spec fails.
       depends:  —

  t-3  Add Claude memory-directory resolver
       files:    lua/codriver/hook/memory_dir.lua (new), tests/codriver/hook_memory_dir_spec.lua (new)
       covers:   c-8
       desc:     Pure resolver resolve(ctx, deps) with injected read_file/exists/env/platform. Order: managed policy
                 autoMemoryDirectory, then user settings ($CLAUDE_CONFIG_DIR or ~/.claude settings.json), then git-root
                 keying (<projects>/<slug(git root)>/memory), then beside the transcript. It never reads project settings.
       contract: - $CLAUDE_CONFIG_DIR/settings.json { autoMemoryDirectory = "/m" } → "/m". With CLAUDE_CONFIG_DIR set,
                   a value only in $HOME/.claude/settings.json is ignored. With it unset, $HOME/.claude/settings.json is read.
                 - managed-settings.json (darwin "/Library/Application Support/ClaudeCode/", linux "/etc/claude-code/")
                   value wins over the user value.
                 - <project>/.claude/settings.json and settings.local.json naming "/evil" → result is never "/evil".
                   The fake fs records reads, and the spec fails if any path under <project>/.claude/ is opened.
                 - "~/m" expands against HOME; a relative value or a non-string value is ignored (falls through).
                 - project_root /r/sub with .git at /r (dir or file), transcript /c/projects/-r-sub/t.jsonl →
                   "/c/projects/-r/memory". Slug fixture: "/Users/x/my.repo" → "-Users-x-my-repo".
                 - no git root and no setting → "/c/projects/-r-sub/memory" (today's behaviour, unchanged);
                   no transcript and no setting → nil (fails closed).
       depends:  —

  t-4  Name :CodriverAttachCmd in every unlinked hint
       files:    lua/codriver/hook/decision.lua, lua/codriver/hook/notify.lua, scripts/codriver-hook.lua,
                 tests/codriver/hook_decision_spec.lua, tests/codriver/hook_prompt_context_spec.lua,
                 tests/nvim/unlinked_e2e_check.lua
       covers:   c-5, c-13
       desc:     Reword decision.UNLINKED_NOTE, its mirrored fallback in scripts/codriver-hook.lua and notify.unlinked so
                 each names :CodriverAttachCmd alongside :CodriverStart. prompt_context already appends UNLINKED_NOTE for
                 kind="unlinked", so the c-13 change comes through that, with its own assertion.
       contract: - decide_unlinked deny reason contains both ":CodriverStart" and ":CodriverAttachCmd"; a linked
                   decide() deny contains neither the note nor ":CodriverAttachCmd".
                 - prompt_context.build(kind="unlinked") contains ":CodriverAttachCmd"; kind="linked" does not.
                   This catches a refactor that stops appending UNLINKED_NOTE.
                 - the hook script's fallback UNLINKED_NOTE string equals decision.UNLINKED_NOTE byte-for-byte.
                 - unlinked_e2e_check: the real hook's refusal stdout for an unlinked navigator Edit contains
                   ":CodriverAttachCmd", and so does the matched Neovim's WARN.
       depends:  —
       precond:  {run = "grep -c 'CodriverStart' lua/codriver/hook/decision.lua scripts/codriver-hook.lua lua/codriver/hook/notify.lua", max = 3}

  t-5  Sandbox tmux and add fake-claude fixture to harness
       files:    tests/nvim/harness.lua, tests/nvim/harness_selfcheck_check.lua
       covers:   c-1, c-2, c-10, c-12 (enabling: every tmux e2e contract runs through this)
       desc:     sandbox() points TMUX_TMPDIR into the sandbox and unsets TMUX, so no check reaches the developer's tmux
                 server. Adds harness.tmux(argv), harness.kill_tmux() and harness.fake_claude(out_dir, probe?). The fake
                 claude records `pwd -P`, NUL-separated `env -0` and an optional probe script's output to absolute paths
                 baked in at creation, then sleeps without ever connecting.
       contract: - selfcheck: `harness.tmux({"display","-p","#{socket_path}"})` after starting a server resolves
                   inside harness.sandbox_root. If TMUX_TMPDIR is not set, the socket lands in /tmp/tmux-UID and the
                   check fails.
                 - selfcheck: TMUX is nil in the check process after sandbox().
                 - selfcheck: running fake_claude directly, with env value `a 'b' "c" $d \ ü` and cwd containing a
                   space and a quote, reads both back byte-equal through harness.read_fake_claude().
                 - a check that exits without kill_tmux() still leaves no server: the selfcheck asserts the sandbox
                   socket is gone after harness teardown.
       depends:  —
       precond:  {run = "tmux -V | awk '{split($2,v,\".\"); exit !((v[1]+0)>=3)}'", max = 0}

Wave 2
  t-6  Add tmux terminal provider for vendored contract
       files:    lua/codriver/tmux_provider.lua (new), tests/codriver/tmux_provider_spec.lua (new)
       covers:   c-3, c-6, c-12
       desc:     A custom table provider (setup/open/close/simple_toggle/focus_toggle/get_active_bufnr/is_available/
                 ensure_visible) over codriver.tmux. Ownership is looked up live in tmux by `@codriver_owner` = this
                 Neovim's servername, never by a cached job id. open/toggle select an existing own window instead of
                 creating one; close kills only its own window.
       contract: - is_available() returns true even when tmux.check() reports missing or too old. If it returns false,
                   vendored get_provider falls back to native, and t-11's "no terminal buffer" assertion fails.
                 - with fake ops reporting an own window: open, simple_toggle and focus_toggle issue select-window and
                   zero new-window calls. This holds after package.loaded["codriver.tmux_provider"] is cleared and the
                   module is re-required (no in-memory state carries ownership).
                 - with only another owner's window present: open issues exactly one new-window carrying this owner id.
                   close and focus_toggle never target the other owner's window id.
                 - ensure_visible() is a no-op that never creates a window. The vendored connected-send path calls it.
                 - open() failure (missing/old/launch error) → vim.notify ERROR whose text includes the tmux reason
                   and ":CodriverAttachCmd"; get_active_bufnr() → nil.
       depends:  t-1

  t-7  Add :CodriverAttachCmd with byte-exact shell quoting
       files:    lua/codriver/attach.lua (new), lua/codriver/init.lua, tests/codriver/attach_spec.lua (new),
                 tests/nvim/attach_cmd_check.lua (new)
       covers:   c-4, c-10
       desc:     attach.env(): build the launch env exactly as the vendored get_claude_command_and_env does (IDE vars,
                 port, claudecode.env, loopback no_proxy merge). attach.command(): `cd -- '<dir>' && K='v' ... <terminal_cmd
                 or claude>` with POSIX '\'' quoting. :CodriverAttachCmd runs session.ensure_server() first, then copies
                 the command to "+" (unnamed when has('clipboard')==0) and echoes it.
       contract: - attach_spec: quote() round-trips `it's "x" $HOME \ ü` and the empty string through `sh -c 'printf %s ...'`.
                   The output is one line with no newline.
                 - attach_cmd_check from cold (no server): :CodriverAttachCmd leaves session.snapshot().listening == true,
                   and the command's CLAUDE_CODE_SSE_PORT equals snapshot().port.
                 - running the yielded command under `sh -c`, `bash -c` and `zsh -c` (each one present) with
                   harness.fake_claude as `claude` on PATH: the recorded `pwd -P` equals realpath(project dir named
                   `it's "q" $x ü`). CODRIVER_STATE_FILE, CODRIVER_NVIM_ADDRESS, CLAUDE_CODE_SSE_PORT,
                   ENABLE_IDE_INTEGRATION and a claudecode.env value `a 'b' "c" $d \ ü` are byte-equal to what Neovim holds.
                 - parity: with a recording custom provider (tmux unset), :CodriverStart's env_table and the env
                   recorded from running the attach command have identical key/value sets. If attach omits no_proxy
                   or a claudecode.env key, this fails.
                 - no clipboard → getreg('"') == the command. A Lua g:clipboard fake → its copy["+"] receives exactly
                   { command }. The echoed message contains the command in both cases.
                 - ensure_server error → ERROR notify, registers untouched.
       depends:  t-5

  t-8  Wire memory-dir resolver into hook and prompt
       files:    lua/codriver/hook/live.lua, lua/codriver/hook/decision.lua, lua/codriver/hook/prompt_context.lua,
                 tests/nvim/enforcement_memory_check.lua
       covers:   c-8
       desc:     live.ctx() computes ctx.memory_dir via codriver.hook.memory_dir with real fs deps. writable_roots and
                 prompt_context.shown_path use ctx.memory_dir instead of re-deriving it from transcript_path.
       contract: - enforcement_memory_check: sandbox $CLAUDE_CONFIG_DIR/settings.json autoMemoryDirectory =
                   <sandbox>/mem → a navigator Write to <sandbox>/mem/note.md via the real hook is allowed.
                 - the same value only in <project>/.claude/settings.local.json → the Write to <sandbox>/evil/note.md is
                   denied, and the file does not exist afterwards.
                 - Claude started in <repo>/sub (git repo at <repo>), transcript under projects/<slug(repo/sub)>/ →
                   Write to projects/<slug(repo)>/memory/x.md allowed; projects/<slug(repo/sub)>/memory/x.md is
                   no longer the allowance.
                 - the prompt hook's navigator context lists exactly the memory dir the decision allowed.
                   navigator_parity_check fails if prompt_context still calls decision.memory_dir(transcript_path).
       depends:  t-3, t-4 (decision.lua edited in t-4)

  t-9  Resolve scoped bash_allow against served project
       files:    lua/codriver/hook/state.lua, tests/codriver/hook_state_spec.lua, tests/nvim/enforcement_bash_check.lua
       covers:   c-9
       desc:     At each state write, flatten bash_allow heads/git_subcommands to the entries permitted in `serving`,
                 reusing test_commands.resolve (segment boundary, ~ expansion, realpath). The hook, prompt context and
                 runnable_examples keep seeing flat string lists.
       contract: - hook_state_spec: serving=P, heads = { "rg", { head = "make", projects = { P } }, { head = "cargo",
                   projects = { Q } } } → published bash_allow.heads == { "rg", "make" }. serving=nil → { "rg" }.
                   serving=P-bar (prefix, not segment) → "make" is absent.
                 - enforcement_bash_check: navigator session serving P, the real hook allows `make` and
                   `git stash list` (subcommand scoped to P). The same config with the session serving Q refuses both.
                   A plain-string `make` entry is allowed in Q.
                 - after a role flip republish, the scoped resolution still holds. A publish that forgets to resolve
                   writes table entries into bash_allow, and the hook allowlist then refuses `make` in P.
       depends:  t-2

  t-10 Report terminal target, scoped bash_allow in health
       files:    lua/codriver/health.lua, tests/nvim/health_check.lua
       covers:   c-7, c-9
       desc:     New terminal section: "Claude opens in: in-editor terminal (provider X)" or "tmux session <name>",
                 then OK for tmux >= 3.0 on PATH or ERROR naming the missing binary / found version.
                 check_bash_allowlist lists scoped entries with their projects instead of feeding tables to
                 effective_allowlist.
       contract: - tmux unset → output contains "in-editor" and the configured provider name, and no tmux ERROR.
                 - tmux = { session = "w" }, fake `tmux` on PATH printing "tmux 3.4" → OK line containing "tmux",
                   "3.4" and "w".
                 - fake printing "tmux 2.9" → ERROR containing "2.9" and "3.0". PATH with no tmux → ERROR containing
                   "tmux" and "PATH".
                 - bash_allow.heads with { head = "make", projects = { "/p" } } → :checkhealth codriver completes
                   without a Lua error (today table.sort on mixed keys raises) and lists "make" with "/p".
       depends:  t-1, t-2

Wave 3 (depends t-2, t-5, t-6, t-7)
  t-11 Route Start/Stop/exit through tmux when configured
       files:    lua/codriver/session.lua, lua/codriver/init.lua, tests/nvim/tmux_launch_check.lua (new),
                 tests/nvim/tmux_failure_check.lua (new)
       covers:   c-1, c-2, c-3, c-6, c-10, c-11
       desc:     setup() injects tmux_provider as claudecode.terminal.provider when tmux is configured.
                 session.start() under tmux calls the provider's launch directly, so a structured error reaches the
                 result line, which then names :CodriverAttachCmd. session.stop() and VimLeavePre kill only this
                 Neovim's window. cwd is the armed project dir.
       contract: - c-1: tmux=true, project basename "my.proj", no server running → after :CodriverStart, session
                   "codriver-my_proj" exists with #{session_attached}==0. It holds one window with
                   @codriver_owner == v:servername, and fake claude's `pwd -P` == realpath(project dir).
                   tmux={session="work"} with "work" pre-created → the window lands in "work", and no "codriver-*"
                   session is created. A pre-existing "codriver-my_proj-old" is not reused.
                 - c-2: the tmux server and session are started BEFORE codriver.setup() with none of the four vars
                   (`show-environment -g` lacks them). The fake claude's env still holds CLAUDE_CODE_SSE_PORT ==
                   snapshot().port, ENABLE_IDE_INTEGRATION == "true", and CODRIVER_STATE_FILE/CODRIVER_NVIM_ADDRESS
                   equal to resolved claudecode.env. Its probe's `nvim --server $CODRIVER_NVIM_ADDRESS --remote-expr
                   getpid()` returns this Neovim's pid. Its probe runs scripts/codriver-hook.lua with a navigator Edit
                   payload, and the deny reason does not contain decision.UNLINKED_NOTE; no unlinked WARN reached Neovim.
                 - c-3: :CodriverStart ×2, :CodriverSend, :CodriverAdd <file>, :CodriverFocus while fake claude
                   never connects → exactly one window with this owner. :CodriverFocus makes it #{window_active}.
                 - c-10: project dir `it's "q" $x ü` and claudecode.env.CODRIVER_PROBE = `a 'b' "c" $d \ ü` → the
                   recorded cwd and every expected env value are byte-equal.
                 - lifetime: :CodriverStop → own window gone, and the session's other windows survive.
                 - c-6 (failure check, fake tmux binaries on PATH): no tmux / `tmux 2.9` / `-V` ok but new-window
                   exits 1 with "boom". In each case the :CodriverStart notify line names the reason ("PATH" / "2.9" /
                   "boom") and ":CodriverAttachCmd", snapshot().listening == true, and no buffer has buftype "terminal".
                 - c-11: tmux unset with fake tmux logging on PATH → :CodriverStart opens a buftype "terminal" buffer
                   and the fake tmux log is empty. terminal_env_check's recording provider still receives exactly one
                   open on :CodriverStart.
       depends:  t-2, t-5, t-6, t-7 (init.lua edited in t-7)
       precond:  {run = "mise run test", max = 0}

Wave 4 (depends t-11)
  t-12 Prove two Neovims never share a tmux window
       files:    tests/nvim/tmux_multi_instance_check.lua (new), lua/codriver/tmux_provider.lua (only if the check exposes a defect)
       covers:   c-12
       desc:     End-to-end check: the check process (A) and a spawned headless child Neovim (B) share one sandboxed
                 tmux server, and both are configured tmux = { session = "shared" }.
       contract: - A and B each :CodriverStart → "shared" holds two windows with distinct @codriver_owner values.
                   B :CodriverStart again → still two. If ownership were keyed on session or window name, B would
                   reuse A's window and the count would be 1.
                 - A :CodriverFocus → A's window is #{window_active}; B's window still exists.
                 - A :CodriverStop → A's window gone, B's still present.
                 - B exits (VimLeavePre) → B's window gone, and a window A re-created after Stop survives.
       depends:  t-11
```

## Coverage

| Criterion | Tasks |
|---|---|
| c-1  | t-1 (target/argv), t-5 (sandbox), t-11 (e2e) |
| c-2  | t-1 (`-e` argv), t-5 (fake claude probe), t-11 (predating server + linked hook) |
| c-3  | t-6 (owner lookup, no new-window), t-11 (Start/Send/Add/Focus while unconnected) |
| c-4  | t-7 |
| c-5  | t-4 |
| c-6  | t-1 (error shapes), t-6 (is_available always true), t-11 (result line, no pane, server up) |
| c-7  | t-1 (version gate), t-10 |
| c-8  | t-3 (resolver + trust), t-8 (wiring + e2e) |
| c-9  | t-2 (shape), t-9 (enforcement), t-10 (health doesn't crash) |
| c-10 | t-1 (verbatim argv), t-5 (byte round-trip fixture), t-7 (attach half), t-11 (tmux half) |
| c-11 | t-2 (config passthrough), t-11 (in-editor pane, zero tmux calls) |
| c-12 | t-1 (owner filter), t-6 (never targets foreign window), t-12 (two real Neovims) |
| c-13 | t-4 |

13/13 criteria covered.

## Judgment calls

- tmux is a vendored **custom table provider** injected by init.setup, not a codriver wrapper around the commands. The wrapper was rejected because vendored Send/Add/Focus call `terminal.open/focus_toggle` internally (init.lua:329-348, 1082-1097), so only a provider sees those paths without editing vendor/ (r-02).
- `is_available()` always returns true and failures surface from open/launch. "Report unavailable" was rejected because vendored get_provider then silently falls back to native and opens the in-editor pane c-6 forbids.
- `:CodriverStart` under tmux calls the provider's launch directly from session.start, not through vendored `terminal.open`, because vendored `M.open` discards the provider's return. The c-6 result line needs a structured error.
- Window identity is a `@codriver_owner` tmux window option (= v:servername), queried live each time. A cached job id or window name was rejected: a cached id fails c-3 after a module reload, and a name fails c-12 in a shared session.
- Env goes per window via `new-window -e` (the reason for the >= 3.0 floor). `set-environment` on the session was rejected because it leaks into a second Neovim's window in a shared session (c-12). A shell `env` prefix was rejected because it adds a quoting layer between Neovim and the value (c-10).
- Every tmux target uses `=name` exact match. tmux's default prefix/fnmatch matching would put Claude in "codriver-app-old" for project "app"; t-1 and t-11 both pin this.
- e2e checks use **real tmux**, sandboxed by TMUX_TMPDIR and with TMUX unset. Absent tmux makes them fail, not skip, because a skip is a silent green. Mocking tmux end-to-end was rejected: only a real server can prove c-2's "server predates Neovim".
- The c-6 failure check uses **fake `tmux` scripts** on PATH instead of real tmux, because "too old" and "launch fails" cannot be produced on demand from a real 3.7b.
- The attach env re-implements the vendored local `get_claude_command_and_env` in codriver.attach, guarded by a parity check against a recording provider. Exporting the vendored function was rejected because it is a vendor edit (r-02).
- The attach command honours `claudecode.terminal_cmd`, falling back to `claude`, so a configured wrapper launches the same Claude in every terminal. It is verified under sh/bash/zsh only. fish's single-quote backslash handling differs, and fish is called out as unverified rather than promised.
- Scoped bash_allow is resolved at **state-publish time** against the served project, reusing test_commands.resolve. Resolving in the hook was rejected because the record, prompt context and runnable_examples then keep flat lists, so only one layer changes.
- The memory dir is resolved in the hook process (live.ctx) by a pure resolver. Git root comes from walking up for `.git`, not from shelling out to `git`, because the hook runs on every tool call and must not gain a subprocess. The slug rule is pinned by a fixture.
- c-5 also rewords `notify.unlinked`, even though it is a WARN rather than a refusal. It is the same "how to link" sentence, and one wording beats two drifting ones.
- t-11 is serialised behind t-7 only because both edit init.lua. t-8 is serialised behind t-4 because both edit decision.lua. These are not logical dependencies.
- README docs are folded into t-2 (config surface + its readme_spec), not a standalone docs task, so every doc assertion sits beside the shape it documents.
- c-12's two-Neovim e2e is its own wave-4 task rather than part of t-11. It needs the fully wired lifetime (Stop/VimLeavePre kill), and keeping it separate keeps t-11 at four files.
