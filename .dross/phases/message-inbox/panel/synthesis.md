# message-inbox — panel synthesis

Inputs: `panel/risk.md` (13 tasks / 4 waves), `panel/mvp.md` (7 / 3), `panel/verification.md` (12 / 4).
Code facts checked read-only against the tree before merging:

- `send.lua` routes tmux → terminal buffer → `OUTSIDE_WARNING` when connected → vendored send. `init.lua:353` already maps `!` to `submit = false`, so the send task does not need `init.lua`.
- `review/autosave.lua:64-66` advances the snapshot only when `send_to_terminal` returns truthy. c-2 holds as long as `send` returns false on a failed write.
- `hook/live.lua:224`: `ctx.project_root = CLAUDE_PROJECT_DIR or payload.cwd`, which is Claude's directory. Session records carry `project_dir = serving` (`hook/state.lua:169`), which is the directory Neovim serves. The existing `dross` root hangs off `ctx.project_root`.
- `writable_roots()` resolves each root through `ctx.realpath`. If `.codriver_messages` is itself a symlink, its target becomes the writable root unless the plan guards against it.
- `prompt_context.NAVIGATOR_HEAD` says "codriver's hook refuses every write and shell command not listed here". `tests/codriver/fixtures/write_corpus.lua` feeds both `hook_decision_spec` and `hook_prompt_context_spec`, which keeps decide and the prompt in bijection.
- `HOOK_MARKERS` has three entries. No SessionStart hook exists yet.
- All cited existing test files exist: `review_autosave_check`, `hook_settings_check`, `hook_install_check`, `command_surface_check`, `prompt_hook_check`, `winbar_check`, `readme_spec`.

**Preconditions policy:** `dross task add --help` shows `max` only by example (`{run = "go test ./x", max = 5}`) and never states what it bounds. The earlier plans (`external-terminal-tmux`) use `run` only, and `scoped-test-commands` has no preconditions. So `max` is dropped everywhere, and a precondition is kept only where its run-only form copies an attested shape:

- kept: the vendor guard `git diff --quiet -- lua/codriver/vendor`, verbatim from `external-terminal-tmux`
- kept: `command -v git`, in the shape of `command -v sh && …`
- dropped: `test -f lua/codriver/inbox/*.lua`, because `depends_on` already enforces it and it is tied to verification's module layout
- dropped: `command -v sh`, which is moot under the Lua watch default
- dropped: `nvim --clean --headless -l /dev/null`, because the test runner already needs nvim

## Scores

| Draft | Criteria coverage | Test-contract specificity | Granularity | Wave correctness |
|---|---|---|---|---|
| risk | 5. 16/16, each risk has one owner plus checks in the tasks that consume it. Only gap: c-11 is not checked through the live status/winbar wiring. | 5. Most adversarial: `-evil` prefix sibling, CRLF, seq 9999, cwd vs project root, folder itself symlinked, timer outliving `:CodriverStop`. | 4. 13 tasks, ≤4 files each, write and Bash carve-outs split. t-6 pulls in `init.lua` with no stated need. | 4. Dependencies are real and no two same-wave tasks share a file. README (t-13) waits for wave 4 although its contract needs no code. |
| mvp | 3. 16/16 on paper. c-4 lacks the prefix-sibling, folder-symlink and unlinked cases, and c-11 is not checked via status/winbar. | 3. Concrete but thin: no seq exhaustion, no gitignore missing-newline/CRLF cases, a short list of chained-command refusals, and `watch_command` returns nil for `'` paths. | 2. t-1 is an omnibus covering naming, fs queue, gitignore, sh script and instruction text: 3+ layers and 7 criteria. t-4, t-5 and t-6 each touch 5 files, so the split rule applies. | 3. Only 3 waves because tasks are bundled. t-7→t-6 is an `init.lua` file-sharing edge, not an output need. Putting README in wave 1 is correct. |
| verification | 5. 16/16. Adds a cross-check that the session text names only commands and paths the hook allows, and checks c-11 through the real poller. | 5. Mutation-oriented: each pending-filter clause fails one element, and "a count cached at send time fails". Real-process checks spawn the exact command Claude is handed. | 4. 12 tasks, ≤4 files each. But t-3 puts both c-4 attack surfaces (write and Bash) in one task, and t-1 bundles the gitignore merge with naming. | 3. t-6 registers SessionStart in wave 1, pointing at a script written in wave 3. Otherwise clean, with no same-wave file clashes. |

