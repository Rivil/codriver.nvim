Phase unlinked-session-guard — 3 tasks across 2 waves

Wave 1
  t-1  Add unlinked project match and role merge
       files:    lua/codriver/hook/decision.lua, tests/codriver/hook_decision_spec.lua
       covers:   c-2, c-5, c-6, c-7
       description: Pure additions to the decision core. `project_contains(nvim_dir, claude_dir, realpath)` resolves
                    both via the existing resolve_path and reuses matches_allowed_prefix for the segment boundary.
                    `merge_unlinked(records)` returns a session table with live=true, unlinked=true and the first
                    navigator record's fields (pid-sorted), else driver. decide() appends an UNLINKED_TAIL
                    ("not linked to the live codriver session — start Claude from :CodriverStart") to every deny
                    reason when session.unlinked is true, and never otherwise.
       contract: - project_contains("/code/app", "/code/app-old") returns false; ("/code/app", "/code/app/sub") and
                   ("/code/app", "/code/app") return true; injected realpath mapping /tmp -> /private/tmp makes
                   ("/private/tmp/x", "/tmp/x") true — if the boundary check regresses to a bare prefix, the
                   app-old case fails.
                 - merge_unlinked({driver, navigator}) yields role "navigator"; merge_unlinked({driver, driver})
                   yields "driver" — if merge picks first-seen instead of most restrictive, the mixed case fails.
                 - decide(Edit, merged navigator) deny reason contains both NAVIGATOR_HEAD and ":CodriverStart";
                   decide(Bash "rm -rf x", merged navigator) likewise; decide(Edit, merged driver) allows.
                 - decide(Edit, linked navigator session without `unlinked`) reason does NOT contain
                   ":CodriverStart" — if the tail leaks onto linked refusals, this fails.
       depends_on: []
       preconditions: [read tests/codriver/hook_decision_spec.lua header for the existing session-table fixtures]
       status:   pending

  t-2  Publish serving project dir and scan live records
       files:    lua/codriver/hook/state.lua, lua/codriver/session.lua, lua/codriver/init.lua,
                 tests/nvim/hook_state_check.lua
       covers:   c-4, c-8, c-9
       description: Record gains `address` (always, from init's resolved servername) and `project_dir` (only while
                    the :CodriverStart server runs — set by session.ensure_server on started/already_running,
                    preserved across role on_change republishes; stop() already clears the file). New
                    `state.scan()` globs stdpath("state")/codriver/*.json and keeps a record only if: pid alive,
                    read() ok, schema/pid match, project_dir present, and sockconnect(record.address) succeeds
                    (channel closed after). Project filtering is not done here (t-3 applies project_contains).
       contract: - after setup() but before ensure_server(), the published record has no project_dir and scan()
                   returns {} — if project_dir is written at setup, an editor with no session would match (breaks
                   liveness_means_session_running).
                 - after ensure_server() then role.set("driver"), the record still carries project_dir — if
                   publish_role drops it, scan returns {} after the first handover.
                 - a hand-written record with a live pid (this process) but address pointing at a non-listening
                   socket path is excluded from scan — the pid-reuse case of c-9.
                 - records that are corrupt JSON, missing project_dir, or keyed on a dead pid are each excluded from
                   scan; with only those present scan returns {} (c-4, c-8).
       depends_on: []
       preconditions: [confirm `nvim --clean` resolves stdpath("state") to the same XDG_STATE_HOME the editor
                       publishes under — hook_state_check.lua's XDG_STATE_HOME override is the reference]
       status:   pending

Wave 2 (depends t-1, t-2)
  t-3  Enforce and notify unlinked Claude in hook
       files:    scripts/codriver-hook.lua, lua/codriver/hook/notify.lua, tests/codriver/hook_notify_spec.lua,
                 tests/nvim/enforcement_unlinked_check.lua
       covers:   c-1, c-2, c-3, c-4, c-5, c-6, c-7, c-9
       description: When CODRIVER_STATE_FILE is empty/unset, the hook calls state.scan() and keeps records where
                    decision.project_contains(record.project_dir, project_root, realpath); none → allow silently.
                    Otherwise decide with decision.merge_unlinked(records), and rpcnotify every matched
                    record's address with `notify.unlinked({ session_id = payload.session_id })` regardless of
                    verdict. notify.unlinked warns once per session_id for the Neovim's lifetime (no time window).
                    The linked path (env present) is untouched.
       contract: - hook_notify_spec: unlinked({session_id="a"}) twice → vim.notify called once; then
                   unlinked({session_id="b"}) → called a second time — if dedupe is keyed on tool/path or the
                   1s window, the repeated "a" call notifies twice.
                 - enforcement_unlinked_check, navigator serving session in this process, hook run with env
                   stripped of CODRIVER_* and CLAUDE_PROJECT_DIR=<cwd>/sub: Edit → deny JSON whose reason contains
                   ":CodriverStart"; Bash "rm x" → deny; Bash "git status" → no stdout; Read → no stdout.
                 - same check after role.set("driver"): Edit → no stdout (c-1 driver arm).
                 - same check after session stop(): Edit → no stdout, no notification (c-4).
                 - a second hand-written navigator record (serving, project_dir = cwd, address = this process's own
                   servername under another live pid) while this session is driver: Edit → deny (c-5).
                 - linked run (CODRIVER_STATE_FILE set to this pid's file) while role is driver and the second
                   navigator record from above is present: Edit → allow, and a navigator-linked deny reason lacks
                   ":CodriverStart" (c-6).
                 - CLAUDE_PROJECT_DIR=<cwd>-old with a serving navigator session: Edit → no stdout; with the session's
                   cwd reached through a symlinked sandbox dir and CLAUDE_PROJECT_DIR given via the real path: Edit →
                   deny (real-fs side of c-7 — fails if the entrypoint skips passing realpath).
                 - three Edit calls with the same payload session_id produce exactly one vim.notify in the serving
                   Neovim (c-3, end to end).
       depends_on: [t-1, t-2]
       preconditions: [read tests/nvim/harness.lua run_hook to confirm how it builds the child env, so the
                       unlinked runs can actually strip CODRIVER_STATE_FILE/CODRIVER_NVIM_ADDRESS]
       status:   pending

## Coverage

| Criterion | Tasks |
|---|---|
| c-1 navigator/driver enforcement for unlinked Claude | t-3 (end to end), t-1 (decide on merged session) |
| c-2 unlinked refusal message | t-1 (reason text), t-3 (end to end) |
| c-3 one notification per session_id | t-3 |
| c-4 no live Neovim → unaffected | t-2 (scan returns {}), t-3 (hook allows silently) |
| c-5 most restrictive role across matches | t-1 (merge), t-3 (end to end) |
| c-6 linked Claude decided as today | t-1 (no tail on linked), t-3 (linked run ignores other navigator) |
| c-7 symlink + segment-boundary matching | t-1 (pure), t-3 (real fs symlink at the entrypoint) |
| c-8 unreadable/corrupt/no-project-dir never matched | t-2 |
| c-9 dead-pid / pid reuse needs address connect | t-2 (scan), t-3 (hook relies on scan) |

All 9 criteria covered.

## Judgment calls

- Liveness signal = `project_dir` written only while the server runs; rejected a separate `serving` boolean or an RPC round-trip asking Neovim for its status — reusing c-8's "no project dir → never matched" gives liveness_means_session_running for free with no new field and no blocking RPC in the hook.
- Address connectivity checked in `state.scan` (sockconnect, then close); rejected `nvim_exec_lua` rpcrequest to read the live role — a blocking request to a busy editor can stall every hook call, and c-9 only asks that the address accept a connection.
- Multiple navigator records: use the first navigator by pid order for test_command/bash_allow/write_allow; rejected intersecting allowlists — c-5 only requires the navigator role, intersection is speculative structure.
- Unlinked message appended as a tail to the existing reason inside decision.decide; rejected a separate deny builder in the entrypoint — keeps all refusal text in the pure, busted-tested core and gives c-6's "never on linked" a one-line test.
- Notification fires on every unlinked detection (allow or deny), deduped forever per session_id in notify.lua; rejected reusing `refused()`'s 1s window — c-3 says per session, not per burst.
- `state.scan()` returns all live serving records and the hook applies project_contains; rejected filtering inside scan — that would make t-2 depend on t-1's decision.lua and collapse the wave-1 parallelism.
- No new busted spec for state.scan; its contract lives in the real-fs hook_state_check.lua because scan is all filesystem/socket boundary and the busted vim fakes would be testing the fakes.
- Three tasks, not four: entrypoint wiring and notify.unlinked are merged (the notify call only exists to be invoked from the hook, and one nvim check proves both); decision additions stay separate from state so they can run in parallel in wave 1.
- No opt-out env var or config switch anywhere (locked no_opt_out); nothing under lua/codriver/vendor/ is touched (r-02).
