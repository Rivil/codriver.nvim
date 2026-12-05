# Architecture

This document describes what the system _does_, organized by feature — one entry
per user-facing capability, never one per phase and never one per module. Read it
top-to-bottom to learn the capabilities; follow the symbol links to find the code.

Every entry follows one fixed template:

### <Feature name — a user-facing capability, not a module or a phase>

<One line: what this capability does.>

- Symbol.Name — path/to/file.ext:line
- Another.Symbol — path/to/other.ext:line

_introduced <phase-id> · extended <phase-id> · <short-sha>_

Entries are maintained automatically: dross-ship merges each phase's landmarks
into the matching feature entry (updating in place), and /dross-architecture can
regenerate the whole document from a scan of the code and git history.

<!-- entries below, alphabetical by feature -->

### Ambient review on save

While Claude is navigator and `review_on_save` is on, saving a buffer diffs it
against a per-buffer snapshot taken as of the last review, and — if anything
changed — debounces a coalesced review request through the same terminal-send
path `:CodriverSend` uses; Claude's reply is parsed for `REVIEW path:line:`
lines by a Stop hook and rendered back into the buffer as cleared-and-redrawn
extmarks, never as an Edit/Write tool call. Off by default, matching
`bash_allow`/`write_allow`'s opt-in shape.

- config.M.defaults.review_on_save — lua/codriver/config.lua:52
- snapshot.M.advance — lua/codriver/review/snapshot.lua:19
- diff.M.diff — lua/codriver/review/diff.lua:23
- debounce.M.new — lua/codriver/review/debounce.lua:24
- autosave.M.install — lua/codriver/review/autosave.lua:69
- prompt.M.build — lua/codriver/review/prompt.lua:19
- parse.M.parse — lua/codriver/review/parse.lua:20
- render.M.show — lua/codriver/review/render.lua:20
- notify.M.received — lua/codriver/review/notify.lua:35
- claude_settings.M.merge (Stop hook entry) — lua/codriver/hook/claude_settings.lua:45
- session.arm (Stop hook registration) — lua/codriver/session.lua:91

_introduced ambient-review-on-save · c7c440c_

### Attach command

`:CodriverAttachCmd` brings the server up if needed and copies one shell line —
`cd` to the served project, the session env, then `claude` (or the configured
`terminal_cmd`, kept as shell words) — to the `+` register (unnamed without a
clipboard) and echoes it; pasted into sh, bash, zsh or fish anywhere on the
host, it starts a Claude linked to this Neovim, awkward dirs and env values
arriving byte-for-byte.

- attach.run — lua/codriver/attach.lua:190
- attach.command — lua/codriver/attach.lua:112
- CodriverAttachCmd — lua/codriver/init.lua:476
- attach_cmd_check — tests/nvim/attach_cmd_check.lua:1

_introduced external-terminal-tmux · 24fd531_

### Claude in tmux

With `tmux = true` (or `{ session = "..." }`), `:CodriverStart` opens Claude in
a window of that tmux session — `codriver-<project basename>` by default,
created detached — carrying the session env even over a tmux server that
predates Neovim. Each Neovim owns one window, tagged with its address and pid
and looked up live, so Start/Send/Add/Focus never open a second Claude and two
Neovims on one session never touch each other's; Stop and Neovim exit kill it.
A missing or too-old tmux (`< 3.0`; `-rc` builds and OpenBSD's base tmux are
understood) or a failed launch is reported with `:CodriverAttachCmd` as the
way in, and `:checkhealth codriver` says which terminal Claude opens in.

- tmux.Client:launch_window — lua/codriver/tmux.lua:326
- tmux.Client:own_window — lua/codriver/tmux.lua:406
- tmux.parse_version — lua/codriver/tmux.lua:109
- tmux_provider show_or_launch — lua/codriver/tmux_provider.lua:106
- session.kill_tmux_window — lua/codriver/session.lua:234
- check_claude_opens_in — lua/codriver/health.lua:189
- check_tmux — lua/codriver/health.lua:115
- tmux_launch_check — tests/nvim/tmux_launch_check.lua:1
- tmux_reuse_check — tests/nvim/tmux_reuse_check.lua:1
- tmux_multi_instance_check — tests/nvim/tmux_multi_instance_check.lua:1
- tmux_wiring_check — tests/nvim/tmux_wiring_check.lua:1

