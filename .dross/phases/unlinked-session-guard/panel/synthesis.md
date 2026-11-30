# Panel synthesis — unlinked-session-guard

Judge inputs: spec.toml (9 criteria, 3 locked decisions), rules r-01/r-02, drafts risk.md (8 tasks / 3 waves),
mvp.md (3 tasks / 2 waves), verification.md (7 tasks / 3 waves). Draft claims were spot-checked against the
repo, read-only. Results:

- Confirmed: `state.publish()` runs inside `init.setup()`, so a record exists whenever codriver is loaded, not
  only while a session runs. A "session running" marker is therefore required.
- Confirmed: `session.stop()` clears the record and `ensure_server()` never republishes. After a stop/start, the
  record stays missing until the next role change. Risk's "today nothing does" claim is real.
- Confirmed: `publish_role` is a local closure inside `init.setup()`. `session.lua` cannot call it.
- Confirmed: no `DirChanged` autocmd exists yet.
- Confirmed: the harness sandboxes only `HOME` and `CLAUDE_CONFIG_DIR`. Each check sets `XDG_STATE_HOME` itself,
  and `CLAUDE_PROJECT_DIR` and `CODRIVER_STATE_FILE` are inherited from the runner.
- Confirmed: a `schema ~= 1` record makes `probe()` return `{live=true}` with no role, which is an indeterminate
  deny. Risk's argument against a schema bump holds.
- Every existing file path cited by the drafts exists.

## Scores

Scale: 1 (weak) to 5 (strong).

| Draft | Criteria coverage | Test-contract specificity | Granularity | Wave correctness |
|---|---|---|---|---|
| risk | 5. All 9 criteria are pinned at both levels, pure policy and real entrypoint, and every locked decision has a named test. Gap: the hook is never run against records the real plugin published. | 5. Contracts are framed as failure modes: root `/` special case, dangling symlink, reverse containment, scan-order independence, a real crashed socket with a reused pid, and the empty-env no-opt-out case. | 4. t-4 (notify) and t-5 (harness) sit near the "one file, <10 min" floor. Nothing is oversized. | 5. Every wave-N+1 edge consumes a wave-N output. t-8 is correctly after t-7 because it edits the same file and needs `notify.unlinked`. |
| mvp | 3. All 9 criteria are nominally covered. c-8 is tested only at the scan level, no_opt_out (the empty env var case) has no test, c-3 has one dedupe case, and c-9 reaches the entrypoint only by relying on scan. | 3. Good "if X breaks, Y fails" phrasing, but thin. The c-5 contract checks the merged role and never the combination of allowlists. | 2. t-2 covers the store, session lifecycle and setup (3 source files) with no busted spec. t-3 mixes the hook entrypoint and the in-Neovim receiver (two processes, two layers) and covers 8 of 9 criteria. | 5. Trivially correct: t-1 and t-2 touch disjoint files, and t-3 needs both. |
| verification | 5. All 9 criteria plus a real-publisher end-to-end check (t-7), the only draft that proves the plugin and the hook agree on field names. | 5. Has a parity table (unlinked equals linked across 11 tool/role cases), which is the strongest proof of `unlinked_role`, and a source-text assertion that stops the hook's fallback text drifting from the decision module. Some contracts are dense run-ons. | 3. t-6 bundles the guard and the notify fan-out across 2 check files (~20 scenarios). t-5 is close to too small (one call site plus a spec). | 5. t-5 needs t-3's setter, t-6 needs t-1..t-4, and t-7 needs t-5 and t-6. All correct. |

**Skeleton: risk.** It has the strongest per-task ownership of failure modes, the cleanest module-aligned split,
and correct waves. Verification is a close second and supplies the two pieces risk lacks: the real-publisher
end-to-end check and the parity table. MVP contributes no tasks; one of its scenarios (a real serving session in
process) backs the grafted end-to-end task.

## Merged plan

