# Plan Review — external-terminal-tmux

Reviewed: 2026-12-03
Plan: 14 tasks across 4 waves

## BLOCKING
(none)

## FLAG
- [test-contract] Nothing pins how the vendored `cmd_string` becomes a tmux argv or an attach-command word. In vendored `terminal.lua:343-360`, `cmd_string` is shell text: `terminal_cmd .. " " .. cmd_args`. `init.lua:1102` passes `cmd_args` (e.g. `:ClaudeCode --resume`), and a user's `terminal_cmd` can carry flags. t-2 says the Claude argv "always has >= 2 elements (env prefix)", which reads as exec-direct. If so, `{"env", "claude --resume"}` looks for a program literally named `claude --resume`. In t-3, `<terminal_cmd or claude>` breaks the same way if it goes through `quote()`. Every contract (t-3 "runs it rather than a literal claude", t-12 fake_claude as `terminal_cmd`) uses a bare path, so both implementations pass.
  Suggestion: add a contract to t-2/t-7 and t-3 where `terminal_cmd = "<fake_claude> --flag x"` (or `cmd_args` is passed) and the fake records argv `{"--flag","x"}`. State whether `cmd_string` goes through `sh -c` (tmux) or is emitted raw (attach).

- [test-contract] t-3 has no stated behaviour for a value that contains a newline. Its quote() corpus includes a newline, and its second contract requires "the command is a single line". POSIX sh, and fish too, has no portable way to write a newline inside a single-line word (`$'…'` is bash/zsh only). A newline value therefore either breaks the single-line rule or comes through wrong. c-10 doesn't require newlines, so the implementer has to guess: reject, error, or mangle.
  Suggestion: say in t-3's contract what `attach.command()` does with a newline in the dir or an env value. Refusing with an error that names the key is the obvious choice. Then assert it.

- [wave-order] t-10 (wave 2) has the contract "health and :CodriverStart share tmux.version — a version health errors on also fails start". The :CodriverStart side only exists once t-7 (wave 2, parallel) and t-11 (wave 3) land. t-10 depends on t-1/t-2/t-6 only, so when t-10 runs this contract can't be observed failing or passing.
  Suggestion: move that assertion to t-11's tmux_wiring_check, which already shims "tmux 2.9a" for :CodriverStart. Or add t-7/t-11 to t-10's depends_on and move it to wave 3.

- [wave-order] t-9's description says it "Shares decision.lua with t-4 (sequencing only)", but its `depends_on` is `["t-5"]`. Only the wave number keeps the order (t-4 is wave 1, t-9 wave 2). Anything that schedules from `depends_on` can run t-9 next to t-4 on the same file, and t-4's UNLINKED_NOTE source-mirror check (t-4 contract 3) is exactly what a concurrent edit to decision.lua would turn red.
  Suggestion: add `"t-4"` to t-9's `depends_on` so the dependency is machine-visible.

- [preconditions] Two tasks' preconditions don't match what they need. (a) t-6's selfcheck starts a real tmux server (`harness.tmux({"display","-p","#{socket_path}"})`, plus has-session after teardown) but has no tmux precondition. t-12 and t-13 carry `tmux -V | grep …`. (b) t-14's description runs the command "under sh, bash and zsh", but its precondition is only `command -v sh && command -v bash`. On a host without zsh the executor goes ahead and the zsh leg gets silently dropped or fails. That's close to a prose gate.
  Suggestion: give t-6 the same `tmux -V` precondition as t-12/t-13, and add `command -v zsh` to t-14's precondition (or drop zsh from the description if it's optional like fish).

- [antipattern] Real-tmux and zsh become hard requirements for `mise run test`, and no task decides that. `test-nvim` runs every `tests/nvim/*_check.lua` it finds by glob. t-6's selfcheck, t-12, t-13 and t-14 need tmux >= 3.0 (and zsh) on the host. tmux isn't in `mise.toml [tools]`, and no task makes these checks skip when it's missing. Preconditions gate the executor once; they don't gate every later run. A contributor without tmux gets a red suite.
  Suggestion: decide in one of the existing tasks (t-6 owns the harness) whether the checks skip cleanly with a reason when tmux >= 3.0 or zsh is missing, or whether tmux is a declared dev dependency (README/mise). Encode that decision in a contract.