_introduced external-terminal-tmux · 863ed60_

### Coexistence with claudecode.nvim

Codriver loads alongside a real claudecode.nvim install without shadowing its
modules, commands, shutdown augroup or health report.

- claude_commands — tests/nvim/coexistence_check.lua:54

_introduced session-bringup · f641166_

### Command surface

The vendored ClaudeCode\* commands are re-exported under `:Codriver*` names, so
codriver owns exactly one namespace.

- commands.capture — lua/codriver/commands.lua:75
- as_registered — tests/nvim/command_surface_check.lua:97

_introduced session-bringup · 7cfaf6e_

### Configurable send keymaps

Default `<leader>cs`/`<leader>cS` keymaps reach `:CodriverSend`/`:CodriverSendText`
without typing the command, rebindable or disable-able via `opts.keys` following
config.lua's existing deep-merge/unknown-key-raises convention — a key set to
`false` is omitted from the resolved table entirely rather than carried forward
falsy, so it never clobbers a user's own binding.

- config.resolve_keys — lua/codriver/config.lua:171
- keymaps.M.apply — lua/codriver/keymaps.lua:17
- keymaps_check — tests/nvim/keymaps_check.lua:1

_introduced shorten-send-commands · 4de727c_

### Dross phase reader

Reads the active dross phase and its task list (id/title/status) directly off
`.dross/state.json` and the phase's `plan.toml`, with no runtime dependency on
the `dross` binary — every missing or corrupt file degrades to a structured
unavailable result instead of raising.

- dross.M.read — lua/codriver/dross.lua:76
- dross_spec — tests/codriver/dross_spec.lua:1

_introduced phase-binding · cd03f89_

### Handover commands

`:CodriverHandover`/`:CodriverTakeback` flip the live role and notify Neovim,
unblocking or re-blocking a file edit within the same never-restarted session.
The refusal reason names the command to run, a hot-reload or repeated
`setup()` preserves whichever role was live before it, and two concurrently
live Neovim instances never share state to race on.

- handover_command — lua/codriver/init.lua:122
- NAVIGATOR_HEAD — lua/codriver/hook/decision.lua:5
- M.setup (restores role across reload) — lua/codriver/init.lua:193
- multi_instance_check — tests/nvim/multi_instance_check.lua:1
- handover_write_check — tests/nvim/handover_write_check.lua:1

_introduced handover · 2cc8632_

### Headless check suite

Every `tests/nvim/*_check.lua` runs in its own headless nvim against the real
server, sandboxed so no check — nor any hook subprocess it starts — can touch a
live session's lockfile, state records, inherited codriver session env or the
user's tmux server (tmux checks get their own socket, torn down at exit, and a
recording fake `claude`).

- harness.setup — tests/nvim/harness.lua:646
- harness.sandbox — tests/nvim/harness.lua:224
- harness.sandbox_tmux — tests/nvim/harness.lua:312

_introduced session-bringup · extended unlinked-session-guard · extended external-terminal-tmux · bb21c4d_

### Message inbox

A Claude running outside Neovim that codriver cannot type into gets
`:CodriverSendText` and review-on-save prompts as message files in
`<project>/.codriver_messages/`, named so they sort in the order sent, each
written to a dot-prefixed temp name and renamed into place so Claude never sees
a partial one (`!` queues a draft for Claude to show to the user and never act
on). On first use codriver adds `.codriver_messages/` to the project's
`.gitignore`. A linked Claude is told at session start to keep the shipped
watch script running and to answer each message, writing its reply under
`replies/`. A reply poller turns each reply into a focus-neutral notification
and an entry in the read-only `:CodriverReplies` buffer, while
`:CodriverStatus` and the winbar show the unanswered count from session start
(or `:CodriverAttachCmd`) until `:CodriverStop`.

