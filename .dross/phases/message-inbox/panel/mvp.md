# mvp draft — message-inbox

```
Phase message-inbox — 7 tasks across 3 waves

Wave 1
  t-1  Add inbox module and polling watch script
       files:    lua/codriver/inbox.lua, scripts/codriver-inbox-watch.sh,
                 tests/codriver/inbox_spec.lua, tests/nvim/inbox_check.lua
       covers:   c-5, c-9, c-11, c-12, c-14, c-15, c-6
       description:
         New lua/codriver/inbox.lua: pure helpers (DIR = ".codriver_messages", REPLIES = "replies",
         message_name(utc, seq, draft) -> "<yyyymmddTHHMMSS>-<NNNN>[.draft].md", is_pending_name()
         = non-dot *.md directly in the folder, pending_sorted(names), reply_name(msg),
         watch_command(plugin_root, project_root) -> exact `sh '<root>/scripts/codriver-inbox-watch.sh'
         '<project>/.codriver_messages'` (nil if a path holds `'`), prompt_line(names),
         session_context(watch_cmd) — the c-6/c-14/c-15 instructions text) plus fs ops touching vim.uv
         only inside functions (no vim at require time, so decision.lua can require it under busted):
         queue(root, text, {draft}) writes `.<name>.tmp`, renames to a name that does not exist yet
         (seq bumps on collision), ensures root .gitignore has `.codriver_messages/` (create/append,
         no duplicate, existing lines untouched), returns ok|nil,err; pending(root) lists sorted names.
         New POSIX sh scripts/codriver-inbox-watch.sh <dir>: loop — exit 0 if a non-dot `*.md` sits
         directly in <dir>, else `sleep 1`. shfmt/shellcheck clean.
       depends_on: —
       contract:
         - inbox_spec: two names built in the same second with seq 1,2 sort in send order; a
           `.draft.md` name is pending and distinguishable; `.x.md.tmp`, `.hidden.md` and
           `replies/a.reply.md` are never pending.
         - inbox_spec: session_context() names the exact watch command, "run_in_background", "delete",
           "draft" + "never act", and "replies/<name>.reply.md"; prompt_line({}) is nil and
           prompt_line({b,a}) lists "2" and a before b.
         - inbox_spec: watch_command() returns nil for a project path containing `'`.
         - inbox_check: queue() twice in one second -> two files, both texts intact, names ascending;
           a queue whose rename target exists does not overwrite it.
         - inbox_check: in a fresh `git init` repo with no .gitignore, queue() creates .gitignore with
           exactly one `.codriver_messages/` line; a second queue() adds no duplicate; a pre-existing
           .gitignore keeps its lines; `git status --porcelain` never lists a message file.
         - inbox_check: watch script on an empty dir is still running after 3 s; exits within 2 s of
           a message being renamed in; exits immediately (<1 s) when one is already pending; a dot
           temp file or a file under replies/ alone does not make it exit.
       preconditions: —

  t-2  Document the message inbox in README
       files:    README.md, tests/codriver/readme_spec.lua
       covers:   c-10
       description:
         README section on the inbox: when :CodriverSendText queues (Claude outside Neovim, no
         tmux; also with no Claude yet), `!` = draft, the .codriver_messages/ folder + .gitignore
         entry, the watch command / what Claude is told, replies + :CodriverReplies, and the
         pending count in :CodriverStatus/winbar. Add :CodriverReplies to the Usage table.
       depends_on: —
       contract:
         - readme_spec: a "message inbox" section must mention `.codriver_messages/`, `:CodriverSendText!`
           as a draft, `:CodriverReplies`, `:CodriverStatus` and winbar — deleting any one fails it.
       preconditions: —

