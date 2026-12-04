# Planner draft — lens: risk

Failure modes drive the graph. Each risk below has exactly one owning task; the
contract names the test that goes red when that risk materialises. Consumer
tasks reuse an owner's surface (e.g. `inbox.pending`) and only test that they
call it — they do not re-own the risk.

Risk register (owner in brackets):

- R1 partial visibility: a message seen before its text is fully written, or a dot-temp counted as pending by any reader [t-1]
- R2 collision / ordering: same-second sends overwriting each other, a seq reset after restart clobbering an existing file, names that do not sort in send order [t-1]
- R3 counter divergence: the watch script, prompt hook and :CodriverStatus each re-implementing the "what is pending" filter and disagreeing (dot files, `replies/`, non-`.md`, directories named `*.md`) [t-1 owns the one filter; t-4/t-10/t-11 must call it]
- R4 .gitignore damage: gluing the entry onto an unterminated last line, duplicating it on every send, missing an equivalent spelling, clobbering CRLF lines [t-2]
- R5 status/winbar noise: any inbox text at zero pending; singular/plural wrong; today's status line changing shape [t-3]
- R6 watch timing: exiting on an empty folder (dot-temp, a reply, a missing folder), missing the 2 s bound, not exiting on an already-pending message [t-4]
- R7 watch command string drift: the command codriver tells Claude, the command the hook allows and the script that exists diverge (incl. a plugin root with spaces/quotes) [t-4 owns the builder]
- R8 write carve-out escape: `..`, a symlink inside the folder, the folder itself symlinked out, a `.codriver_messages-evil` prefix sibling, a carve-out rooted at Claude's cwd instead of the folder Neovim actually writes [t-5]
- R9 routing regression: tmux or in-editor terminal sends starting to queue files; the outside-Neovim warning surviving; a failed write reported as sent (review snapshot advancing) [t-6]
- R10 reply ingestion: a half-written reply read, a reply appended twice, a symlinked "reply" read into a buffer, focus stolen, unknown-message header crash [t-7]
- R11 Bash carve-out widening: `rm -r` of the folder, `rm` naming a second outside path, globs/brace/`~`/`$`/quote expansion the hook never sees, chained commands, the watch allow turning into a prefix match [t-8]
- R12 startup instructions to the wrong Claude, or a hook that blocks/garbles session start on bad input [t-9]
- R13 prompt-context regression: inbox listing breaking or changing the existing role text, unsorted names, a listing error dropping the whole context [t-10]
- R14 lifecycle leaks: the poller timer outliving :CodriverStop, winbar count going stale after Claude deletes a message, :CodriverReplies missing from the command surface [t-11]
- R15 hook registration: duplicate SessionStart entries on re-arm, a user's own SessionStart hook dropped, a stale entry from a moved plugin root kept, a registered script that does not exist [t-12]
- R16 README drift from the shipped behaviour [t-13]