**Skeleton: risk.** It has the finest risk ownership, keeps the write and Bash carve-outs apart, and orders its waves soundly. Verification is a close runner-up and supplies the cross-check, the shell-section listing and its mutation-grade contract lines. mvp contributes the Usage-table row, the SessionStart matcher and the real growing-reply check.

## Merged plan

Task ids follow the risk draft so each task traces back to it. Grafted contract lines are marked `(+v)` from verification and `(+m)` from mvp.

```
Phase message-inbox — 13 tasks across 4 waves

Wave 1
  t-1  Add inbox core: names, atomic write, pending                         [risk+verification]
       files:    lua/codriver/inbox.lua (new), tests/codriver/inbox_spec.lua (new)
       covers:   c-11, c-12, c-14, c-15
       depends:  —
       desc:     Pure module (no vim.* at require time, fs injected), shared by Neovim and the hook scripts:
                 DIR = ".codriver_messages", REPLIES = "replies", dir(project_dir), name(now, seq, draft) →
                 `<UTC yyyymmddTHHMMSS>-<4-digit seq>.md` / `.draft.md`, write(dir, text, {draft}): mkdir -p, write a
                 dot-prefixed temp, then rename into a name that does not exist yet, with seq = 1 + max existing
                 for that second [D2]. Also pending(dir) = sorted non-dot `*.md` regular files directly in dir,
                 is_draft(name), reply_name(msg) = `<msg>.reply.md` with message_for_reply() as its inverse [D6],
                 and sent(name) → the text this Neovim queued, used for reply headers.
       contract: - a fake fs listing the folder between temp write and rename sees only a dot-prefixed name, and
                   pending() returns {} at that moment (c-11)
                 - rename fails → write returns false + reason, no non-dot file left, temp removed
                 - three writes in one fake second → -0001, -0002, -0003, and pending() returns them in that
                   order; a write in the next second sorts after all three (c-12)
                 - (+v) names from strictly increasing (stamp, seq) pairs crossing seq 0009→0010, drafts mixed in,
                   come back from pending() in generation order, so a numeric/alpha sort mismatch fails
                 - folder already holds `<same second>-0001.md` (restarted Neovim) → new message is -0002, existing
                   file's bytes unchanged
                 - seq 9999 taken within one second → write returns false, never wraps to 0000
                 - (+v) name({2026,12,4,10,10,10}, 7, false) == "20261204T101010-0007.md"; draft=true gives
                   "20261204T101010-0007.draft.md"
                 - pending() excludes `.x.md`, `x.txt`, a directory named `y.md`, `replies/` and its contents;
                   includes `x.draft.md`; is_draft tells the two apart by name (c-14, c-15)
                 - (+v) reply_name("…-0002.md") == "…-0002.md.reply.md"; message_for_reply inverts it;
                   message_for_reply("x.md") is nil
                 - written bytes equal input for multi-line UTF-8 with and without a trailing newline
                 - name() is UTC: a fake clock at +05:00 still yields the UTC stamp

  t-2  Idempotent .gitignore entry for the inbox                            [risk+verification]
       files:    lua/codriver/gitignore.lua (new), tests/codriver/gitignore_spec.lua (new)
       covers:   c-9
       depends:  —
       desc:     Pure ensure(text|nil) → new text, or nil when unchanged. ensure_file(project_dir) writes
                 atomically (temp + rename) and returns false + reason instead of raising.
       contract: - nil → exactly ".codriver_messages/\n"
                 - "node_modules" (no trailing newline) → "node_modules\n.codriver_messages/\n", never glued
                 - already ignored as `.codriver_messages/`, `/.codriver_messages/`, `.codriver_messages`,
                   `/.codriver_messages`, or any of these with surrounding whitespace → nil
                 - `# .codriver_messages/`, (+v) `!.codriver_messages/` and `.codriver_messages/foo` → still appends
                 - CRLF file → existing lines byte-identical, entry appended with CRLF
                 - ensure(ensure(x)) == nil for every fixture (no duplicate on later sends)
                 - ensure_file on an unwritable dir → false + reason, no raise

  t-3  Format inbox count in status and statusline                          [risk+verification]
       files:    lua/codriver/status.lua, lua/codriver/statusline.lua, tests/codriver/status_spec.lua,
                 tests/codriver/statusline_spec.lua
       covers:   c-8
       depends:  —
       desc:     status.describe() appends "N unanswered message(s)" when snapshot.inbox_pending > 0.
                 statusline gains inbox_component(count), which returns nil at 0. Both stay pure.
       contract: - inbox_pending nil or 0 → describe() byte-identical to the pre-phase string for every existing
                   fixture (no "inbox"/"unanswered"/"message" substring)
                 - 1 → "1 unanswered message"; 3 → "3 unanswered messages"
                 - listening=false with inbox_pending=2 still says "no session" and the count (no_claude_send)
                 - inbox_component(0) and inbox_component(nil) → nil; inbox_component(2).text contains "2"
                 - (+v) statusline.component(role) is deep-equal to its pre-phase output for both roles