Wave 2 (depends t-1)
  t-3  Route outside-Neovim sends into the inbox
       files:    lua/codriver/send.lua, tests/codriver/send_spec.lua, tests/nvim/review_autosave_check.lua
       covers:   c-1, c-2, c-13, c-14
       description:
         send.lua: replace the OUTSIDE_WARNING branch (connected, no tmux, no terminal buffer) and
         the "session listening, no Claude yet" case with inbox.queue(cwd, text, {draft = submit==false});
         notify "queued" (or "queued — no Claude connected yet"); return true only when the file was
         written. tmux and in-editor terminal branches untouched; no session at all keeps the vendored
         warning. New deps: listening(), queue().
       depends_on: t-1
       contract:
         - send_spec: connected + no tmux + no terminal -> queue called once with the exact text,
           notify says "queued", no notification contains "cannot type into its prompt".
         - send_spec: submit=false in that setup -> queue called with draft=true.
         - send_spec: listening + not connected -> still queues and the notify says no Claude is connected.
         - send_spec: tmux configured, or a valid terminal buffer -> queue never called (c-13).
         - send_spec: queue returning nil,err -> send returns false.
         - review_autosave_check: with send routed to the inbox and the messages dir unwritable, a
           save leaves the snapshot unadvanced so the next save's prompt still covers the change;
           once writable, the prompt lands as a message file and the snapshot advances.
       preconditions: —

  t-4  Carve .codriver_messages out of navigator refusals
       files:    lua/codriver/hook/decision.lua, lua/codriver/hook/live.lua, lua/codriver/hook/prompt_context.lua,
                 tests/codriver/hook_decision_spec.lua, tests/codriver/hook_prompt_context_spec.lua
       covers:   c-3, c-4, c-15, c-5
       description:
         decision.writable_roots: add a kind="inbox" root `<project>/.codriver_messages`,
         descendants_only (covers replies/). decide() Bash branch, before bash.evaluate: allow a
         command exactly equal (trimmed) to inbox.watch_command(ctx.plugin_root, ctx.project_root);
         allow `rm [-f] <path>...` only when the command has no shell metacharacters, no -r/-R, and
         every path resolves (resolve_path + realpath) strictly under the inbox root. live.ctx sets
         plugin_root. prompt_context.describe() names the inbox root.
       depends_on: t-1
       contract:
         - hook_decision_spec: navigator Write to .codriver_messages/a.md and to
           .codriver_messages/replies/a.md.reply.md -> allow; Edit there -> allow.
         - hook_decision_spec: navigator Write to .codriver_messages/../src/x.lua -> deny; Write through
           a symlink in the folder whose realpath is outside -> deny; Write to the folder path itself -> deny.
         - hook_decision_spec: `rm .codriver_messages/a.md` -> allow; `rm -r .codriver_messages`,
           `rm .codriver_messages/a.md src/x.lua`, `rm .codriver_messages/../x`, `rm .codriver_messages/link`
           (link -> outside) and `rm .codriver_messages/a.md; ls` -> deny.
         - hook_decision_spec: the exact watch_command string -> allow; the same with an extra arg or
           another dir -> deny.
         - hook_prompt_context_spec: navigator context lists `<project>/.codriver_messages/` under
           WRITES_HEADING; driver text unchanged.
       preconditions: —

  t-5  Add SessionStart instructions and pending prompt line
       files:    scripts/codriver-session-hook.lua, scripts/codriver-prompt-hook.lua,
                 lua/codriver/session.lua, lua/codriver/hook/claude_settings.lua,
                 tests/nvim/inbox_hooks_check.lua
       covers:   c-6, c-7, c-14, c-15
       description:
         New SessionStart hook script: when live.resolve() is "linked", print additionalContext =
         inbox.session_context(inbox.watch_command(plugin_root, ctx.project_root)); otherwise nothing,
         exit 0 always. session.arm() installs it under "SessionStart" (matcher * = startup/resume/
         clear/compact); claude_settings HOOK_MARKERS gains its basename. Prompt hook appends
         inbox.prompt_line(inbox.pending(project_root)) for a linked Claude when non-nil.
       depends_on: t-1
       contract:
         - inbox_hooks_check: running the session hook with a linked live session prints one JSON doc
           whose hookEventName is "SessionStart" and whose context contains the exact watch command;
           with no live session it prints nothing.
         - inbox_hooks_check: after :CodriverStart, .claude/settings.local.json has exactly one codriver
           SessionStart entry; a second arm() leaves it at one.
         - inbox_hooks_check: prompt hook with two pending messages emits context naming "2" and both
           file names oldest first; with only a dot temp file and a reply pending, no inbox line.
       preconditions: —

  t-6  Show pending count in status and winbar
       files:    lua/codriver/status.lua, lua/codriver/winbar.lua, lua/codriver/init.lua,
                 tests/codriver/status_spec.lua, tests/nvim/winbar_check.lua
       covers:   c-8
       description:
         status.describe(): snapshot.inbox_pending > 0 appends "N unanswered message(s)"; init's
         status_command and start line pass #inbox.pending(cwd). winbar: render appends an inbox count
         segment when > 0, refreshed by a 1 s uv timer started in show() and stopped in hide().
       depends_on: t-1
       contract:
         - status_spec: inbox_pending = 2 -> line contains "2 unanswered"; 0/nil -> line has neither
           "message" nor "inbox".
         - winbar_check: after :CodriverStart, queueing a message makes vim.o.winbar show the count
           within 2 s; deleting it removes the segment; :CodriverStop stops the timer (no repaint after).
       preconditions: —