- inbox.write — lua/codriver/inbox.lua:333
- inbox.pending — lua/codriver/inbox.lua:234
- inbox.watch_command — lua/codriver/inbox.lua:435
- codriver-inbox-watch (watch script) — scripts/codriver-inbox-watch.lua:1
- gitignore.ensure_file — lua/codriver/gitignore.lua:181
- send.send (queues when no Claude terminal can be typed into) — lua/codriver/send.lua:119
- session_context.build (SessionStart instructions) — lua/codriver/hook/session_context.lua:75
- codriver-session-hook (SessionStart entrypoint) — scripts/codriver-session-hook.lua:1
- claude_settings.SESSION_START_MATCHER — lua/codriver/hook/claude_settings.lua:25
- session.arm (registers SessionStart) — lua/codriver/session.lua:120
- replies.tick — lua/codriver/replies.lua:282
- serve_inbox — lua/codriver/init.lua:233
- unserve_inbox (also on an already-stopped server) — lua/codriver/init.lua:251
- CodriverAttachCmd (serves whenever the server listens) — lua/codriver/init.lua:607
- CodriverReplies — lua/codriver/init.lua:614
- statusline.inbox_component — lua/codriver/statusline.lua:48
- README Message inbox — README.md:231
- inbox_send_check — tests/nvim/inbox_send_check.lua:1
- inbox_watch_check — tests/nvim/inbox_watch_check.lua:1
- inbox_lifecycle_check — tests/nvim/inbox_lifecycle_check.lua:1
- session_hook_check — tests/nvim/session_hook_check.lua:1

_introduced message-inbox · 4128b8b_

### Option resolution

`setup(opts)` splits codriver's top-level options from nested claudecode ones,
rejects unknown top-level keys, forces the vendored auto_start off, and
force-injects the live-session channel (`CODRIVER_STATE_FILE`,
`CODRIVER_NVIM_ADDRESS`) into `claudecode.env` alongside a validated
top-level `test_command` string, a `bash_allow` table (heads/git_subcommands,
each a string or `{ head|subcommand, projects }` limiting it to those projects)
that extends the read-only Bash allowlist additively, and a `tmux` option
(`true` or `{ session }`) that refuses to combine with a user-set
`claudecode.terminal.provider`. These keys are documented in the README's
Options section as one example block, checked by a spec that reads the file
directly rather than trusting the prose.

- config.resolve — lua/codriver/config.lua:373
- config resolve_tmux — lua/codriver/config.lua:246
- readme_spec (Options section doc check) — tests/codriver/readme_spec.lua:16

_introduced session-bringup · extended role-enforcement · extended public-config-surface · extended external-terminal-tmux · d7484c8_

### Per-prompt role context

Every prompt submitted to a Claude in a live codriver session carries context
naming its current role, read at submit time so a handover shows on the very
next prompt. As navigator it also lists what Claude may write and which shell
and dross calls it may run, each filtered through the enforcing decision so the
list and the hook cannot disagree; an unlinked Claude gets its matched role plus
how to link, and with no live session the prompt passes through untouched.
A linked Claude also hears which inbox messages are unanswered, oldest first,
or that the inbox could not be read, never an unreadable inbox passed off as
empty.

- prompt_context.build — lua/codriver/hook/prompt_context.lua:382
- prompt_context inbox_line — lua/codriver/hook/prompt_context.lua:338
- bash.runnable_examples — lua/codriver/hook/bash.lua:276
- dross_policy.allowed_calls — lua/codriver/hook/dross_policy.lua:137
- codriver-prompt-hook (UserPromptSubmit entrypoint) — scripts/codriver-prompt-hook.lua:22
- session.arm (registers UserPromptSubmit) — lua/codriver/session.lua:120
- prompt_hook_check — tests/nvim/prompt_hook_check.lua:1
- prompt_role_flip_check — tests/nvim/prompt_role_flip_check.lua:1
- navigator_parity_check — tests/nvim/navigator_parity_check.lua:1

_introduced navigator-writes · extended message-inbox · d0525cf_

### Plugin setup

`require("codriver").setup()` resolves options, runs the vendored setup inside
the capture shim, starts a session only when `auto_start` is opted in, ensures
an RPC address, and publishes/republishes the live role plus `test_command`,
`bash_allow`, `test_commands` (the test commands runnable in the served
project), `test_commands_elsewhere` (those scoped only to other projects) and
`test_commands_file` (the path they were loaded from) to the session state file — surviving a role-flip republish
and exposing the resolved config on the module itself for `health.lua` to read
without touching disk — clearing state on `VimLeavePre`.

- M.setup — lua/codriver/init.lua:202
- hook_state_check — tests/nvim/hook_state_check.lua:1
- hook_publish_check — tests/nvim/hook_publish_check.lua:1