Wave 2
  t-4  Ship the inbox watch script and its command                          [risk+verification]
       files:    scripts/codriver-inbox-watch.lua (new), lua/codriver/inbox.lua, tests/codriver/inbox_spec.lua,
                 tests/nvim/inbox_watch_check.lua (new)
       covers:   c-5, c-11
       depends:  t-1
       desc:     `nvim --clean -l` script [D9] that polls inbox.pending(<folder>) about once a second and exits 0,
                 printing names, as soon as any are pending. inbox.watch_command(project_dir) builds the one
                 shell-quoted string [D10] that the hook allows and Claude is told to run. The plugin root comes
                 from the module's own path.
       contract: - (+v) every check spawns exactly inbox.watch_command(sandbox) via vim.system, the string Claude
                   is handed, not the script path
                 - empty folder → still running after 3 s
                 - message renamed in at T → exits 0 by T + 2 s, stdout names it
                 - message already pending at start → exits within 0.5 s
                 - only a dot-temp, `replies/x.md.reply.md` and `notes.txt` present → still running after 3 s
                 - folder missing at start → keeps polling with no non-zero exit, and exits once a message appears
                 - spec: watch_command for a plugin root holding a space and a `'` splits under sh to exactly
                   [nvim, --clean, -l, <script>, <folder>]; the named script exists on disk

  t-5  Open the inbox folder to navigator writes                            [risk+mvp+verification]
       files:    lua/codriver/hook/decision.lua, tests/codriver/fixtures/write_corpus.lua,
                 tests/codriver/hook_decision_spec.lua
       covers:   c-3, c-4, c-15
       depends:  t-1
       desc:     writable_roots() gains an "inbox" root at inbox.dir(session.project_dir) [D1], descendants_only
                 and resolved through ctx.realpath. A root whose own realpath leaves the project is dropped [D5].
                 The corpus gains inbox paths and links, so the existing decide↔prompt bijection covers them.
       contract: - Write `<P>/.codriver_messages/20261204T101500-0001.md` (relative and absolute (+v)), (+m) Edit
                   of it, and Write `<P>/.codriver_messages/replies/x.md.reply.md` → allow while navigator (c-3, c-15)
                 - Write `<P>/.codriver_messages` (the folder itself) → deny
                 - `.codriver_messages/../src/a.lua` → deny; `.codriver_messages/link/x` with link → /elsewhere → deny
                 - folder itself a symlink to /elsewhere → Write `<P>/.codriver_messages/x.md` denied [D5]
                 - `<P>/.codriver_messages-evil/x.md` → deny (segment boundary)
                 - cwd `<P>/sub`: `<P>/sub/.codriver_messages/x.md` denied, `<P>/.codriver_messages/x.md` allowed
                 - project_dir behind a symlinked parent (/tmp → /private/tmp) still allows
                 - no project_dir on the session → no inbox root
                 - unlinked, two sessions with different project_dirs → refused (intersection); `.dross/gate/x`
                   stays refused
                 - (+v) driver role: every case above allowed, unchanged
                 - hook_prompt_context_spec's corpus bijection stays green with the new corpus entries

  t-6  Route outside-Neovim sends into the inbox                            [risk+mvp+verification]
       files:    lua/codriver/send.lua, tests/codriver/send_spec.lua, tests/nvim/inbox_send_check.lua (new)
       covers:   c-1, c-2, c-9, c-13, c-14
       depends:  t-1, t-2
       preconditions: {run = "git diff --quiet -- lua/codriver/vendor"}, {run = "command -v git"}
       desc:     Routing order: tmux → paste; valid terminal buffer → vendored send; session serving a project →
                 gitignore.ensure_file, then inbox.write into the serving project_dir [D1] (draft when
                 submit=false), then notify "queued" ("… no Claude connected yet" when unconnected); otherwise the
                 vendored send. Returns true only after the rename. OUTSIDE_WARNING retired. `init.lua` is not
                 touched (the risk draft listed it, but :353 already maps `!`).
       contract: - spec: tmux configured, serving and connected → tmux_send called, inbox and gitignore never (c-13)
                 - spec: valid terminal bufnr → vendored send, no inbox write (c-13)
                 - spec: no terminal, serving, connected → one write with the exact text, INFO "queued", no notify
                   containing "cannot type into its prompt", returns true (c-1)
                 - spec: serving, not connected → queued; notify says no Claude is connected yet (no_claude_send)
                 - spec: no session serving → vendored send, nothing written
                 - spec: submit=false → draft=true; submit=true → draft=false (c-14)
                 - spec: inbox write fails → returns false, notify names the error, no "queued" (c-2)
                 - spec: gitignore ensure fails → no message written, returns false [D4]
                 - check, real git sandbox: :CodriverSendText with multi-line UTF-8 → one file, bytes equal;
                   (+v) `git status --porcelain --untracked-files=all` lists `.gitignore` and nothing under
                   `.codriver_messages/`; a second send leaves exactly one entry line (c-9)
                 - check: :CodriverSendText! → one `*.draft.md`
                 - check (c-2): review-on-save while the folder is unwritable (a regular file squatting the
                   name, or (+v) chmod 500) → snapshot.get unchanged; once fixed, the next save's queued prompt
                   still contains the first change

  t-7  Ingest Claude's reply files safely                                   [risk+verification]
       files:    lua/codriver/replies.lua (new), tests/codriver/replies_spec.lua (new)
       covers:   c-16
       depends:  t-1
       desc:     tick() scans `<folder>/replies/` with fs, sink and notify injected. A regular `<msg>.reply.md`
                 is read only after two consecutive polls see the same size and mtime. It is then appended to
                 the sink under a header naming the message and its queued text (via inbox.sent, falling back to
                 the name) [D13], and unlinked. start/stop own a ≤500 ms timer (injectable factory) that also
                 fires on_pending(count) when the count changes.
       contract: - first sighting not read; second tick with same size/mtime → read, appended, unlinked
                 - size grows between ticks → not read until two equal observations (partial never read)
                 - a symlink or directory named `x.md.reply.md`, a dot-temp, `x.txt` → never read or unlinked
                 - unlink fails → not appended again on later ticks; one WARN
                 - two stable replies in one tick → appended in name order (newest at bottom)
                 - header has the original text when inbox.sent knows it, the message name otherwise
                 - notify once per reply at INFO; the fake api records no window/focus call
                 - replies/ missing → no-op; on_pending fires on 0→2 and 2→0 only; interval constant ≤ 500 ms

  t-13 Document the message inbox in README                                 [verification+risk+mvp]
       files:    README.md, tests/codriver/readme_spec.lua
       covers:   c-10
       depends:  t-1 [D12]
       desc:     "### Message inbox" under Usage: when :CodriverSendText queues instead of typing, `!` drafts, the
                 folder and its .gitignore entry, what Claude is told at session start, replies and
                 :CodriverReplies, and the pending count in :CodriverStatus/winbar. (+m)(+v) A :CodriverReplies row
                 in the Usage command table.
       contract: - (+v) the section contains inbox.DIR .. "/" read from the module (renaming the folder without the
                   README fails), plus `:CodriverSendText!`, "draft", `:CodriverReplies`, `:CodriverStatus`,
                   "winbar", "replies/", ".gitignore"
                 - the section says the inbox is used only for a Claude outside Neovim and not in tmux, and never
                   claims tmux or the in-editor terminal queue files (c-13 in the docs)
                 - the Usage table has a `:CodriverReplies` row