Wave 3 (depends t-1, t-6)
  t-7  Poll replies into :CodriverReplies buffer
       files:    lua/codriver/replies.lua, lua/codriver/init.lua, tests/nvim/replies_check.lua,
                 tests/nvim/command_surface_check.lua
       covers:   c-16
       description:
         New replies.lua: a 500 ms uv timer while a session is up scans .codriver_messages/replies/ for
         non-dot `*.reply.md`; reads a file only once its size+mtime are unchanged across two polls;
         appends "## <message name>" + body to one nomodifiable scratch buffer (newest at bottom),
         notifies "Claude replied to <name>" without changing windows, deletes the file. init.lua
         registers :CodriverReplies (opens the buffer) and starts/stops the poller with the session.
       depends_on: t-1, t-6
       contract:
         - replies_check: a reply file written in one go -> within 2 s a notification fires, current
           window/buffer unchanged, the reply buffer holds the "## <message>" header then the body,
           and the file is gone.
         - replies_check: a reply file still growing (appended every 300 ms) is not read until it stops;
           the buffer never holds a truncated body.
         - replies_check: two replies -> the later one is below the earlier; the buffer is
           nomodifiable; :CodriverReplies shows it.
         - command_surface_check: :CodriverReplies is registered.
       preconditions: —
```

## Coverage

| Criterion | Tasks |
|---|---|
| c-1  | t-3 |
| c-2  | t-3 |
| c-3  | t-4 |
| c-4  | t-4 |
| c-5  | t-1 (script + timing), t-4 (hook allows it) |
| c-6  | t-1 (text), t-5 (SessionStart delivery) |
| c-7  | t-1 (line text), t-5 (prompt hook) |
| c-8  | t-6 |
| c-9  | t-1 |
| c-10 | t-2 |
| c-11 | t-1 (temp+rename, pending filter, watch ignores dot files), t-5/t-6 reuse the same pending() |
| c-12 | t-1 |
| c-13 | t-3 |
| c-14 | t-1 (draft name + instructions), t-3 (`!` routes to draft) |
| c-15 | t-1 (instructions, replies never pending), t-4 (carve-out covers replies/) |
| c-16 | t-7 |

## Judgment calls

- One `lua/codriver/inbox.lua` holds name format, pending filter, watch command, prompt line and session-context text. I rejected a separate pure `hook/inbox.lua` because one module with no vim at require time works for both busted and the hooks, and a split adds a file with nothing to show for it.
- The watch script and inbox module are one task (t-1), not two. Both define the same "pending" shape, and their checks share a fixture dir.
- The watch command is allowed by exact trimmed string equality against `watch_command(plugin_root, project_root)` (plugin_root via `live.ctx`). I rejected a path-prefix match or a `bash_allow` head: exact match is the narrowest form of the locked "allow by exact path".
- The `rm` carve-out refuses `-r` outright, along with any metacharacter, and requires every operand to resolve strictly under the folder. I rejected per-operand recursion and glob support (`rm .codriver_messages/*.md`). The instructions only need one file deleted at a time.
- The prompt inbox line is appended in `scripts/codriver-prompt-hook.lua`, not in `prompt_context.build`. That keeps t-5 off t-4's files so both stay in wave 2, and c-7 needs no decision-core purity.
- The SessionStart hook is registered with matcher `*` through the existing `claude_settings.merge`. I rejected per-source matchers (startup|resume|clear) because `*` already includes them, and compact also benefits.
- Winbar refresh is its own 1 s timer in `winbar.lua`, separate from the reply poller. Sharing one poller would couple t-6 and t-7 into one oversized task.
- Partial replies are detected by size+mtime being stable across two 500 ms polls. I rejected having Claude write to a temp name and rename: the navigator has no `mv`, and allowing one widens the carve-out.
- Routing for "session up, no Claude connected" goes to the inbox, per the locked decision `no_claude_send`. With no session at all, the vendored warning stays. There is no project root to arm, and the spec says nothing about that case.
- `.codriver_messages` being a symlink out of the project gets no extra guard. A navigator cannot create symlinks (no `ln`), and no criterion names that case.
- README is its own wave-1 task. It describes behaviour fixed by the spec, not code output, so it does not need to wait.