```
Phase message-inbox — 13 tasks across 4 waves

Wave 1
  t-1  Add inbox core: names, atomic write, pending
       files:    lua/codriver/inbox.lua (new), tests/codriver/inbox_spec.lua (new)
       covers:   c-11, c-12, c-14, c-15
       desc:     Pure module (no vim.* at require time, fs injected) used by Neovim and the hook scripts alike:
                 DIR = ".codriver_messages", dir(project_dir), name(now, seq, draft) as
                 `<UTC yyyymmddTHHMMSS>-<4-digit seq>.md` / `.draft.md`, write(dir, text, {draft}) via a dot-prefixed
                 temp + no-clobber rename (mkdir -p first), pending(dir) = sorted non-dot `*.md` regular files directly
                 in dir, is_draft(name), and sent(name) → text queued by this Neovim (for reply headers).
       contract: - a fake fs that lists the folder between the temp write and the rename sees only a dot-prefixed name,
                   and pending() returns {} at that moment (c-11)
                 - rename failing → write returns false + reason, no non-dot file left in the folder, temp removed
                 - three writes inside one fake second produce -0001, -0002, -0003 and pending() returns them in that
                   order; a write in the next second sorts after all three (c-12)
                 - folder already holds `<same second>-0001.md` (a restarted Neovim, seq reset) → the new message gets
                   -0002 and the existing file's bytes are unchanged (no overwrite)
                 - seq exhausted within one second (9999 taken) → write returns false, never wraps to 0000
                 - pending() excludes `.x.md`, `x.txt`, a directory named `y.md`, `replies/`, and
                   `replies/a.md.reply.md`; includes `x.draft.md`; is_draft distinguishes the two by name (c-14, c-15)
                 - written bytes equal the input exactly for multi-line UTF-8 text with and without a trailing newline
                 - name() uses UTC: a fake clock at local-time offset +05:00 still yields the UTC stamp
       depends:  —
       status:   pending

  t-2  Idempotent .gitignore entry for the inbox
       files:    lua/codriver/gitignore.lua (new), tests/codriver/gitignore_spec.lua (new)
       covers:   c-9
       desc:     Pure ensure(text|nil) → new text or nil (no change), plus an ensure_file(project_dir) shell that
                 writes atomically (temp + rename) and reports failure rather than raising.
       contract: - nil (no .gitignore) → exactly ".codriver_messages/\n"
                 - "node_modules" (no trailing newline) → "node_modules\n.codriver_messages/\n" — never
                   "node_modules.codriver_messages/"
                 - already ignored as `.codriver_messages/`, `/.codriver_messages/`, `.codriver_messages`,
                   `/.codriver_messages` or with trailing whitespace → nil (no write)
                 - `# .codriver_messages/` (a comment) and `.codriver_messages/foo` (a narrower rule) → still appends
                 - CRLF file → existing lines byte-identical, entry appended with CRLF
                 - ensure(ensure(x)) == nil for every fixture above (no duplicate on later sends)
                 - ensure_file on an unwritable dir returns false + reason, does not raise
       depends:  —
       status:   pending

  t-3  Format inbox count in status and statusline
       files:    lua/codriver/status.lua, lua/codriver/statusline.lua, tests/codriver/status_spec.lua,
                 tests/codriver/statusline_spec.lua
       covers:   c-8
       desc:     status.describe() reads an optional snapshot.inbox_pending and appends an "N unanswered message(s)"
                 clause; statusline gains inbox_component(count) returning nil at 0. Both stay pure.
       contract: - snapshot without inbox_pending, or with 0 → describe() output byte-identical to the pre-phase string
                   for every existing fixture (no "inbox"/"message" substring)
                 - inbox_pending = 1 → "1 unanswered message"; 3 → "3 unanswered messages"
                 - no session (listening=false) with inbox_pending=2 still says "no session" and the count
                 - inbox_component(0) and inbox_component(nil) return nil; inbox_component(2) text contains "2"
       depends:  —
       status:   pending