Wave 3
  t-8  Carve rm and the watch command into Bash                             [risk+verification]
       files:    lua/codriver/hook/inbox_bash.lua (new), lua/codriver/hook/decision.lua,
                 tests/codriver/hook_inbox_bash_spec.lua (new), tests/nvim/enforcement_inbox_check.lua (new)
       covers:   c-3, c-4, c-5, c-15
       depends:  t-4, t-5
       desc:     A navigator Bash branch ahead of bash.evaluate. It allows exactly
                 inbox.watch_command(session.project_dir) (whole string, trimmed). It allows `rm [-f] <path>...`
                 [D7] only when every argument is a plain path ([A-Za-z0-9._/-]) whose resolved target t-5's
                 inbox root covers.
       contract: - allow: `rm .codriver_messages/a.md`, `rm -f <P>/.codriver_messages/replies/a.md.reply.md`,
                   `rm .codriver_messages/a.md .codriver_messages/b.md` (c-3, c-15)
                 - refuse: `rm -r`/`-rf`/`-R`/`--recursive`/`-d` on the folder, `rm .codriver_messages` (c-4)
                 - refuse: `rm .codriver_messages/a.md src/b.lua` (also names another path) (c-4)
                 - refuse: `../` escapes, `link/x` with link → outside, `*.md`, `{a,../b}`, `~/x`, `$HOME/x`,
                   quoted/backslashed args, `;`, `&&`, `|`, `>`, newline; `/bin/rm`, `sudo rm`, `command rm`
                 - watch: the exact builder string is allowed; `<cmd> &`, `<cmd> && rm -rf ~`, `<cmd> /other`, the
                   same script under another root, and another project_dir's string are refused (c-5)
                 - (+v) driver role unaffected; unlinked gets the carve-out only when every matched session's
                   root agrees
                 - check through the real scripts/codriver-hook.lua with real on-disk symlinks: Write and rm into a
                   symlink inside the folder are denied and (+v) the outside target is byte-identical afterwards;
                   a plain message rm is allowed

  t-9  Build and emit session-start inbox instructions                      [risk+verification]
       files:    lua/codriver/hook/session_context.lua (new), scripts/codriver-session-hook.lua (new),
                 tests/codriver/hook_session_context_spec.lua (new), tests/nvim/session_hook_check.lua (new)
       covers:   c-6, c-14, c-15
       depends:  t-4
       desc:     Pure builder of the SessionStart additionalContext for a linked resolution. It gives the exact
                 watch command, to be run in the background. Per message: read it, answer it in the session,
                 write replies/<name>.reply.md, delete the message, re-arm the watch. Per draft: show it to the
                 user, delete it, wait, never act on it, write no reply. The script mirrors the prompt hook:
                 always exit 0, one JSON document or nothing.
       contract: - linked → text contains inbox.watch_command(project_dir) verbatim and "background"
                 - (+v) the text is built from exported fragments (BACKGROUND, READ, ANSWER, REPLY_PATH, DELETE,
                   REARM, DRAFT_SHOW, DRAFT_NEVER_ACT), one it() each, so deleting any instruction fails
                 - order: the reply is written before the message is deleted, then the watch is re-armed
                 - drafts (`.draft.md`) get no reply, are shown, deleted, never acted on
                 - same text for driver and navigator; unlinked and none → nil
                 - check: (+v) payload sources "startup", "resume" and "clear" each print exactly one JSON doc with
                   hookEventName "SessionStart"; garbage stdin → empty stdout, exit 0; no live session → empty
                   stdout, exit 0

  t-11 Wire poller, winbar, status and :CodriverReplies                     [risk+mvp+verification]
       files:    lua/codriver/init.lua, lua/codriver/winbar.lua, tests/nvim/inbox_lifecycle_check.lua (new),
                 tests/nvim/command_surface_check.lua
       covers:   c-8, c-11, c-16
       depends:  t-3, t-7
       preconditions: {run = "git diff --quiet -- lua/codriver/vendor"}
       desc:     :CodriverStart starts replies.start() on the serving dir; :CodriverStop and VimLeavePre stop
                 it. One poller drives both the replies and the winbar repaint via on_pending [D11]. The winbar
                 renders role + inbox_component. :CodriverStatus reads a fresh pending count. The new
                 :CodriverReplies opens the read-only reply buffer.
       contract: - two message files appear → within 2 s vim.o.winbar and :CodriverStatus both contain "2"
                 - (+v) both deleted by "Claude" (not via codriver) → within 2 s winbar equals the role-only render
                   and :CodriverStatus has no "unanswered" (a count cached at send time fails) (c-8)
                 - (+v) a dot-prefixed temp alone never raises the winbar count (c-11 through real wiring)
                 - a reply file appears → within 2 s a notification, nvim_get_current_win/buf unchanged, file gone,
                   :CodriverReplies shows header + reply; (+v) buffer modifiable=false, readonly, buftype=nofile,
                   and `:normal ix` errors
                 - (+m) a reply appended to every 300 ms is not read until it stops; the buffer never holds a
                   truncated body
                 - a second reply appends below the first
                 - after :CodriverStop a new reply file is still on disk 3 s later (timer stopped)
                 - command_surface_check: :CodriverReplies is registered, and (+v) with no session or replies it
                   opens an empty read-only buffer without raising