_introduced session-bringup · extended role-enforcement · extended public-config-surface · 31fc270_

### Role enforcement

While Claude holds the navigator role, its own file-writing tools and Bash are
refused before they run — the target file stays byte-identical, the decision
reads live role state at call time rather than a value fixed at launch, and a
Neovim notification names the blocked operation without the user reading the
Claude terminal. The read-only Bash allowlist can be extended per-session via
`bash_allow` (additive only, never replacing the hardcoded floor; an entry
scoped to projects is resolved against the served project on every state
write, so the hook only ever sees flat strings), and
`:checkhealth codriver` reports the effective allowlist so an addition is
visible without reading config. The hook resolves its session (linked,
unlinked or none) through one shared resolver that also carries the payload's
transcript path into the decision, and registering it leaves every other hook
in `settings.local.json` intact. A navigator's Bash may also run the exact inbox
watch command and a plain `rm` of files the inbox covers. Recursive deletes,
the folder itself and an `rm` that names any other path are still refused.

- decision.M.decide — lua/codriver/hook/decision.lua:544
- inbox_bash.allows — lua/codriver/hook/inbox_bash.lua:69
- live.resolve — lua/codriver/hook/live.lua:244
- bash.M.allows — lua/codriver/hook/bash.lua:347
- bash.M.effective_allowlist — lua/codriver/hook/bash.lua:184
- state.M.probe — lua/codriver/hook/state.lua:283
- state bash_allow_field (scoped entries resolved) — lua/codriver/hook/state.lua:101
- notify.M.refused — lua/codriver/hook/notify.lua:25
- claude_settings.M.install — lua/codriver/hook/claude_settings.lua:252
- claude_settings is_hook_array_path — lua/codriver/hook/claude_settings.lua:116
- codriver-hook live.resolve (entrypoint) — scripts/codriver-hook.lua:150
- check_bash_allowlist — lua/codriver/health.lua:274
- enforcement_write_check — tests/nvim/enforcement_write_check.lua:1
- enforcement_bash_check — tests/nvim/enforcement_bash_check.lua:1
- enforcement_liveness_check — tests/nvim/enforcement_liveness_check.lua:1
- enforcement_notify_check — tests/nvim/enforcement_notify_check.lua:1
- health_check — tests/nvim/health_check.lua:1
- enforcement_inbox_check — tests/nvim/enforcement_inbox_check.lua:1

_introduced role-enforcement · extended public-config-surface · extended navigator-writes · extended external-terminal-tmux · extended message-inbox · 35464df_

### Role visibility

A persistent winbar indicator shows navigator/driver with distinct label text
and highlight groups (not color alone), repaints on `role.on_change` with no
polling, and exists only while a session is running — shown on start, cleared
on stop and on `VimLeavePre`, with no leftover text bleeding into the next
session.

- statusline.M.component — lua/codriver/statusline.lua:35
- winbar.M.show — lua/codriver/winbar.lua:39
- start_command (session-scoped show/hide) — lua/codriver/init.lua:77
- winbar_check — tests/nvim/winbar_check.lua:1
- winbar_lifecycle_check — tests/nvim/winbar_lifecycle_check.lua:1

_introduced role-visibility · 53ee87d_

### Scoped test commands

A navigator may run each test command from `~/.config/codriver/test_commands.lua`
only inside the projects it is scoped to (plain entries and `opts.test_command`
run everywhere). The file is loaded data-only at setup() and each :CodriverStart.
Paths are matched on a segment boundary after `~` is expanded and symlinks are
resolved, and the navigator can never write the file.

- test_commands.load — lua/codriver/test_commands.lua:204
- test_commands.resolve — lua/codriver/test_commands.lua:302
- load_test_commands — lua/codriver/init.lua:97
- state.set_test_commands — lua/codriver/hook/state.lua:159
- state.publish — lua/codriver/hook/state.lua:133
- bash.matches_any — lua/codriver/hook/bash.lua:199
- decision.SCOPED_ELSEWHERE_RULE — lua/codriver/hook/decision.lua:25
- test_commands_file_rule — lua/codriver/hook/decision.lua:283
- shell_lines — lua/codriver/hook/prompt_context.lua:152
- check_test_commands — lua/codriver/health.lua:144
- README Test commands per project — README.md:128

_introduced scoped-test-commands · 42178e0_

### Session bring-up