- [locked-decision, prior phase] t-5/t-9 replace a decision locked in the navigator-writes phase: `memory_dir_source` = "`<parent dir of transcript_path>/memory`; codriver does not re-derive Claude's slug". t-5 does re-derive the slug (`slug(git root)`), and decision.lua:152 and live.lua:99 still cite that decision as locked. c-8 asks for this change, but this spec has no decision recording that `memory_dir_source` is superseded, and neither task updates or removes those citations.
  Suggestion: record the supersession in spec.toml (or the prior phase's decision log) and add "doc comments citing memory_dir_source are updated" to t-9's scope.

- [test-contract] t-10 replaces `check_terminal_provider` without pinning what it already does. (a) Today it reports ERROR for `provider = "snacks"` without snacks.nvim installed, and health_check.lua has no assertion on that, so a rewrite can drop it unnoticed. (b) The new contract says tmux-unset output contains "in-editor". For a user's `provider = "external"` (which c-11 explicitly preserves) or `"none"`, Claude does not open in-editor, so c-7's "reports which terminal Claude opens in" would be wrong for them.
  Suggestion: add t-10 contracts for `provider = "external"` (no "in-editor" claim; names the external terminal) and for the snacks-missing ERROR.

- [test-contract] t-2's "every -t target starts with `=`" is broader than the targets it covers. `=` is tmux's exact-name prefix. Window-scoped commands keyed on `@id` (select_window, kill_window, display-message) either need `=<session>:@id` or don't need `=` at all. Check whether `=@3` resolves as a window id at all. If they're built as `=<session>:@id`, and own_window's list-windows is scoped to `-t =<session>`, then a user renaming the session (or `move-window`-ing Claude elsewhere) makes own_window return nil. :CodriverStart would then launch a second Claude (c-3), and :CodriverStop would leave the window behind (window_lifetime). No contract covers a renamed session.
  Suggestion: narrow the contract to name/session targets, and either look up ownership server-wide (`list-windows -a` filtered by owner token) or add a contract stating what happens after a session rename.

- [granularity] t-4 touches 7 files and t-9 touches 5, both above the split threshold. t-4's reason is sound: decision.lua, its byte-for-byte mirror in scripts/codriver-hook.lua and the mirror check have to land together. t-9's three hook modules (live, decision, prompt_context) plus two checks are coupled through `ctx.memory_dir`, so splitting it would also leave navigator_parity_check red between commits.
  Suggestion: keep both as they are. This is recorded so the threshold breach is a deliberate choice.

- [antipattern] t-12, t-13 and t-14 are verification-only. Their `files` lists hold only the new check files, not tmux.lua, tmux_provider.lua, session.lua, init.lua or attach.lua. The per-task writer works only inside a task's files. If one of these checks finds a real bug in wave-2/3 code (the likeliest place: c-2's poisoned server env, or c-3's "still starting" race), the fix is out of scope and needs a new task mid-phase.
  Suggestion: accept that cost knowingly, or add the module under test to each verify task's `files` (t-12/t-14 → tmux.lua/attach.lua, t-13 → tmux_provider.lua) so a fix can land in the same commit.

## NOTE
- [coverage] All 13 criteria are covered: c-1 t-2/t-12; c-2 t-12; c-3 t-7/t-13; c-4 t-3/t-11/t-14; c-5 t-4; c-6 t-7/t-11; c-7 t-2/t-10; c-8 t-5/t-9; c-9 t-1/t-8/t-10; c-10 t-2/t-3/t-12/t-14; c-11 t-1/t-11; c-12 t-2/t-7/t-13; c-13 t-4. t-6 covers nothing, which is right for a harness-enabler task.
- [locked-decisions] No task contradicts this spec's locked decisions. tmux_config: t-1 checks the clash against the user's `opts.claudecode`, not the merged table. tmux_session: t-2's session_name and t-12's `session_attached == 0`. window_lifetime: t-11's kill on stop and VimLeavePre. bash_allow_scope: t-1/t-8 use the test_commands entry shape through `test_commands.resolve`. memory_dir_trust: t-5's fake fs fails if any `<project>/.claude/` path is opened.
- [forbidden-actions] No task implies a rules violation. No task touches `lua/codriver/vendor/` (r-02), because the custom-table-provider path in vendored `terminal.lua:55-127` takes the 7-function provider as is. Nothing runs `dross project set` (r-01). The `git diff --quiet -- lua/codriver/vendor` precondition on t-7/t-11 only catches vendor changes left over from earlier work; it won't catch a vendor edit made during the task itself. The per-task reviewer has to catch that.
- [strength] Contracts are grounded in the vendored code, not assumed. t-7's "is_available() returns true even when tmux is missing" matches vendored `get_provider` (terminal.lua:118-126), which silently falls back to native, exactly what c-6 forbids. t-11's ":CodriverAdd on the unconnected send_at_mention terminal.open() path" matches vendored init.lua:345-348.
- [strength] Most contracts name the wrong implementation they catch, for example: t-1's "a clash check reading the merged table instead of opts.claudecode fails this", t-2's prefix-matching fake runner for a dropped `=`, t-8's role-flip republish, t-9's "fails if shown_path still re-derives from transcript_path", and t-13's "ownership keyed on session or window name would give 1".
- [strength] The c-2 check is adversarial in the right place. t-12 starts the tmux server before setup() with a poisoned global CODRIVER_*/CLAUDE_CODE_SSE_PORT env, and t-14 has a key-for-key drift test between attach.env() and what vendored terminal.open() hands a provider. Those are the two ways the env silently goes stale.

## Summary
The plan is well grounded and every criterion is covered. Nothing blocks it, but before execution pin how `cmd_string` (terminal_cmd/cmd_args) reaches tmux and the attach command, fix t-10's wave-2 contract that needs wave-3 code, and decide how the suite behaves on a host without tmux.