Wave 4
  t-10 List the inbox and pending messages in the prompt context            [risk+verification]
       files:    lua/codriver/hook/prompt_context.lua, scripts/codriver-prompt-hook.lua,
                 tests/codriver/hook_prompt_context_spec.lua, tests/nvim/prompt_hook_check.lua
       covers:   c-3, c-7, c-11
       depends:  t-5, t-8 [D3]
       desc:     build() takes an injected pending list for a linked Claude in either role and appends one inbox
                 line (count + names, oldest first). The script lists via inbox.pending(inbox.dir(project_dir)).
                 describe() labels the "inbox" root as codriver's message inbox. (+v) The shell section lists the
                 inbox rm form and the watch command, each gated through `allows`.
       contract: - pending {"b.md","a.md"} → one line saying 2 and naming a.md before b.md (c-7); driver too
                 - pending {} or nil → byte-identical to the pre-phase output for driver and navigator
                 - unlinked with pending → no inbox line; pending lister raises → role context still emitted
                 - navigator writable list has `<P>/.codriver_messages/` described as the message inbox, not
                   "write_allow entry" (c-3)
                 - (+v) the shell section contains the exact watch command and the rm form; with decide stubbed to
                   deny either, that line disappears (the context never promises what the hook refuses)
                 - check: real folder with a message, a dot-temp and a reply → context names only the message,
                   count 1 (c-11); empty folder → no inbox line; no live session → empty stdout, exit 0

  t-12 Register the SessionStart hook on arm                                [risk+mvp+verification]
       files:    lua/codriver/hook/claude_settings.lua, lua/codriver/session.lua,
                 tests/codriver/hook_claude_settings_spec.lua, tests/nvim/hook_settings_check.lua
       covers:   c-5, c-6, c-15
       depends:  t-8, t-9 [D8]
       desc:     Add the codriver-session-hook.lua marker to HOOK_MARKERS. arm() installs it under
                 hooks.SessionStart in the same `nvim --clean -l` shape, (+m) with a matcher that does not
                 exclude resume or clear. (+v) The end-to-end cross-check lives here: the installed command's
                 output is validated against decide.
       contract: - arm() twice → exactly one codriver entry in hooks.SessionStart
                 - a user's own SessionStart entry survives; a codriver entry with another plugin root is replaced
                 - PreToolUse, Stop and UserPromptSubmit arrays byte-identical before/after
                 - the registered script path exists on disk; markers do not cross-match, and (+v)
                   "codriver-session-notes.sh" is not treated as codriver's
                 - (+m) the registered matcher admits sources startup, resume and clear
                 - (+v) cross-check: run the registered command with a linked navigator session; the watch
                   command, the reply Write path and an rm of a message, as named in the emitted text, each get
                   permission "allow" from decision.decide. An instruction the hook would refuse fails here.