Wave 2 (depends t-1, t-2)
  t-4  Ship the inbox watch script and its command
       files:    scripts/codriver-inbox-watch.lua (new), lua/codriver/inbox.lua, tests/codriver/inbox_spec.lua,
                 tests/nvim/inbox_watch_check.lua (new)
       covers:   c-5, c-11
       desc:     `nvim --clean -l` script polling inbox.pending(<folder>) once a second; prints the pending names and
                 exits 0 when any exist. inbox.watch_command(project_dir) builds the one shell-quoted command string
                 (plugin root derived from the module's own path) that the hook allows and Claude is told to run.
       contract: - check: script started on an empty folder is still running after 3 s
                 - check: a message renamed into the folder → process exits 0 within 2 s, stdout names that file
                 - check: folder already holds a message at start → exits within 0.5 s
                 - check: only a dot-temp, `replies/x.md.reply.md` and `notes.txt` present → still running after 3 s
                 - check: folder missing at start → keeps polling (no non-zero exit); exits once a message appears
                 - spec: watch_command for a plugin root containing a space and a `'` round-trips through
                   `sh -c 'printf %s\\n "$@"'` style splitting to exactly [nvim, --clean, -l, <script>, <folder>]
                 - spec: watch_command names scripts/codriver-inbox-watch.lua, and that file exists on disk
       depends:  t-1
       preconditions: {run = "nvim --clean --headless -l /dev/null", max = 1}
       status:   pending

  t-5  Open the inbox folder to navigator writes
       files:    lua/codriver/hook/decision.lua, tests/codriver/fixtures/write_corpus.lua,
                 tests/codriver/hook_decision_spec.lua
       covers:   c-3, c-4, c-15
       desc:     writable_roots() gains an "inbox" root at inbox.dir(session.project_dir), descendants_only, resolved
                 through ctx.realpath like every other root. Corpus gains inbox paths + links so the existing
                 decide↔prompt bijection covers them.
       contract: - Write `<P>/.codriver_messages/20261204T101500-0001.md` and Edit
                   `<P>/.codriver_messages/replies/x.md.reply.md` allowed while navigator (c-3, c-15)
                 - Write `<P>/.codriver_messages` (the folder itself) refused
                 - Write `<P>/.codriver_messages/../src/a.lua` refused (c-4 `..`)
                 - Write `<P>/.codriver_messages/link/x` with link → /elsewhere refused (c-4 symlink inside)
                 - folder itself a symlink to /elsewhere → Write `<P>/.codriver_messages/x.md` refused
                 - Write `<P>/.codriver_messages-evil/x.md` refused (segment boundary)
                 - root comes from session.project_dir, not ctx.cwd: cwd `<P>/sub`, Write
                   `<P>/sub/.codriver_messages/x.md` refused, `<P>/.codriver_messages/x.md` allowed
                 - project_dir reached through a symlinked parent (/tmp → /private/tmp style) still allows
                 - session with no project_dir → no inbox root at all
                 - unlinked with two sessions whose project_dirs differ → a write in one's folder is refused
                   (intersection), and `.dross/gate/x` stays refused (regression)
       depends:  t-1
       status:   pending

  t-6  Route outside-Neovim sends into the inbox
       files:    lua/codriver/send.lua, tests/codriver/send_spec.lua, lua/codriver/init.lua,
                 tests/nvim/inbox_send_check.lua (new)
       covers:   c-1, c-2, c-9, c-13, c-14
       desc:     send(): tmux → paste; valid Claude terminal buffer → vendored send; session serving a project →
                 gitignore.ensure_file then inbox.write (draft when submit=false), notify queued ("no Claude connected
                 yet" when unconnected); else vendored send. Returns true only after the rename. OUTSIDE_WARNING goes.
       contract: - spec: tmux configured + serving + connected → tmux_send called, inbox write and gitignore never
                   called (c-13)
                 - spec: valid terminal bufnr → vendored send called, no inbox write (c-13)
                 - spec: no terminal, serving, connected → one write with the exact text, INFO "queued" notify, no
                   notify containing "cannot type into its prompt", returns true (c-1)
                 - spec: serving, not connected → queued and the notify says no Claude is connected yet
                   (no_claude_send)
                 - spec: no session serving → vendored send called, nothing written
                 - spec: submit=false → write called with draft=true; submit=true → draft=false (c-14)
                 - spec: inbox write fails → returns false, ERROR notify, no "queued" notify (c-2)
                 - spec: gitignore ensure fails → no message written, returns false (fail closed for c-9)
                 - check: real git repo sandbox, :CodriverSendText with multi-line UTF-8 → exactly one file whose
                   bytes equal the text; `git status --porcelain` shows `.gitignore` and no `.codriver_messages` path;
                   a second send leaves exactly one `.codriver_messages/` line (c-9)
                 - check: :CodriverSendText! → one `*.draft.md` file
                 - check: review-on-save with a regular file squatting `.codriver_messages` → snapshot.get unchanged,
                   and after removing the squatter the next save's queued prompt still contains the first change (c-2)
       depends:  t-1, t-2
       preconditions: {run = "git diff --quiet -- lua/codriver/vendor", max = 1}
       status:   pending

  t-7  Ingest Claude's reply files safely
       files:    lua/codriver/replies.lua (new), tests/codriver/replies_spec.lua (new)
       covers:   c-16
       desc:     tick() scans `<folder>/replies/` (fs, sink and notify injected): a `<msg>.reply.md` regular file is read
                 only after two consecutive polls see the same size+mtime, appended to the sink headed by
                 inbox.sent(msg) (or the message name when unknown), then unlinked. start/stop own a ≤500 ms timer
                 (injectable factory) that also reports the pending count via on_pending(count) when it changes.
       contract: - first tick sees a reply → not read; second tick, same size/mtime → read, appended, unlinked
                 - size grows between ticks → not read until two equal observations (partial never read)
                 - a symlink or a directory named `x.md.reply.md`, a dot-temp, and `x.txt` → never read, never
                   unlinked
                 - unlink fails → the reply is not appended again on later ticks; one WARN
                 - two stable replies in one tick → appended in name order (newest at bottom)
                 - header contains the original message text when inbox.sent knows it, the message name otherwise
                 - notify called once per reply at INFO; the sink is the only buffer surface touched (no window or
                   focus call recorded on the fake api)
                 - replies/ missing → tick is a no-op, no error
                 - on_pending fires on 0→2 and 2→0 transitions only, not on every tick
                 - poll interval constant ≤ 500 ms, so stability + poll stays inside the 2 s bound
       depends:  t-1
       status:   pending

Wave 3 (depends t-3, t-4, t-5, t-6, t-7)
  t-8  Carve rm and the watch command into Bash
       files:    lua/codriver/hook/inbox_bash.lua (new), lua/codriver/hook/decision.lua,
                 tests/codriver/hook_inbox_bash_spec.lua (new), tests/nvim/enforcement_inbox_check.lua (new)
       covers:   c-3, c-4, c-5, c-15
       desc:     Navigator Bash branch, ahead of bash.evaluate: the exact inbox.watch_command(session.project_dir) is
                 allowed (whole-string, trimmed); `rm [-f] <path>...` is allowed only when every argument is a plain
                 path ([A-Za-z0-9._/-]) whose resolved target the inbox root covers (t-5's root, same covers()).
       contract: - `rm .codriver_messages/a.md` and `rm -f <P>/.codriver_messages/replies/a.md.reply.md` allowed (c-3)
                 - `rm .codriver_messages/a.md .codriver_messages/b.md` allowed
                 - refused: `rm -r .codriver_messages`, `rm -rf .codriver_messages/`, `rm -R …`, `rm --recursive …`,
                   `rm -d …`, `rm .codriver_messages` (folder itself) (c-4)
                 - refused: `rm .codriver_messages/a.md src/b.lua` (also names another path) (c-4)
                 - refused: `rm .codriver_messages/../src/b.lua`; `rm .codriver_messages/link/x` with link → outside
                 - refused: `rm .codriver_messages/*.md`, `{a,../b}`, `~/x`, `$HOME/x`, quoted or backslashed args,
                   `rm a.md; ls`, `rm a.md && cat x`, `rm a.md | cat`, `rm a.md > f`, newline
                 - refused: `/bin/rm`, `sudo rm`, `command rm` (only the bare head `rm` is carved out)
                 - watch: the exact builder string allowed; `<cmd> &`, `<cmd> && rm -rf ~`, `<cmd> /other`, the same
                   script under another root, and the builder string for a different project_dir all refused (c-5)
                 - check: through the real scripts/codriver-hook.lua with real on-disk symlinks (fs_realpath, not a
                   fake), Write and rm into a symlink inside the folder are denied and a plain message rm is allowed
       depends:  t-4, t-5
       status:   pending

  t-9  Build and emit session-start inbox instructions
       files:    lua/codriver/hook/session_context.lua (new), scripts/codriver-session-hook.lua (new),
                 tests/codriver/hook_session_context_spec.lua (new), tests/nvim/session_hook_check.lua (new)
       covers:   c-6, c-14, c-15
       desc:     Pure builder of the SessionStart additionalContext for a linked resolution: the exact watch command,
                 run it in the background, per message read → answer → write replies/<name>.reply.md → delete → re-arm;
                 drafts shown, deleted, waited on, never acted on, no reply. Script mirrors the prompt hook: always
                 exit 0, one JSON document or nothing.
       contract: - linked resolution → text contains inbox.watch_command(project_dir) verbatim and "background"
                 - text orders the steps: reply file written before the message is deleted, then re-arm the watch
                 - text names `.codriver_messages/replies/<message name>.reply.md` and says drafts (`.draft.md`) get no
                   reply, are shown to the user, deleted, and never acted on
                 - text is the same for driver and navigator (role-independent)
                 - unlinked and none resolutions → nil (no instructions to a Claude codriver did not start)
                 - check: script with a live linked record → exactly one JSON document, hookEventName "SessionStart";
                   garbage stdin → empty stdout, exit 0; no live session → empty stdout, exit 0
       depends:  t-4
       status:   pending

  t-10 List pending messages in the prompt context
       files:    lua/codriver/hook/prompt_context.lua, scripts/codriver-prompt-hook.lua,
                 tests/codriver/hook_prompt_context_spec.lua, tests/nvim/prompt_hook_check.lua
       covers:   c-3, c-7, c-11
       desc:     build() takes an injected pending list for a linked Claude and appends one inbox line (count + names,
                 oldest first); the script lists via inbox.pending(inbox.dir(session.project_dir)). describe() labels
                 the "inbox" root as codriver's message inbox in the navigator writable list.
       contract: - pending {"b.md","a.md"} → one line saying 2 and naming a.md before b.md (c-7)
                 - pending {} → output byte-identical to build() with no pending argument, for driver and navigator
                 - driver role with pending → inbox line present (every linked prompt, not just navigator)
                 - unlinked resolution with pending → no inbox line
                 - pending lister raises → role context still emitted, no inbox line (fail open)
                 - navigator writable list contains `<P>/.codriver_messages/` described as the message inbox, not
                   "write_allow entry" (c-3)
                 - check: real folder with a message, a dot-temp and a reply → context names only the message (c-11)
       depends:  t-1, t-5
       status:   pending

  t-11 Wire poller, winbar, status and :CodriverReplies
       files:    lua/codriver/init.lua, lua/codriver/winbar.lua, tests/nvim/inbox_lifecycle_check.lua (new),
                 tests/nvim/command_surface_check.lua
       covers:   c-8, c-16
       desc:     :CodriverStart starts replies.start() on the serving dir, :CodriverStop/VimLeavePre stop it; winbar
                 renders role + inbox_component and repaints from on_pending; :CodriverStatus passes the pending count;
                 new :CodriverReplies opens the read-only reply buffer.
       contract: - check: after :CodriverStart, two message files appear → within 2 s vim.o.winbar and :CodriverStatus
                   both contain "2"; both deleted → within 2 s neither mentions the inbox (c-8)
                 - check: a reply file appears → within 2 s a notification fires, nvim_get_current_win/buf unchanged,
                   the reply file is gone, and :CodriverReplies shows header + reply in a buffer with modifiable=false
                 - check: a second reply appends below the first in the same buffer
                 - check: after :CodriverStop a new reply file is still on disk 3 s later (timer stopped)
                 - command_surface_check: :CodriverReplies is registered and runs with no session without raising
       depends:  t-3, t-6, t-7
       preconditions: {run = "git diff --quiet -- lua/codriver/vendor", max = 1}
       status:   pending

Wave 4 (depends t-6, t-9, t-11)
  t-12 Register the SessionStart hook on arm
       files:    lua/codriver/hook/claude_settings.lua, lua/codriver/session.lua,
                 tests/codriver/hook_claude_settings_spec.lua, tests/nvim/hook_settings_check.lua
       covers:   c-6
       desc:     Add the codriver-session-hook.lua marker to HOOK_MARKERS; arm() installs it under hooks.SessionStart
                 with the same `nvim --clean -l` shape.
       contract: - arm() twice → exactly one codriver entry in hooks.SessionStart
                 - a user's own SessionStart entry survives arm() untouched
                 - a codriver session-hook entry with a different plugin root is replaced, not kept alongside
                 - PreToolUse, Stop and UserPromptSubmit arrays are byte-identical before/after the SessionStart pass
                 - the registered command's script path exists on disk
                 - "codriver-session-hook.lua" is not matched by the other markers and vice versa
       depends:  t-9
       status:   pending

  t-13 Document the message inbox in README
       files:    README.md, tests/codriver/readme_spec.lua
       covers:   c-10
       desc:     New README section: when :CodriverSendText queues instead of typing (and `!` drafts), the
                 .codriver_messages/ folder and its .gitignore entry, what Claude is told at session start, replies and
                 :CodriverReplies, and the pending count in :CodriverStatus/winbar.
       contract: - readme_spec fails if the section stops naming `.codriver_messages/`, `:CodriverReplies`,
                   `:CodriverSendText!`, `.gitignore`, and both `:CodriverStatus` and winbar
                 - readme_spec fails if the section claims tmux or the in-editor terminal queue files (c-13 stays true
                   in the docs)
       depends:  t-6, t-9, t-11
       status:   pending
```

## Coverage

- c-1  → t-6 (route + notify), t-1 (the write itself)
- c-2  → t-6
- c-3  → t-5 (Write/Edit), t-8 (rm), t-10 (prompt lists the folder)
- c-4  → t-5 (write escapes), t-8 (rm escapes, real-fs e2e)
- c-5  → t-4 (script + timing), t-8 (hook allows it by exact path)
- c-6  → t-9 (text + script), t-12 (registration)
- c-7  → t-10
- c-8  → t-3 (formatting), t-11 (live count, repaint)
- c-9  → t-2 (idempotent ensure), t-6 (wired before write, git status check)
- c-10 → t-13
- c-11 → t-1 (owner: temp+rename, the one pending filter); t-4, t-10 consume and test exclusion of dot-temps
- c-12 → t-1
- c-13 → t-6
- c-14 → t-1 (draft name), t-6 (`!` → draft), t-9 (draft instructions)
- c-15 → t-1 (replies never pending), t-5 (Write/Edit carve-out), t-8 (rm carve-out), t-9 (reply instructions)
- c-16 → t-7 (ingestion, stability, dedupe), t-11 (timer, command, focus, read-only buffer)

All 16 criteria covered.

## Judgment calls

- Watch script in Lua via `nvim --clean -l`, not POSIX sh — rejected sh because it would re-implement the pending filter; one `inbox.pending` shared by all three counters kills R3, and nvim is already on Claude's PATH for every hook.
- Inbox root derived from `session.project_dir` (the folder Neovim writes), not `ctx.project_root`/CLAUDE_PROJECT_DIR — rejected cwd-rooting because a Claude started in a subdir would get a carve-out over a folder nobody writes, and could plant one Neovim never reads.
- .gitignore failure fails the send closed (no message written, returns false) — rejected "warn and queue anyway" because it breaks c-9's "never in git status" and, via the false return, keeps c-2's snapshot honest.
- rm carve-out uses a character whitelist (`[A-Za-z0-9._/-]`, `-f` only) — rejected parsing shell quoting/globs because the hook sees the pre-expansion string; refusing every expansion metachar is the only way the resolved path is the path rm deletes.
- Reply "fully written" = two equal size+mtime observations across polls ≤500 ms apart — rejected asking Claude to write-then-rename because the navigator has no `mv`, and widening the allowlist for it is a second carve-out to defend.
- Reply headers from an in-memory `inbox.sent(name)` map, falling back to the message name — rejected keeping message copies on disk because Claude deletes the message and a second on-disk store is another place a partial/stale file can live.
- Reply files read only when lstat says regular file — rejected following symlinks because a planted `x.reply.md → ~/.ssh/id_rsa` would be rendered into a buffer.
- Inbox prompt line only for a linked Claude — rejected unlinked too because an unlinked Claude was never told to drain the inbox and two Claudes answering one message is worse than one not seeing it.
- Message seq is "1 + max existing for that second" with a no-clobber rename, failing past 9999 — rejected a process-global counter that wraps, because a restart or wrap would hand out an existing name and rename silently overwrites.
- SessionStart registration (t-12) waits for its script (t-9) — rejected registering in parallel because arm() would point every Claude start at a missing script and surface a hook error.
- Pure formatting (t-3) split from the live poller wiring (t-11) — the zero-pending "no inbox text" invariant is a string test that should not need a headless Neovim to fail.