Starting a session launches the Claude CLI already wired to this Neovim
instance, and Claude reads the unsaved buffer and live visual selection over
MCP without the user pasting anything.

- expect_launch_env — tests/nvim/terminal_env_check.lua:102
- call_tool — tests/nvim/mcp_context_check.lua:81

_introduced session-bringup · 25388d7_

### Session lifecycle

Start brings the server up before the terminal, a second start reports the live
session, stop clears both the lockfile and the selection autocmds, and every
preflight re-arms codriver's PreToolUse, Stop and UserPromptSubmit hooks
against `getcwd()` while stop clears the state file to disarm it. With tmux
configured, start's result line carries the provider's launch error (or the
session and attach hint), and stop and Neovim exit kill this Neovim's tmux
Claude window.

- session.ensure_server — lua/codriver/session.lua:171
- session arm — lua/codriver/session.lua:113
- session.kill_tmux_window — lua/codriver/session.lua:234
- session_lifecycle_check — tests/nvim/session_lifecycle_check.lua:90
- enforcement_launch_check — tests/nvim/enforcement_launch_check.lua:1

_introduced session-bringup · extended role-enforcement · extended external-terminal-tmux · 8107985_

### Session status

Listening and connected are reported as two distinguishable states — one line
from `:CodriverStatus`, three independently-failing lines from
`:checkhealth codriver`.

- status.describe — lua/codriver/status.lua:35
- health.check — lua/codriver/health.lua:131
- status_check — tests/nvim/status_check.lua:74

_introduced session-bringup · 4ec7d3c_

### Task list surface

`:CodriverTasks` opens a read-only float listing each active task's id,
title, status, and owner, re-reading the dross phase and ownership mapping
fresh on every call rather than caching from session start, and closes on any
keypress; notifies instead of opening when no phase is active or its
`plan.toml` is corrupt.

- tasks.M.open — lua/codriver/tasks.lua:84
- tasks.M.render — lua/codriver/tasks.lua:24
- tasks_spec — tests/codriver/tasks_spec.lua:1
- tasks_check — tests/nvim/tasks_check.lua:1

_introduced phase-binding · 7b605f3_

### Task ownership

A codriver-local `(phase_id, task_id) -> owner` mapping, set via
`:CodriverClaim <id>` (bare or `<id> claude` claims, `<id> human` releases) or
interactively with `c`/`r` on the cursor task in the `:CodriverTasks` float —
owner defaults to human, never inferred, keyed per-phase so a claimed task id
never bleeds into another phase reusing the same id. Every claim/release
write re-syncs stored entries against the phase's current task list first,
pruning ids no longer present; claiming an id absent from the current task
list still records the claim but WARNs, and an unrecognized `:CodriverClaim`
owner arg WARNs and leaves ownership unchanged.

- ownership.M.claim — lua/codriver/ownership.lua:50
- ownership.M.release — lua/codriver/ownership.lua:69
- claim_command — lua/codriver/init.lua:162
- tasks.M.render — lua/codriver/tasks.lua:23
- tasks.M.open — lua/codriver/tasks.lua:117
- ownership_spec — tests/codriver/ownership_spec.lua:1
- codriver_claim_check — tests/nvim/codriver_claim_check.lua:1

_introduced phase-binding · ea63d18 · extended phase-binding-follow-up · 9662b65_

### Task status write-through

Pressing `d`/`u` on the cursor task in the `:CodriverTasks` float marks it
done or reverts it to in_progress by shelling out to `dross task status
<phase> <task> <status>`, then re-renders and redraws the float in place from
a fresh read of `plan.toml` — never an optimistic local mutation, so the
displayed line always reflects what the write actually left on disk. A
failed write (non-zero exit, or the spawn itself raising) notifies at ERROR
with the failure message and leaves the displayed status unchanged; it never
touches the task's ownership entry. On a successful `u` (never `d`), the
branch additionally checks the task's owner and drives `codriver.role` to
match — Claude-owned flips to driver, human-owned to navigator — notifying
with the same text `:CodriverHandover`/`:CodriverTakeback` already use, and
no-ops when the role already matches.

- task_status.M.set — lua/codriver/task_status.lua:20
- tasks.M.open (d/u branch) — lua/codriver/tasks.lua:190
- tasks.M.open (u branch role switch) — lua/codriver/tasks.lua:213
- task_status_spec — tests/codriver/task_status_spec.lua:1
- tasks_check — tests/nvim/tasks_check.lua:1