```

## Coverage

| Criterion | Tasks |
|---|---|
| c-1  | t-6 (route + notify), t-1 (the write) |
| c-2  | t-6 |
| c-3  | t-5 (Write/Edit), t-8 (rm), t-10 (prompt lists folder + rm/watch) |
| c-4  | t-5 (write escapes), t-8 (rm escapes, real-fs e2e) |
| c-5  | t-4 (script + timing), t-8 (exact allow), t-12 (cross-check) |
| c-6  | t-9 (text + script), t-12 (registration) |
| c-7  | t-10 |
| c-8  | t-3 (formatting), t-11 (live count, repaint, fresh status) |
| c-9  | t-2 (idempotent ensure), t-6 (wired before write, real `git status`) |
| c-10 | t-13 |
| c-11 | t-1 (temp+rename, the one pending filter), t-4, t-10, t-11 (each consumer excludes dot-temps) |
| c-12 | t-1 |
| c-13 | t-6 (t-13 keeps the docs honest) |
| c-14 | t-1 (draft name), t-6 (`!` → draft), t-9 (draft instructions) |
| c-15 | t-1 (replies never pending, reply_name), t-5 (Write carve-out), t-8 (rm carve-out), t-9 (instructions), t-12 (cross-check) |
| c-16 | t-7 (ingestion, stability, dedupe), t-11 (timer, command, focus, read-only buffer) |

All 16 criteria covered. No two same-wave tasks share a file:

- W1: inbox, gitignore, status/statusline
- W2: inbox+watch, decision, send, replies, README
- W3: inbox_bash+decision, session_context, init+winbar
- W4: prompt_context, claude_settings+session

## Disagreements

1. **Carve-out and queue root: whose directory is "the project".**
   - risk: root the inbox at `session.project_dir`, the dir Neovim serves and writes. It rejects `ctx.project_root` explicitly.
   - mvp and verification: root at `ctx.project_root` (`CLAUDE_PROJECT_DIR` or payload cwd), following the existing `dross` root. mvp's send also writes under `cwd`.
   - Provisional: `session.project_dir` for the queue, the carve-out, the watch command and the prompt listing (t-5, t-6, t-8, t-10).
   - Why it matters: when Claude is launched in a subdirectory, the two roots differ. The ctx-rooted plans would then watch, list and open a folder Neovim never writes, so c-5/c-6/c-7 fail silently. They would also let Claude plant a folder Neovim never reads.

2. **No-clobber mechanism: rename vs hard-link.**
   - risk and mvp: check-then-rename, with seq bumped past existing names.
   - verification: write the dot-temp, then `link()` to the final name (EEXIST → next seq), then unlink the temp. It rejects rename because `rename` silently replaces an existing file.
   - Provisional: rename, because the locked, confirmed, one-way `message_file_format` decision says "renamed into place". t-1 keeps verification's "existing file's bytes unchanged" contract.
   - Why it matters: check-then-rename has a cross-process race. Two Neovims serving one project can pick the same seq in the same second and one overwrites the other, violating c-12. Only the link form closes that race, and adopting it means amending a confirmed one-way decision. That is the user's call, not the planner's.

3. **Does the navigator prompt list the inbox `rm` and the watch command in its shell section?**
   - verification: yes, each gated through `allows`.
   - risk and mvp: list only the folder under writes, the c-3 minimum.
   - Provisional: list them (grafted into t-10). This moves t-10 to wave 4 behind t-8.
   - Why it matters: `NAVIGATOR_HEAD` tells Claude on every prompt that the hook "refuses every … shell command not listed here". Without the listing, each prompt contradicts the session-start instructions, and a cautious Claude may refuse to delete or re-arm.

4. **.gitignore failure handling.**
   - risk: fail closed. No message is written and send returns false.
   - verification: fail open. The message is queued anyway and the gitignore failure is reported.
   - mvp: `queue()` does both steps and the behaviour is unspecified.
   - Provisional: fail closed (t-6 contract).
   - Why it matters: fail closed honours c-9's "never in `git status`" and, through the false return, keeps the c-2 snapshot honest. But a read-only `.gitignore` then blocks every send and review until fixed. Fail open delivers the message but can leak message files into `git status`.

5. **Guarding `.codriver_messages` itself being a symlink.**
   - risk and verification: refuse writes when the folder itself realpaths outside the project.
   - mvp: explicitly no guard, because a navigator cannot create symlinks and no criterion names the case.
   - Provisional: guard (t-5).
   - Why it matters: `writable_roots()` resolves roots through realpath. A pre-existing `.codriver_messages → ~/` (made by the human, a driver-mode Claude or a checkout) would make its target navigator-writable, an escape that c-4's spirit forbids.

6. **Reply file naming, and whether top-level `*.reply.md` counts as pending.**
   - risk and mvp: literal `replies/<message name>.reply.md`, giving `…-0001.md.reply.md`.
   - verification: the stem, giving `…-0001.reply.md`, to avoid a double extension. Its watch script also excludes a top-level `*.reply.md` from pending.
   - Provisional: the literal form (spec c-15 verbatim) and the locked pending filter unchanged (non-dot `*.md` directly in the folder).
   - Why it matters: Claude's instructions, both carve-out tests and the reply→message header mapping must agree on one form. Verification's extra exclusion would make the watch script disagree with the prompt and status counters. Without that exclusion, though, a reply Claude misplaces at top level is counted as a pending message.

7. **`rm` flag policy.**
   - risk and mvp: allow `-f` only.
   - verification: no options at all, because message names are fixed-shape and nothing legitimate needs `-f`.
   - Provisional: allow `-f` only (t-8). Every operand must still resolve inside the folder, so `-f` opens no new path.
   - Why it matters: it decides whether Claude's natural `rm -f` is refused, costing a failed tool call per message, or allowed.

8. **SessionStart registration: when and where.**
   - risk: register only after the script exists (t-12 after t-9) and assert the script path exists.
   - verification: register in wave 1 with no dependency.
   - mvp: bundle the registration with the script in one 5-file task.
   - Provisional: after the script, and additionally after t-8 so verification's text↔decide cross-check can run end-to-end inside t-12.
   - Why it matters: a wave-1 `arm()` points every Claude start at a missing script until wave 3, which on this dogfooded plugin means hook errors in the developer's own sessions.

9. **Watch script language.**
   - risk: Lua via `nvim --clean -l`, calling the same `inbox.pending` used by the prompt hook and status.
   - mvp and verification: POSIX sh (cheap long-running loop, gated by shellcheck/shfmt).
   - Provisional: Lua, from the skeleton (t-4). Verification's "spawn the exact command" check is kept so either language is tested the same way.
   - Why it matters: sh re-implements the pending filter, and divergence between the counters (risk's R3) is then defended only by fixtures. Lua costs a resident nvim process (tens of MB) for the hours Claude keeps the watch running.

10. **Watch command for project paths containing `'`.**
    - mvp: `watch_command()` returns nil.
    - risk and verification: shell-quote, with a round-trip contract.
    - Provisional: quote (t-4).
    - Why it matters: under mvp, a project path with `'` gets no watch command at all, so c-5/c-6 silently fail there.