```
Phase unlinked-session-guard — 9 tasks across 3 waves

Wave 1
  t-1  Record address/project_dir, serving flag, and enumerate state records   [risk+verification]
       files:    lua/codriver/hook/state.lua, tests/codriver/hook_state_spec.lua,
                 tests/nvim/hook_state_check.lua
       covers:   c-8 (c-4 via the serving flag)
       desc:     publish() writes optional `address` and `project_dir`. `project_dir` is set only while a
                 module-level serving flag is on (set_serving(bool), held in state.lua memory and re-applied by
                 every publish(); clear() resets it) [verification mechanism, see D2]. new state.scan() lists
                 <stdpath(state)>/codriver/<pid>.json and returns { pid_from_name, record|nil, err } per file.
                 SCHEMA stays 1.
       contract: - a file containing `{not json` yields record=nil, err="corrupt", and scan() still returns
                   the valid records in the same directory                                          [risk]
                 - a mode-000 record (real fs, hook_state_check) yields record=nil instead of raising   [risk]
                 - `<pid>.json.tmp` and `notes.json` are never returned by scan()                [risk+verif]
                 - a missing <state>/codriver dir makes scan() return {} instead of raising          [risk]
                 - publish({role, address}) with serving on, then read(), round-trips address and
                   project_dir. With serving off, project_dir reads back nil, not vim.NIL         [risk+verif]
                 - set_serving(true) then a role-only publish() (the handover republish) still writes
                   project_dir. If publish drops it, the guard disarms after the first :CodriverHandover  [verif]
                 - clear() resets serving: the next publish() writes no project_dir                    [verif]
                 - a schema-1 record with no address/project_dir still probes live with its role via
                   probe(). The linked path is unchanged                                              [risk]
       depends:  —
       precond:  —

  t-2  Pure unlinked matcher: boundary, symlinks, liveness                      [risk+verification]
       files:    lua/codriver/hook/unlinked.lua, tests/codriver/hook_unlinked_spec.lua
       covers:   c-4, c-5, c-7, c-8, c-9
       desc:     Pure module (no vim.*). contains(nvim_dir, claude_dir, realpath) resolves both through
                 decision.resolve_path and matches on a segment boundary. match(entries, claude_dir, deps) returns
                 EVERY entry that is valid, live and containing, as probe-shaped session tables. deps =
                 { realpath, pid_alive, connectable }.
       contract: - contains("/code/app","/code/app-old") is false. ("/code/app","/code/app/sub") and
                   ("/code/app","/code/app") are true. ("/code/app/sub","/code/app") is false           [risk+mvp+verif]
                 - contains("/", "/anything") is true. A bare prefix.."/" check produces "//" and never matches  [risk]
                 - a trailing slash on either side does not change the result                         [risk]
                 - an injected realpath /tmp -> /private/tmp makes ("/private/tmp/x","/tmp/x/y") and the reverse true
                 - a realpath returning false (dangling symlink) on either side leaves the entry unmatched      [risk]
                 - record=nil, project_dir missing / "" / non-string, address missing, schema ~= 1, or
                   record.pid ~= pid_from_name: never in match() output (c-8)                       [risk+verif]
                 - pid_alive=true but connectable=false: excluded (c-9). pid_alive=false: excluded, and
                   connectable is never called (c-4)                                                  [risk]
                 - connectable is never called for an entry whose project_dir does not contain claude_dir [verif]
                 - two live containing entries (driver + navigator): both returned, order-independent (c-5) [risk]
                 - claude_dir nil/"" or unresolvable, and match({}, ...): both return {}            [risk+verif]
       depends:  —
       precond:  field names `address` / `project_dir` / `role` / `schema` / `pid` as in t-1

  t-3  Most-restrictive unlinked decision and unlinked note                      [risk+verification]
       files:    lua/codriver/hook/decision.lua, tests/codriver/hook_decision_spec.lua
       covers:   c-1, c-2, c-5, c-6
       desc:     decision.decide_unlinked(payload, sessions, ctx): {} -> allow. Otherwise run decide() against
                 each session and deny if ANY denies. reason = that deny's role reason + exported
                 decision.UNLINKED_NOTE ("not linked to the live codriver session" + ":CodriverStart").
                 decide() itself is unchanged.
       contract: - parity table: for Edit, Write, MultiEdit, NotebookEdit, Bash "rm x", Bash "git status",
                   Bash <test_command>, Read, an unknown tool, a .dross/ write and a write_allow path,
                   decide_unlinked(p,{rec}).permission == decide(p,rec).permission for both roles
                   (unlinked_role)                                                                    [verif]
                 - {driver,navigator} and {navigator,driver} both deny Edit. Order cannot flip c-5  [risk+verif]
                 - two navigators whose bash_allow differ deny a command only one allows (any-deny, not
                   first-match). See D3                                                              [risk+verif]
                 - a matched record with role "banana" denies with the indeterminate reason AND UNLINKED_NOTE
                   (c-2 "every refusal")                                                              [risk]
                 - every deny from decide_unlinked contains UNLINKED_NOTE AND the role reason
                   ("Matched rule:" / "role could not be determined")                                 [verif]
                 - sessions={} allows with no reason (c-4)                                       [risk+verif]
                 - no reason from plain decide() ever contains UNLINKED_NOTE (c-6 message isolation) [all three]
       depends:  —
       precond:  read the existing session-table fixtures at the top of hook_decision_spec.lua        [mvp]

  t-4  Per-Claude-session unlinked notification in Neovim                        [risk+verification]
       files:    lua/codriver/hook/notify.lua, tests/codriver/hook_notify_spec.lua
       covers:   c-3
       desc:     notify.unlinked(payload) shows one WARN per session_id for the life of the instance, with no
                 time window. The payload is untrusted RPC data.
       contract: - three unlinked({session_id="A"}) calls: exactly one vim.notify at WARN. session "B": a second
                   notify                                                                      [all three]
                 - the injected clock advanced 10 minutes, same id: still one notify (refused()'s 1s window
                   must not be reused)                                                           [risk+verif]
                 - session_id nil, session_id {} and a non-table payload: one notify total under a shared
                   "unknown" key, no error raised                                                [risk+verif]
                 - a session_id containing "\n" produces a single-line message                       [risk]
                 - the message contains "not linked" and ":CodriverStart"                       [risk+verif]
                 - _reset() clears the unlinked seen-set as well as refused()'s state           [risk+verif]
       depends:  —
       precond:  —

  t-5  Make hook subprocesses hermetic in the nvim harness                       [risk]
       files:    tests/nvim/harness.lua, tests/nvim/harness_selfcheck_check.lua,
                 tests/nvim/hook_entrypoint_check.lua  (judge addition, see precond)
       covers:   — (test infrastructure, see D8)
       desc:     harness.setup() clears inherited CLAUDE_PROJECT_DIR, CODRIVER_STATE_FILE and
                 CODRIVER_NVIM_ADDRESS, and points XDG_STATE_HOME at the sandbox. It exposes the pre-sandbox
                 value as harness.real_xdg_state_home, alongside harness.real_home.
       contract: - selfcheck: with CLAUDE_PROJECT_DIR / CODRIVER_STATE_FILE set in the parent env, a child
                   started by harness.run_hook sees them unset                                       [risk]
                 - selfcheck: the child's stdpath("state") is under harness.sandbox_root even when the parent
                   exported a real XDG_STATE_HOME                                                    [risk]
                 - hook_entrypoint_check scenario 6 (`mise where neovim`) still passes. It must read
                   harness.real_xdg_state_home, not a vim.env value captured after setup()     [judge, code check]
       depends:  —
       precond:  `mise run test-nvim` green on the base commit before the edit [risk]. Judge finding:
                 hook_entrypoint_check.lua:22 captures REAL_XDG_STATE_HOME *after* harness.setup(), and
                 harness_selfcheck's run_runner hands HOME back but inherits XDG_STATE_HOME. Both re-enter mise,
                 whose trust store lives under $XDG_STATE_HOME/mise. If setup() moves XDG_STATE_HOME without
                 exposing the real value, both checks break.

Wave 2
  t-6  Publish project_dir only while the session runs                           [risk+verification]
       files:    lua/codriver/init.lua, lua/codriver/session.lua,
                 tests/nvim/session_record_check.lua, tests/codriver/session_spec.lua
       covers:   c-4, c-1
       desc:     init.setup() publishes `address` (the servername it already resolves) on every publish.
                 session.ensure_server() calls hook_state.set_serving(true) and republishes on both started
                 and already_running. stop() keeps clear(). A DirChanged (global scope) autocmd republishes.
                 project_dir = getcwd(-1,-1). See D10.
       contract: - after setup() with no :CodriverStart, the record has address but no project_dir
                   (liveness_means_session_running)                                     [all three]
                 - after ensure_server(), project_dir == getcwd(-1,-1) in the file on disk, not only in memory
                                                                                                     [risk]
                 - role.set("driver") while running keeps project_dir                            [all three]
                 - :cd while running moves the record's project_dir. :lcd in one window does not      [risk]
                 - stop() removes the record. stop() then ensure_server() brings the record back with the
                   in-memory role and project_dir (restart republish, missing today)                   [risk]
                 - session_spec (fake vendor): a failed vendored start never calls set_serving(true). The
                   already_running path does call it (idempotent). stop() never calls set_serving(true)  [verif]
       depends:  t-1 (set_serving / address fields), t-5 (hermetic harness)
       precond:  confirm vendor().state.server is nil after a successful vendored stop() before keying
                 serving on it                                                                       [risk]

  t-7  Route unlinked hook calls through the guard                               [risk+verification+mvp]
       files:    scripts/codriver-hook.lua, tests/nvim/unlinked_guard_check.lua
       covers:   c-1, c-2, c-4, c-5, c-6, c-7, c-8, c-9
       desc:     Non-empty CODRIVER_STATE_FILE takes today's path with no scan. Otherwise the hook runs
                 state.scan() and unlinked.match() with the real realpath, vim.uv.kill and connectable
                 (sockconnect then chanclose), then decide_unlinked. Claude's dir is CLAUDE_PROJECT_DIR, then
                 the payload cwd, with no process-cwd fallback. A raise after a match produces a deny with the
                 unlinked text. A raise inside scan/match allows.
       contract: real processes, records written by hand into the sandbox state dir:
                 - a live `nvim --headless --listen <sock>` navigator record, project_dir=P,
                   CLAUDE_PROJECT_DIR=P/sub. Edit and Bash "rm x" each produce one JSON deny containing
                   UNLINKED_NOTE. Bash "git status" and Read produce empty stdout (c-1)       [risk+verif+mvp]
                 - the same record flipped to driver: Edit gives empty stdout (c-1)               [all three]
                 - crashed nvim: spawn nvim --listen, kill -9 it (socket file left behind), and write a record
                   with pid = a live `sleep 60`. Result: empty stdout, exit 0 (c-9 real-socket half)    [risk]
                 - no records, only dead-pid records, or a record without project_dir: empty stdout (c-4) [risk+verif]
                 - a corrupt or chmod-000 record with a live pid and live address, each alone: empty stdout
                   (c-8 at the entrypoint)                                                            [verif]
                 - driver + navigator live, both containing: deny (c-5 wiring, every match passed) [all three]
                 - project dir reached through a symlink the check creates (not /tmp, which is macOS-only)
                   matches. A sibling "P-old" project is allowed (c-7, real realpath)         [risk+verif+mvp]
                 - CODRIVER_STATE_FILE pointing at a live driver record while a live navigator record also
                   contains the project: empty stdout. A linked navigator deny lacks UNLINKED_NOTE (c-6) [all three]
                 - CODRIVER_STATE_FILE="" is treated as unlinked and enforced (no_opt_out)     [risk+verif]
                 - decide_unlinked forced to raise after a navigator match: deny containing UNLINKED_NOTE [risk]
                 - source-text assertion: the hook's mirrored fallback text contains decision.UNLINKED_NOTE
                   verbatim, so the two cannot drift                                                  [verif]
                 - every scenario: stdout is "" or exactly one JSON document, exit 0                    [risk]
       depends:  t-1, t-2, t-3, t-5
       precond:  grep tests/nvim/*_check.lua for run_hook calls with an empty or absent CODRIVER_STATE_FILE.
                 Confirm each sandboxes XDG_STATE_HOME and has no record carrying project_dir, so the new scan
                 cannot flip an existing allow expectation to deny                                [risk+verif]

Wave 3
  t-8  Notify matched Neovims once per Claude session                            [risk+verification]
       files:    scripts/codriver-hook.lua, tests/nvim/unlinked_notify_check.lua
       covers:   c-3, c-4, c-6
       desc:     On any unlinked match (allow or deny), rpcnotify each matched record's address with
                 notify.unlinked({session_id}). Guarded so an older loaded notify module without unlinked() is a
                 no-op. Suppress the per-call refused() notify for unlinked denies.
       contract: the receiver is this check process, using the async runner from enforcement_notify_check.lua,
                 with vim.notify stubbed:
                 - three navigator-denied calls with session_id "s1": exactly one unlinked notification and zero
                   "was blocked on" refused() messages                                           [risk+verif]
                 - a fourth call with "s2" produces a second notification                    [risk+verif+mvp]
                 - a driver-role match still notifies once (detection, not refusal)              [risk+verif]
                 - no record, dead-pid record, or record without project_dir: zero notifications (c-4) [risk+verif]
                 - a linked call never produces an unlinked notification (c-6)                        [verif]
                 - a matched record whose address is dead: decision unchanged, the hook exits 0 within the run
                   timeout                                                                            [risk]
       depends:  t-4, t-7
       precond:  reuse enforcement_notify_check.lua's vim.system + vim.wait runner. A blocking :wait()
                 never accepts the hook's RPC connection                                              [risk]

  t-9  End-to-end guard against a real codriver session                          [verification+mvp]
       files:    tests/nvim/unlinked_e2e_check.lua
       covers:   c-1, c-4
       desc:     Proves the fields the plugin really publishes are the fields the hook really reads. t-7 and
                 t-8 hand-write records and cannot prove this.
       contract: real codriver.setup() + session.ensure_server() in a sandbox project dir, with the hook run
                 using CODRIVER_STATE_FILE="" and CLAUDE_PROJECT_DIR=getcwd():
                 - Edit is denied with UNLINKED_NOTE                                             [verif+mvp]
                 - role.set("driver") allows. role.set("navigator") denies again (the flag survives the
                   republish)                                                                   [verif+mvp]
                 - :cd to an unrelated dir (DirChanged) allows                                        [verif]
                 - session.stop() gives allow with stdout ""                                     [verif+mvp]
                 - setup() alone, without ensure_server(), allows                                     [verif]
       depends:  t-6, t-7
       precond:  session_lifecycle_check.lua passes (the template for a real headless server) [verif]. If
                 sockconnect to this process's own address does not complete while it blocks in :wait(), switch
                 to t-8's async runner [judge, from risk t-8's precondition]
```

### Coverage

| Criterion | Tasks |
|---|---|
| c-1 | t-3 (parity), t-6, t-7, t-9 |
| c-2 | t-3, t-7 (including the source-text drift guard) |
| c-3 | t-4, t-8 |
| c-4 | t-2, t-3, t-6, t-7, t-8, t-9 |
| c-5 | t-2, t-3, t-7 |
| c-6 | t-3, t-7, t-8 |
| c-7 | t-2, t-7 |
| c-8 | t-1, t-2, t-7 |
| c-9 | t-2, t-7 |

Locked decisions:
- `unlinked_role`: the t-3 parity table.
- `liveness_means_session_running`: t-1 (serving flag), t-6 (set only by ensure_server), t-9 (setup alone allows).
- `no_opt_out`: t-7 (an empty env var is unlinked). No config key is added in any task.

Rule r-02: no task touches `lua/codriver/vendor/`.

## Disagreements

**D1. Encoding "session running" in the record.**
- risk and mvp: the presence of `project_dir`. It is absent unless the :CodriverStart server runs.
- verification: an always-present `cwd` plus a separate `session` boolean.
- Default: `project_dir` presence (2 of 3).
- Why it matters: with presence, c-8's "no project dir, never matched" gives `liveness_means_session_running` at no
  extra cost, and the record has only one field to get wrong. With two fields, `cwd` and `session` can disagree, and
  the matcher must check both. Verification's version keeps cwd visible for diagnostics.

**D2. Where the serving state lives and how session.lua triggers a republish.**
- verification: the flag sits in state.lua module memory, and every publish() re-applies it.
- risk: "one republish path" spread across init.lua and session.lua. The mechanism is unstated.
- mvp: ensure_server writes it, and it is "preserved across on_change".
- Default: verification's mechanism, carried in t-1's `set_serving` and used by t-6, but encoded as `project_dir`
  per D1.
- Why it matters: `publish_role` is a local closure inside `init.setup()` (verified), so session.lua cannot reach
  it. Risk's and mvp's versions need some back-channel they never specify. A dropped flag on the handover
  republish fails open silently, which is the failure this milestone exists to close.

**D3. The c-5 combine across multiple matched Neovims.**
- risk and verification: run decide() per record, and deny if any denies (an intersection of allowlists).
- mvp: `merge_unlinked` takes the first navigator by pid order, and its test_command, bash_allow and write_allow.
- Default: any-deny.
- Why it matters: with two navigators whose bash_allow differ, mvp's verdict depends on pid order and can allow a
  command the other navigator would refuse. The spec defines "most restrictive" by role only (see S5), so mvp's
  reading is not spec-illegal, just weaker.

**D4. Where the unlinked text is attached.**
- risk and verification: a separate `decide_unlinked` wrapper. decide() is untouched.
- mvp: decide() appends an `UNLINKED_TAIL` to every deny when `session.unlinked` is true.
- Default: the wrapper.
- Why it matters: c-6 requires the linked path to be decided "exactly as today". Changing decide() puts the linked
  path inside the diff. A wrapper keeps the change additive, and the "never on linked" test is a negative on
  unchanged code.

**D5. Where liveness filtering lives (pid, connect, c-8 validity).**
- risk and verification: a pure matcher with injected `pid_alive` and `connectable`. Risk's scan reports corrupt
  entries and lets the matcher filter them. Verification's scan filters them itself.
- mvp: state.scan() does pid, read, schema, project_dir and sockconnect filtering on the real filesystem, and the
  hook applies the project filter. mvp argues busted fakes "would be testing the fakes".
- Default: the pure matcher, with risk's split (scan reports, matcher filters) and verification's schema check
  grafted in.
- Why it matters: (a) c-9 policy (pid alive but no connect, so excluded) becomes busted-testable and runs every
  commit. (b) mvp's ordering connects to every live serving Neovim on the machine before checking the project.
  Verification's contract forbids that, because each connect is a socket round-trip on every hook call.

**D6. The notify receiver as its own task.**
- risk and verification: a separate t-4 (notify.lua + spec).
- mvp: folded into the entrypoint task.
- Default: separate.
- Why it matters: it is the only in-Neovim receiver change, with its own spec, and it runs in parallel in wave 1.
  Folding it in makes mvp's t-3 span two processes. Against keeping it separate: it sits near the "one file,
  <10 min" floor.

**D7. Splitting the guard from the notify fan-out.**
- risk: t-7 (guard) in wave 2, then t-8 (notify) in wave 3.
- verification: one t-6 with 2 check files, about 20 scenarios.
- mvp: one t-3.
- Default: split.
- Why it matters: both tasks edit `scripts/codriver-hook.lua`, so they are sequential either way. The split gives
  each task one reviewable concern, and the plan still has 3 waves because t-9 is wave 3 regardless. Cost: one
  extra same-file handoff.

**D8. Harness hermeticity: a task or a precondition.**
- risk: a dedicated t-5 that gates t-6 and t-7.
- verification and mvp: a precondition grep or read only.
- Default: keep t-5 (it is in wave 1 and adds no wave), with a judge-added contract.
- Why it matters: if a developer runs the suite from a codriver terminal or a Claude session, the inherited
  `CODRIVER_STATE_FILE` and `CLAUDE_PROJECT_DIR` reach hook children. Every existing check already sandboxes
  XDG_STATE_HOME itself (verified), so the hazard falls on new checks, not existing ones.
- Judge finding: t-5 as risk wrote it breaks hook_entrypoint_check's `mise where` scenario and the selfcheck's
  nested `mise run`, because both inherit or capture XDG_STATE_HOME after setup(). The added contract and
  precondition cover this. If the human rejects t-5, verification's precondition grep must move into t-7.

**D9. A real-publisher end-to-end check.**
- verification: a dedicated wave-3 t-7.
- mvp: built into t-3 (a real serving session in process).
- risk: none. All entrypoint checks use hand-written records.
- Default: include it as t-9.
- Why it matters: only a test against the real publisher catches a field-name or flag mismatch between t-1/t-6
  and t-2/t-7. Every other check passes on a hand-written record that the plugin would never produce.

**D10. Which working directory becomes the record's project dir.**
- risk: global `getcwd(-1,-1)`, republished on DirChanged, with a contract that `:lcd` does not move it.
- verification: `vim.fn.getcwd()` (window-local), republished on DirChanged.
- mvp: unspecified.
- Default: global.
- Why it matters: with window-local cwd, the record follows whichever window was current at the publish, so
  `:lcd` in a side window silently re-targets or disarms the guard. Note that `session.arm()` already writes
  settings.local.json at the window-local `vim.fn.getcwd()`, so with the global default the hook registration
  and the guard's project dir can point at different directories. See S6.

## Spec-level issues

**S1. A forged or stale `CODRIVER_STATE_FILE` is a bypass (c-6 vs `no_opt_out`).** Flagged by risk and
verification. Any non-empty `CODRIVER_STATE_FILE` takes the linked path and is "decided exactly as today", which
allows when the probe is not live. A hand-set `CODRIVER_STATE_FILE=/nonexistent` therefore skips the unlinked
guard: an env-var opt-out that `no_opt_out` forbids. Falling through to the scan when the linked probe is dead
would close it, but it conflicts with c-6's "from its own session's record only". The plan keeps c-6's literal
reading.

**S2. `NVIM_APPNAME` divergence.** Flagged as out of scope by risk and verification. The hook runs
`nvim --clean -l` and scans its own `stdpath("state")`. A user whose editor runs under `NVIM_APPNAME` publishes to
a different directory, so the guard silently fails open for them. No criterion covers it.

**S3. A Claude launched in a subdirectory may never run the hook.** Flagged by risk. c-1 enforces when the
Neovim's working directory *contains* Claude's project dir. A Claude started in `P/sub` may not load
`P/.claude/settings.local.json`, so the PreToolUse hook never fires and the guard cannot act. The "contains" half
of c-1 may be unreachable in practice. This is not verified against Claude Code's settings resolution.

**S4. Case-insensitive filesystems.** Flagged by risk. c-7 requires symlink resolution and segment-boundary
matching only. On case-insensitive APFS, `/Code/App` and `/code/app` are the same directory but compare unequal,
so the guard fails open. The spec neither requires nor excludes case folding.

**S5. c-5 defines "most restrictive" by role only.** Surfaced by D3. "Navigator if any of them is navigator"
does not say how two matched navigators with different `bash_allow`, `write_allow` or `test_command` combine.
Both mvp's first-navigator reading and the any-deny reading from risk and verification satisfy the text.

**S6. c-1's "working directory" does not specify scope.** Surfaced by D10. Global, tab-local and window-local cwd
can differ, and the existing hook registration (`session.arm()`) already uses the window-local one.

**S7. A parseable record with an unrecognised role.** Raised by risk. c-8 lists "unreadable, corrupt, or has no
project directory" as never matched, which allows. Risk treats a live, connectable record with role "banana" as
evidence of a session and denies (indeterminate + unlinked), and verification's contract implies the same. The
spec does not say whether an unknown role counts as "corrupt" under c-8, which would mean allow.