_introduced task-status-sync · b462008 · extended task-status-sync · 01617ff · extended owner-driven-handover · 27dd440_

### Unlinked session guard

A Claude carrying no live codriver session of its own is held to the current
role of every live codriver Neovim whose armed project contains its directory —
most restrictive wins, every refusal, warning and unlinked prompt context says
it is unlinked and how to link it (`:CodriverStart` or `:CodriverAttachCmd`),
each matched Neovim warns once per Claude session — and is left alone when no
live session matches.

- state.scan — lua/codriver/hook/state.lua:116
- unlinked.match — lua/codriver/hook/unlinked.lua:82
- decision.decide_unlinked — lua/codriver/hook/decision.lua:516
- decision.UNLINKED_NOTE — lua/codriver/hook/decision.lua:503
- notify.unlinked — lua/codriver/hook/notify.lua:51
- session.ensure_server (publishes project_dir) — lua/codriver/session.lua:171
- codriver-hook unlinked path — scripts/codriver-hook.lua:187
- notify_unlinked — scripts/codriver-hook.lua:119
- unlinked_e2e_check — tests/nvim/unlinked_e2e_check.lua:1

_introduced unlinked-session-guard · extended external-terminal-tmux · 2a91b23_

### Untracked session notice

`:CodriverStart` fires a single one-line WARN `vim.notify` when the dross
phase reader reports no active phase, before the winbar/status line opens —
and never turns a clean session start into an error even when the read
itself is unavailable.

- start_command — lua/codriver/init.lua:79
- dross_untracked_notify_check — tests/nvim/dross_untracked_notify_check.lua:1

_introduced phase-binding · 84d2af6_

### Vendoring

`scripts/vendor-sync.sh` re-imports upstream claudecode.nvim at a pinned SHA,
applying the require-rewrite and health rename in-script rather than by hand.

- vendor-sync health rename step — scripts/vendor-sync.sh:114

_introduced session-bringup · 1c8b0fc_

### Write allowlist

While Claude holds the navigator role, Edit/Write/MultiEdit/NotebookEdit calls
are allowed only under its writable roots: `.dross/` (less `gate/` and
`local.toml`), this project's Claude memory directory (managed-policy, then
user-settings `autoMemoryDirectory`, then git-root keying, then beside the
transcript — never from the repo's own `.claude` settings, failing closed on an
unreadable settings file, and refused outright if it would take in the project,
Claude's config dir or HOME), the session project's `.codriver_messages/` (only
the files inside it, and only while its realpath is exactly that folder), and
each configured `write_allow` entry.
Everything else still denies, and Bash stays governed solely by `bash_allow`.
Targets are matched after resolving `..` and symlinks, with a
path-segment boundary (no glob), so no root can be escaped; the list validates
at `setup()` and round-trips through session state across a Neovim restart.

- decision.writable_roots — lua/codriver/hook/decision.lua:281
- decision inbox_root — lua/codriver/hook/decision.lua:257
- decision.resolve_path — lua/codriver/hook/decision.lua:93
- decision.memory_dir — lua/codriver/hook/decision.lua:163
- decision memory_too_broad — lua/codriver/hook/decision.lua:224
- memory_dir.resolve — lua/codriver/hook/memory_dir.lua:147
- live.memory_dir — lua/codriver/hook/live.lua:190
- decision.WRITE_TOOL_PATH_FIELD — lua/codriver/hook/decision.lua:61
- config.CODRIVER_KEYS.write_allow — lua/codriver/config.lua:32
- state.M.publish·state.M.probe write_allow field — lua/codriver/hook/state.lua:19
- check_write_allowlist — lua/codriver/health.lua:317
- write_corpus — tests/codriver/fixtures/write_corpus.lua:1
- hook_decision_spec navigator writes — tests/codriver/hook_decision_spec.lua:501
- enforcement_memory_check — tests/nvim/enforcement_memory_check.lua:1
- hook_live_memory_spec — tests/codriver/hook_live_memory_spec.lua:1
- hook_state_spec — tests/codriver/hook_state_spec.lua:160

_introduced write-allowlist · extended navigator-writes · extended external-terminal-tmux · extended message-inbox · f2473aa_