11. **What refreshes the pending count.**
    - mvp: a separate 1 s timer in `winbar.lua`, distinct from the reply poller.
    - risk: one ≤500 ms poller reporting via `on_pending`.
    - verification: one `inbox/poll.lua` timer, plus a fresh read on `:CodriverStatus`.
    - Provisional: one poller, plus a fresh read on `:CodriverStatus` (t-11).
    - Why it matters: two timers double the stop/leak surface (risk's R14) and couple `winbar.lua` to the fs. A count cached anywhere goes stale when Claude deletes files Neovim never hears about.

12. **README wave.**
    - mvp: wave 1 with no dependency, since it documents spec behaviour.
    - verification: after t-1, reading `FOLDER` from the module.
    - risk: wave 4, after send, session context and wiring.
    - Provisional: after t-1 (wave 2), with verification's module-read contract.
    - Why it matters: only verification's form gives the README test a real output dependency, so a folder rename breaks the docs test. Risk's wave 4 serialises the docs behind code its contract never reads.

13. **What heads a reply in the buffer.**
    - mvp: `## <message name>` only.
    - risk and verification: the name plus the original message text from an in-memory record kept at queue time, since the message file is usually deleted before the reply is harvested.
    - Provisional: name plus text when known, name otherwise (t-1 `sent()`, t-7).
    - Why it matters: it is the one reading of c-16's "headed by the message it answers" that tells the user what was asked. It costs an in-memory map that is lost on restart, so replies after a restart fall back to the bare name.
