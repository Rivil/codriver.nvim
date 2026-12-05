# message-inbox — verification lens draft

Lens: every task below was derived from the test contract first. For each
criterion I wrote the test that would fail if the criterion broke, then sized
the smallest task that makes that test satisfiable. Where one surface is
checked twice (pure spec plus real-process check) that is deliberate: c-4, c-5,
c-11 and c-16 are about filesystem/process behaviour (symlinks, rename timing,
partial writes, timers) that a fake can agree with while the real thing breaks.

Shared invariant carried from the existing code: a context line must never
promise what the hook refuses. prompt_context already enforces this for the
writable list; this plan extends it to the inbox `rm` form and the watch command
and cross-checks the SessionStart text against the PreToolUse decision.

```
Phase message-inbox — 12 tasks across 4 waves

Wave 1
  t-1  Add inbox naming, pending filter, gitignore merge
       files:    lua/codriver/inbox/format.lua, tests/codriver/inbox_format_spec.lua
       desc:     Pure module (no vim.*, hook-safe): FOLDER = ".codriver_messages", REPLIES = "replies",
                 message_name(utc_stamp, seq, draft), is_pending(name), pending(entries) sorted,
                 is_draft(name), reply_name(message) / message_for_reply(reply),
                 gitignore_merge(content|nil) -> new content or nil when already ignored,
                 watch_command(plugin_root, project_root) -> one shell-quoted line.
       covers:   c-9, c-11, c-12, c-14, c-15
       depends:  —
       contract:
         - message_name({2026,12,4,10,10,10}, 7, false) == "20261204T101010-0007.md"; draft=true gives
           "20261204T101010-0007.draft.md"; seq 10000 raises (4-digit field cannot overflow silently)
         - pending({".20261204T101010-0001.md", "20261204T101010-0002.md", "20261204T101010-0003.draft.md",
           "replies", "20261204T101010-0001.reply.md", "notes.txt", "x.md.tmp"}) returns exactly
           {"20261204T101010-0002.md", "20261204T101010-0003.draft.md"} — dropping the dot-prefix test, the
           .reply.md exclusion or the *.md suffix test each fails one element
         - names generated from strictly increasing (stamp, seq) pairs, drafts and normals mixed, come back
           from pending() in generation order — a numeric/alpha sort mismatch (seq "10" vs "0009") fails
         - reply_name("20261204T101010-0002.md") == "20261204T101010-0002.reply.md" and
           message_for_reply() inverts it; message_for_reply("x.md") is nil
         - gitignore_merge(nil) == ".codriver_messages/\n"; gitignore_merge("dist\n*.log") ==
           "dist\n*.log\n.codriver_messages/\n" (missing trailing newline repaired, prior lines byte-equal);
           gitignore_merge of content already holding ".codriver_messages/", ".codriver_messages",
           "/.codriver_messages/" or "/.codriver_messages" (with surrounding whitespace) returns nil;
           "# .codriver_messages/" (a comment) and "!.codriver_messages/" do not count as ignoring it
         - watch_command("/p l", "/w/a'b") is a single line in which both paths survive
           `sh -c 'printf %s'`-style round-trip byte-equal; identical inputs give identical strings

  t-6  Register a SessionStart hook on arm
       files:    lua/codriver/hook/claude_settings.lua, lua/codriver/session.lua,
                 tests/codriver/hook_claude_settings_spec.lua, tests/nvim/hook_install_check.lua
       desc:     Add "codriver%-session%-hook%.lua" to HOOK_MARKERS; arm() installs
                 `nvim --clean -l <root>/scripts/codriver-session-hook.lua` under hooks.SessionStart.
       covers:   c-6
       depends:  —
       contract:
         - merge() of a doc holding a user SessionStart hook plus a stale codriver session-hook entry
           (different plugin root) keeps the user's entry and leaves exactly one codriver entry
         - "codriver-session-notes.sh" is not treated as codriver's (marker is the full basename)
         - hook_install_check: after :CodriverStart, settings.local.json has hooks.SessionStart with one
           command ending in scripts/codriver-session-hook.lua, and PreToolUse / Stop / UserPromptSubmit
           entries are unchanged; a second :CodriverStart does not add a second SessionStart entry

  t-9  Render pending count in status and statusline
       files:    lua/codriver/status.lua, lua/codriver/statusline.lua,
                 tests/codriver/status_spec.lua, tests/codriver/statusline_spec.lua
       desc:     describe(snapshot) appends an unanswered-messages clause when snapshot.inbox_pending > 0;
                 component(role, pending) appends the count to the label text.
       covers:   c-8
       depends:  —
       contract:
         - describe({listening, connected, port=1, inbox_pending=2}) contains "2 unanswered messages";
           inbox_pending=1 says "1 unanswered message" (singular)
         - describe() with inbox_pending 0 or nil is byte-equal to the pre-phase line for the same snapshot,
           and contains neither "inbox" nor "unanswered"
         - component("navigator", 3).text contains "3"; component(role, 0) and component(role, nil) are
           deep-equal to component(role) for both roles (highlight unchanged)
         - with no session (listening=false) a non-zero inbox_pending is still reported — messages queued
           before a Claude connects (no_claude_send) must stay visible

Wave 2
  t-2  Ship the polling inbox watch script
       files:    scripts/codriver-inbox-watch.sh, tests/nvim/inbox_watch_check.lua
       desc:     POSIX sh: loop over direct children of the folder argument, exit 0 on the first non-dot
                 *.md that is not *.reply.md, else sleep 1; a missing folder means "nothing pending".
       covers:   c-5, c-11, c-15
       depends:  t-1
       contract: (check spawns exactly format.watch_command(plugin_root, sandbox_project) via vim.system)
         - a pending message already present: process exits 0 within 500 ms
         - empty folder: process still running at 3 s (killed by the check) — an always-exit script fails
         - message renamed into place at T: exit observed by T + 2 s
         - only ".20261204T101010-0001.md", "replies/20261204T101010-0001.reply.md" and a top-level
           "20261204T101010-0001.reply.md" present for 3 s: still running (c-11 temp name, c-15 replies)
         - folder absent at start, created and populated at T: exit by T + 2 s, no non-zero exit before
         - `mise run check` shellcheck/shfmt pass on the script (no bashisms)

  t-3  Open the inbox carve-out in the hook
       files:    lua/codriver/hook/decision.lua, lua/codriver/hook/live.lua,
                 tests/codriver/hook_decision_spec.lua, tests/nvim/enforcement_inbox_check.lua
       desc:     writable_roots() gains an "inbox" root (<project>/.codriver_messages, descendants_only);
                 navigator Bash allows (a) the exact trimmed watch_command(ctx.plugin_root, ctx.project_root)
                 and (b) `rm <path>...` with no options/metachars where every path resolves (through
                 realpath, from ctx.cwd) strictly inside the inbox root. live.ctx() carries plugin_root.
       covers:   c-3, c-4, c-15
       depends:  t-1
       contract:
         - allow (navigator): Write and Edit of .codriver_messages/20261204T101010-0001.md, relative and
           absolute; Write of .codriver_messages/replies/20261204T101010-0001.reply.md;
           `rm .codriver_messages/20261204T101010-0001.md`; `rm <abs>/.codriver_messages/a.md b.md` when
           cwd is the folder; the exact watch command
         - deny: Write .codriver_messages/../src/x.lua; Write .codriver_messages/link.md where realpath maps
           it to /etc/x; Write .codriver_messages/a.md when .codriver_messages itself realpaths to /tmp/x;
           Write .codriver_messages (the folder itself)
         - deny rm: `rm -r .codriver_messages`; `rm .codriver_messages`; `rm -f .codriver_messages/a.md`;
           `rm .codriver_messages/a.md src/main.lua`; `rm .codriver_messages/a.md && ls`;
           `rm .codriver_messages/*.md`; `rm .codriver_messages/../x`; `rm "$HOME"/x`; `rm ~/x`;
           `rm .codriver_messages/link.md` where link.md realpaths outside
         - deny: watch command with a different plugin root, different project, or a suffix
           (`<cmd>; rm -rf ~`, `<cmd> &`) — exact match, not prefix
         - driver role unaffected (every case above allowed); unlinked decide_unlinked gets the same
           carve-out only when every matched session's root agrees
         - enforcement_inbox_check (real hook subprocess, real fs): a real symlink
           .codriver_messages/evil.md -> <sandbox>/outside.txt is refused for Write and rm and
           outside.txt is byte-identical afterwards; a real `rm` of a message is allowed

  t-7  Queue message files atomically, never clobbering
       files:    lua/codriver/inbox/queue.lua, tests/codriver/inbox_queue_spec.lua,
                 tests/nvim/inbox_queue_check.lua
       desc:     queue(project_root, text, {draft}, deps): mkdir folder, gitignore_merge the root .gitignore,
                 write text to a dot-prefixed temp name, then hard-link (no-clobber) to the final name and
                 unlink the temp; on EEXIST bump seq and retry. Records name -> text for reply headers.
       covers:   c-9, c-11, c-12, c-14
       depends:  t-1
       contract:
         - spec, fake fs op log: the only non-dot path ever created is created by link after the temp
           file's write+close succeeded; a write failure returns (false, err), leaves no non-dot file and
           removes the temp
         - spec, frozen clock: three queues in one second produce -0001, -0002, -0003; pending() of the
           folder returns them in send order; each file's bytes equal its text
         - spec: an existing "<same stamp>-0001.md" from another writer, or a link() that fails EEXIST,
           makes the new message take the next seq; the existing file's bytes are unchanged
         - spec: draft=true yields a *.draft.md name; draft=false never does
         - check (real fs + real git repo): text with "\n", trailing spaces and "ü✓" arrives byte-equal;
           no .gitignore -> created as ".codriver_messages/\n"; "dist\n*.log" -> appended once; a second
           and third queue leave .gitignore byte-identical; `git status --porcelain --untracked-files=all`
           lists nothing under .codriver_messages/
         - check: .gitignore not writable -> the message is still queued (gitignore failure is reported,
           not fatal to the send)

  t-12 Document the message inbox in README
       files:    README.md, tests/codriver/readme_spec.lua
       desc:     New "### Message inbox" subsection under Usage; :CodriverReplies row in the command table;
                 :CodriverSendText row says it queues when Claude runs outside Neovim.
       covers:   c-10
       depends:  t-1
       contract:
         - readme_spec: the "### Message inbox" section contains format.FOLDER .. "/" (read from the module,
           so renaming the folder without the README fails), ":CodriverSendText", ":CodriverSendText!",
           "draft", ":CodriverReplies", ":CodriverStatus", "winbar", "replies/", ".gitignore", "tmux"
         - readme_spec: the section states the inbox is used only when Claude is outside Neovim and not
           in tmux — asserting the substring "outside Neovim" and "tmux" in the same section
         - readme_spec: the Usage command table has a `:CodriverReplies` row

Wave 3
  t-4  List the inbox and pending messages in prompt context
       files:    lua/codriver/hook/prompt_context.lua, scripts/codriver-prompt-hook.lua,
                 tests/codriver/hook_prompt_context_spec.lua, tests/nvim/prompt_hook_check.lua
       desc:     describe() names the "inbox" root; the shell section lists the inbox rm form and the watch
                 command, each gated through `allows`; build() appends an inbox line from
                 ctx.inbox_pending (names, oldest first) for a linked Claude in any role. The script lists
                 the folder and filters through format.pending().
       covers:   c-3, c-7
       depends:  t-1, t-3
       contract:
         - navigator context's writes section contains "`<project>/.codriver_messages/`"; the shell section
           contains the exact watch command
         - with decision stubbed to deny the watch command / the rm form, that line disappears (the context
           never promises what the hook refuses)
         - ctx.inbox_pending = {"…-0001.md","…-0002.draft.md"} -> text contains "2" and both names, -0001
           before -0002; same for driver role
         - inbox_pending {} or nil -> output byte-equal to the pre-phase output for the same resolution
         - prompt_hook_check (real script): folder holding ".…-0003.md", "replies/x.reply.md" and one real
           message -> additionalContext names only that message and the count 1; empty folder -> no inbox
           line; no live session -> empty stdout, exit 0

  t-5  Tell a linked Claude how to drain the inbox
       files:    lua/codriver/hook/session_context.lua, scripts/codriver-session-hook.lua,
                 tests/codriver/hook_session_context_spec.lua, tests/nvim/session_hook_check.lua
       desc:     Pure build(resolution) -> instruction text for kind "linked" only: run the watch command in
                 the background; per message read it, answer in-session, write
                 replies/<stem>.reply.md (non-draft), delete the message, re-arm; per draft show it to the
                 user, delete it, wait, never act. Script emits one SessionStart document, fails open.
       covers:   c-6, c-14, c-15
       depends:  t-1, t-3
       contract:
         - linked resolution -> text contains format.watch_command(plugin_root, project_root) verbatim,
           and exported fragments BACKGROUND, READ, ANSWER, REPLY_PATH (".codriver_messages/replies/" and
           ".reply.md"), DELETE, REARM, DRAFT_SHOW, DRAFT_NEVER_ACT — deleting any instruction fails its it()
         - kind "none" and "unlinked" -> nil (no instructions to a Claude not linked)
         - session_hook_check: payloads with source "startup", "resume" and "clear" each print exactly one
           JSON doc with hookEventName "SessionStart" and that text; no live session or garbage stdin ->
           empty stdout, exit 0
         - session_hook_check cross-check: the watch command, the reply Write path and an rm of a message,
           as named in the emitted text, each get permission "allow" from decision.decide for a navigator
           session — an instruction the hook would refuse fails here

  t-8  Route outside-Neovim sends into the inbox
       files:    lua/codriver/send.lua, tests/codriver/send_spec.lua, tests/nvim/inbox_send_check.lua
       desc:     New branch after the terminal check: session listening and no tmux/terminal -> queue
                 (draft = submit == false), INFO notify "queued" (or "queued with no Claude connected yet"),
                 return the queue's ok. OUTSIDE_WARNING retired. No session -> vendored send unchanged.
       covers:   c-1, c-2, c-13, c-14
       depends:  t-7
       contract:
         - spec: connected, no tmux, no terminal -> queue called once with ("hi", {draft=false}); notify
           level INFO contains "queued"; no notification contains "cannot type into its prompt"; returns true
         - spec: listening, not connected -> queued; message contains "no Claude connected yet"
         - spec: tmux configured, or a valid terminal buffer -> queue never called, tmux_send / vendored
           send called exactly as before (c-13)
         - spec: submit=false -> {draft=true}
         - spec: queue returns (false, "EACCES") -> send returns false and notifies WARN naming the error
         - spec: no session at all -> vendored send (its own warning), queue never called
         - inbox_send_check (real :CodriverSendText, connected client stubbed, no terminal): exactly one file
           in <cwd>/.codriver_messages, bytes == "hello world"; `:CodriverSendText! hi` adds one *.draft.md
         - inbox_send_check (c-2): review_on_save on, navigator; save with a change -> one message file
           holding the review prompt; chmod 500 the folder, change+save -> no new file and the snapshot is
           unchanged; chmod 700, save again -> the new message contains the hunk from the failed save

  t-10 Harvest replies into a read-only buffer
       files:    lua/codriver/inbox/replies.lua, tests/nvim/inbox_replies_check.lua
       desc:     tick(project_root, deps): for each non-dot *.reply.md in replies/, read it only once its
                 size and mtime match the previous tick; append "## <message name>" + the queued text (from
                 t-7's record, if known) + the reply to one nofile buffer; notify; delete the file. open()
                 shows the buffer.
       covers:   c-16
       depends:  t-1, t-7
       contract:
         - a reply seen for the first time is not read; at the next tick with unchanged size/mtime it is
           appended and the file deleted — a reader that harvests on first sight fails
         - a reply whose size grows between ticks is not read until two ticks agree (partial never read)
         - two replies harvested in order appear in the buffer with the older at the top, each under a
           header naming its message and, for a message queued in this Neovim, its original text
         - the buffer has modifiable=false, readonly=true, buftype="nofile"; a user `:normal ix` errors
         - after a tick: current window, current buffer and mode are unchanged; vim.notify received a
           message containing "Claude replied" and ":CodriverReplies"
         - dot-prefixed and non-.reply.md files in replies/ are left alone and never appear in the buffer

Wave 4
  t-11 Wire inbox poller, :CodriverReplies and winbar count
       files:    lua/codriver/inbox/poll.lua, lua/codriver/init.lua, lua/codriver/winbar.lua,
                 tests/nvim/inbox_status_check.lua
       desc:     poll.start/stop a 500 ms uv timer for the session's lifetime (start_session, stop_command,
                 VimLeavePre): each tick runs replies.tick and repaints the winbar with the pending count.
                 status_command passes a fresh pending count into status.describe. Register :CodriverReplies.
       covers:   c-8, c-16
       depends:  t-9, t-10
       contract:
         - after :CodriverStart, two pending messages written into the folder -> within 2 s vim.o.winbar
           contains "2"; :CodriverStatus's notification contains "2 unanswered"
         - deleting both -> within 2 s winbar equals the role-only render and :CodriverStatus has no
           "unanswered" — a count cached at send time fails
         - a dot-prefixed temp file alone never raises the winbar count (c-11 through the real wiring)
         - a reply file written at T is in the :CodriverReplies buffer and deleted from disk by T + 2 s;
           the current window is unchanged
         - nvim_get_commands() has CodriverReplies; running it with no replies opens an empty read-only
           buffer, not an error
         - after :CodriverStop, a reply written to the folder is still on disk 2 s later (timer stopped)
```

## Coverage

| Criterion | Tasks |
|---|---|
| c-1 | t-8 |
| c-2 | t-8 |
| c-3 | t-3, t-4 |
| c-4 | t-3 |
| c-5 | t-2 |
| c-6 | t-5, t-6 |
| c-7 | t-4 |
| c-8 | t-9, t-11 |
| c-9 | t-1, t-7 |
| c-10 | t-12 |
| c-11 | t-1, t-2, t-7, t-11 |
| c-12 | t-1, t-7 |
| c-13 | t-8 |
| c-14 | t-1, t-5, t-7, t-8 |
| c-15 | t-1, t-2, t-3, t-5 |
| c-16 | t-10, t-11 |

All 16 criteria covered. Locked decisions honoured: no_claude_send (t-8 listening branch), tmux_route
(t-8 keeps tmux first), bang_semantics (t-8 draft flag, t-5 draft instruction), gitignore_mechanism (t-1
merge + t-7 root .gitignore write), message_file_format (t-1 names, t-7 dot-temp + rename-into-place),
reply_display (t-10 buffer + notify, t-11 :CodriverReplies), watch_command (t-2 sh polling, t-3 exact
allow). Nothing touches lua/codriver/vendor/ (r-02).

Preconditions (as `{run, max}` gates):
- t-2: `{run = "command -v sh", max = 0}` — script is POSIX sh
- t-3, t-4, t-5: `{run = "test -f lua/codriver/inbox/format.lua", max = 0}`
- t-7, t-8: `{run = "command -v git", max = 0}` — the git-status contract needs a real git
- t-8, t-11: `{run = "git diff --quiet -- lua/codriver/vendor", max = 0}` — send/init sit next to vendored
  terminal code
- t-10, t-11: `{run = "test -f lua/codriver/inbox/queue.lua", max = 0}`

## Judgment calls

- Pure `inbox/format.lua` shared by hooks and Neovim, rejected one `inbox.lua` with vim.* — hook scripts and busted need the name/pending/watch-command rules without vim, and one source of truth stops the watch script, prompt context and status disagreeing on "pending".
- Watch script in POSIX sh, rejected `nvim --clean -l` Lua — it runs for hours in Claude's background shell; an sh loop has no startup cost and shellcheck already gates scripts.
- Watch check spawns `format.watch_command(...)` rather than the script path directly, rejected testing the script in isolation — the contract is about the command Claude is handed, so the test runs that exact string.
- No-clobber via hard-link from the dot temp (EEXIST -> next seq), rejected plain rename — rename silently replaces an existing file, which c-12 forbids when two Neovims share a project.
- Reply completeness by size+mtime stable across two 500 ms ticks, rejected asking Claude to write-then-rename — rename needs `mv`, which would widen the navigator Bash carve-out; worst case still fits c-16's 2 s.
- Navigator `rm` accepts no options and no shell metacharacters (globs, quotes, `$`, `~`, chains), rejected allowing `-f` / globs — message names are fixed-shape, so nothing legitimate needs them, and each one is a way to resolve outside the folder that the decision core cannot see.
- Reply name is `<message stem>.reply.md`, rejected `<message name>.reply.md` (`…-0001.md.reply.md`) — the spec's "<message name>" reads naturally as the stem, and the double extension would make `*.md` filters ambiguous.
- Reply header shows the original message text from an in-Neovim record kept by queue(), rejected re-reading the message file — Claude deletes the message right after writing the reply, so the file is usually gone before the poll sees the reply.
- Gitignore detection is line-based on the four equivalent spellings, rejected `git check-ignore` — works with no git and no repo, is pure and busted-testable; a broader user pattern only costs one redundant line.
- SessionStart registration (t-6) split from the session-context text (t-5), rejected one task — arming is a Neovim-session-layer change with its own install check and can run in wave 1.
- The SessionStart check cross-validates every command/path it names against decision.decide, rejected trusting t-3's spec — an instruction the hook refuses would leave a navigator unable to drain the inbox, and only a cross-check catches the two drifting apart.
- Pending count read fresh on :CodriverStatus and each poll tick, rejected a counter maintained by queue() — Claude deletes files Neovim never hears about, so only the folder is the truth.
