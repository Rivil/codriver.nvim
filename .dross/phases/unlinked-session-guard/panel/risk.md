# Panel draft — risk lens (failure modes drive the graph)

Each task owns one family of failure modes and is the only task whose tests
pin it. Pure policy lives in busted-testable modules with injected
`realpath` / `pid_alive` / `connectable`; real-filesystem and real-socket
behaviour is pinned once, in the task that owns the impure implementation.

Record field contract fixed across tasks (t-1 writes, t-2 reads, t-6 sets):
`address` (the Neovim RPC address computed in setup()), `project_dir`
(present only while the :CodriverStart server runs). No schema bump.

```
Phase unlinked-session-guard — 8 tasks across 3 waves

Wave 1
  t-1  Record address/project_dir and enumerate state records
       files:    lua/codriver/hook/state.lua, tests/codriver/hook_state_spec.lua,
                 tests/nvim/hook_state_check.lua
       covers:   c-8
       desc:     publish() writes optional `address` + `project_dir` (vim.NIL
                 normalised to nil on read, like the other optional fields);
                 new state.scan() lists <stdpath(state)>/codriver/<pid>.json and
                 returns { pid_from_name, record|nil, err } per file. SCHEMA stays 1.
       contract: - a record file containing `{not json` yields record=nil,
                   err="corrupt" from scan(), and scan() still returns the other
                   (valid) records in the same directory
                 - a record file with mode 000 (real fs, hook_state_check) yields
                   record=nil instead of raising out of scan()
                 - `<pid>.json.tmp` (publish's in-flight temp) and `notes.json`
                   (non-numeric stem) are never returned by scan()
                 - a missing <state>/codriver directory makes scan() return {}
                   rather than raise
                 - publish({role, address, project_dir}) then read() round-trips
                   both new fields; publish() without them reads back nil, not
                   vim.NIL (else t-2 would treat vim.NIL as a project dir)
                 - a schema-1 record with no address/project_dir still probes
                   live with its role via probe() (linked path unchanged; a
                   schema bump would indeterminate-deny every running older nvim)
       depends:  —
       precond:  —

  t-2  Pure unlinked matcher: boundary, symlinks, liveness
       files:    lua/codriver/hook/unlinked.lua, tests/codriver/hook_unlinked_spec.lua
       covers:   c-7, c-8, c-9, c-4, c-5
       desc:     New pure module (no vim.*). contains(nvim_dir, claude_dir, realpath)
                 resolves both via decision.resolve_path and matches on a segment
                 boundary; match(entries, claude_dir, deps) returns EVERY entry
                 that is valid + live + containing, as probe-shaped session tables.
       contract: - contains("/code/app", "/code/app-old") is false;
                   ("/code/app", "/code/app/sub") and ("/code/app", "/code/app")
                   are true; ("/code/app/sub", "/code/app") is false (parent of
                   nvim cwd is not contained)
                 - contains("/", "/anything") is true (root special-case: a bare
                   `prefix.."/"` check makes it "//" and silently never matches)
                 - trailing slash on either side ("/code/app/") does not change
                   the result
                 - with injected realpath mapping /tmp -> /private/tmp,
                   contains("/private/tmp/x", "/tmp/x/y") and the reverse are true
                 - a realpath that returns false (dangling symlink) on either
                   side makes the entry unmatched, not matched-by-prefix
                 - entry with record=nil, or record without project_dir, or
                   without address, or record.pid ~= pid_from_name → never in
                   match() output (c-8)
                 - pid_alive=true but connectable(address)=false → excluded
                   (c-9: reused pid of a crashed nvim); pid_alive=false → excluded
                   and connectable is never called (c-4 dead-pid records)
                 - two live containing entries (driver + navigator) → both
                   returned, order-independent (c-5 cannot be decided on the
                   first hit)
                 - claude_dir nil/"" → {} (no evidence of a project, no match)
       depends:  —
       precond:  field names `address` / `project_dir` / `role` as in the record
                 contract above

  t-3  Most-restrictive unlinked decision + linked-message text
       files:    lua/codriver/hook/decision.lua, tests/codriver/hook_decision_spec.lua
       covers:   c-1, c-2, c-5, c-6
       desc:     decision.decide_unlinked(payload, sessions, ctx): {} → allow;
                 otherwise run decide() against each session, deny if ANY denies,
                 reason = that deny's role reason + UNLINKED text naming
                 :CodriverStart. decide() itself unchanged.
       contract: - sessions={navigator} + Edit outside .dross → deny whose reason
                   contains both the existing "Claude is navigator" head and
                   "not linked" + ":CodriverStart"
                 - sessions={navigator} + Bash `rm -rf x` → deny with unlinked text;
                   Bash on that record's test_command → allow (same allowlist as a
                   linked navigator, c-1)
                 - sessions={driver} + Edit → allow
                 - sessions={driver, navigator} AND {navigator, driver} → deny
                   (order cannot flip c-5)
                 - two navigators with different bash_allow, command allowed by
                   only one → deny (most restrictive = any deny, not union)
                 - a matched record with role "banana" → deny with the
                   indeterminate reason AND the unlinked text (c-2 "every refusal")
                 - sessions={} → allow, no reason (c-4)
                 - decide() for a linked navigator deny never contains
                   "not linked" (c-6 message isolation)
       depends:  —
       precond:  —

  t-4  Per-Claude-session unlinked notification in Neovim
       files:    lua/codriver/hook/notify.lua, tests/codriver/hook_notify_spec.lua
       covers:   c-3
       desc:     notify.unlinked(payload) shows one WARN per session_id for the
                 life of the instance (no time window); payload is untrusted RPC
                 data — non-string session_id collapses to one sentinel key,
                 control chars stripped.
       contract: - two unlinked({session_id="abc"}) calls → exactly one
                   vim.notify; a third with session_id="def" → second notify
                 - calls 10 minutes apart (injected clock) for the same id → still
                   one notify (refused()'s 1s window must not be reused here)
                 - session_id=nil and session_id={} → one notify total between
                   them, no error raised
                 - session_id containing "\n" → message is a single line
                 - message names :CodriverStart
                 - _reset() clears unlinked dedupe state as well as refused()'s
       depends:  —
       precond:  —

  t-5  Make hook subprocesses hermetic in the nvim harness
       files:    tests/nvim/harness.lua, tests/nvim/harness_selfcheck_check.lua
       covers:   — (test infrastructure; see Judgment calls)
       desc:     harness.setup() clears inherited CLAUDE_PROJECT_DIR,
                 CODRIVER_STATE_FILE, CODRIVER_NVIM_ADDRESS and points
                 XDG_STATE_HOME at the sandbox, so a hook child can never scan
                 the developer's real state dir or inherit a real project dir.
       contract: - selfcheck: with CLAUDE_PROJECT_DIR / CODRIVER_STATE_FILE set
                   in the parent env, harness.run_hook's child sees them unset
                   (child prints its env via a probe script)
                 - selfcheck: the child's stdpath("state") is under
                   harness.sandbox_root, even when the parent env exported a real
                   XDG_STATE_HOME
       depends:  —
       precond:  `mise run test-nvim` green on the base commit before the edit,
                 so any later red is attributable

Wave 2 (t-6 depends t-1, t-5; t-7 depends t-1, t-2, t-3, t-5)
  t-6  Publish project_dir only while the session runs
       files:    lua/codriver/init.lua, lua/codriver/session.lua,
                 tests/nvim/session_record_check.lua
       covers:   c-4
       desc:     One republish path: record carries `address` always and
                 `project_dir = getcwd(-1,-1)` only while vendor state.server is
                 set; republished after ensure_server (started or
                 already_running), on role change, and on DirChanged. stop() and
                 VimLeavePre keep clearing.
       contract: - after setup() with no :CodriverStart the record has address
                   but no project_dir (liveness_means_session_running: a loaded
                   but idle codriver never restricts a plain Claude)
                 - after ensure_server() project_dir == getcwd(-1,-1)
                 - role.set("driver") while running keeps project_dir (the
                   on_change republish must not drop it)
                 - :cd to another dir while running → record's project_dir follows;
                   :lcd in one window does NOT change it
                 - stop() → record file gone; stop() then ensure_server() →
                   record back with the in-memory role and project_dir (restart
                   must republish, today nothing does)
       depends:  t-1, t-5
       precond:  confirm vendor().state.server is nil after a successful
                 vendored stop() before keying project_dir on it

  t-7  Route unlinked hook calls through the guard
       files:    scripts/codriver-hook.lua, tests/nvim/unlinked_guard_check.lua
       covers:   c-1, c-2, c-4, c-5, c-6, c-7, c-9
       desc:     Entrypoint: non-empty CODRIVER_STATE_FILE → today's path, no
                 scan. Otherwise state.scan() + unlinked.match() with real
                 realpath / vim.uv.kill / connectable (sockconnect pipe, or tcp
                 for loopback host:port, then chanclose) → decide_unlinked.
                 Raise after a match → deny with unlinked indeterminate text;
                 raise inside scan/match → allow.
       contract: real processes, hand-written records in the sandbox state dir:
                 - live `nvim --headless --listen <sock>` record, navigator,
                   project_dir=P, CLAUDE_PROJECT_DIR=P/sub: Edit → one JSON deny
                   with "not linked"; Bash `git status` → empty stdout (c-1)
                 - same record flipped to driver → empty stdout (c-1)
                 - crashed nvim: spawn nvim --listen, kill -9 it (socket file
                   left behind), write its record with pid = a live `sleep 60`
                   pid → empty stdout, exit 0 (c-9 real-socket half)
                 - no records at all, and only dead-pid records → empty stdout
                   (c-4)
                 - two live nvims (driver + navigator) both containing → deny (c-5
                   wiring: entrypoint must pass every match)
                 - project dir reached through a symlink created by the check
                   (not /tmp, which is macOS-only) → matched (c-7, real realpath)
                 - CODRIVER_STATE_FILE pointing at a live driver record while a
                   live navigator record also contains the project → empty stdout;
                   linked navigator deny reason lacks "not linked" (c-6)
                 - CODRIVER_STATE_FILE="" → treated as unlinked and enforced (an
                   empty env var is not an opt-out, no_opt_out)
                 - decide_unlinked forced to raise (malformed Bash tool_input
                   after a navigator match) → deny containing "not linked"
                 - every scenario: stdout is "" or exactly one JSON document,
                   exit code 0
       depends:  t-1, t-2, t-3, t-5
       precond:  grep tests/nvim/*_check.lua for run_hook calls without
                 CODRIVER_STATE_FILE in a process that started a server; confirm
                 they still expect allow under the new scan before editing

Wave 3 (depends t-4, t-7)
  t-8  Notify matched Neovims once per Claude session
       files:    scripts/codriver-hook.lua, tests/nvim/unlinked_notify_check.lua
       covers:   c-3, c-4
       desc:     On any unlinked match (allow or deny) rpcnotify each matched
                 record's address with notify.unlinked({session_id}) — guarded so
                 an older loaded notify module without unlinked() is a no-op;
                 suppress the per-call refused() notify for unlinked denies.
       contract: receiver = this check process (async spawn pattern from
                 enforcement_notify_check.lua), vim.notify stubbed:
                 - three navigator-denied calls with session_id "s1" → exactly one
                   notification, and zero "was blocked on" refused() messages
                 - a fourth call with session_id "s2" → second notification
                 - a driver-role match → still notifies once (detection, not
                   refusal, triggers c-3)
                 - no live record / dead-pid record → zero notifications (c-4)
                 - a matched record whose address is dead → decision unchanged,
                   hook exits 0 within the run timeout
       depends:  t-4, t-7
       precond:  reuse enforcement_notify_check.lua's vim.system+vim.wait runner;
                 a blocking :wait() never accepts the hook's RPC connection
```

## Coverage

| Criterion | Tasks | Risk owned |
|---|---|---|
| c-1 | t-3, t-7 | t-3: navigator/driver policy for unlinked; t-7: entrypoint wiring end-to-end |
| c-2 | t-3, t-7 | t-3: text on every deny incl. indeterminate; t-7: internal-error fallback text |
| c-3 | t-4, t-8 | t-4: once-per-session_id dedupe; t-8: fan-out + no per-call spam |
| c-4 | t-2, t-3, t-6, t-7, t-8 | t-2: dead pid excluded; t-3: empty → allow; t-6: idle codriver never publishes project_dir; t-7: no-records e2e; t-8: no notify |
| c-5 | t-2, t-3, t-7 | t-2: all matches returned; t-3: any-deny combinator; t-7: entrypoint passes all |
| c-6 | t-3, t-7 | t-3: linked text isolation; t-7: env routing precedence |
| c-7 | t-2, t-7 | t-2: boundary/root/trailing slash/injected symlink; t-7: real realpath |
| c-8 | t-1, t-2 | t-1: corrupt/unreadable/tmp files at fs level; t-2: missing project_dir/address/pid mismatch |
| c-9 | t-2, t-7 | t-2: pid AND connect policy; t-7: real crashed-socket + reused pid |

Locked decisions: unlinked_role → t-3; liveness_means_session_running → t-6;
no_opt_out → t-7 (empty-env scenario) and no config key added anywhere.

## Judgment calls

- Additive `address`/`project_dir` fields, SCHEMA stays 1; rejected a schema bump — a bump makes every running older nvim's record indeterminate-deny its linked Claude, and old records lacking project_dir already fall into c-8's "never matched".
- Liveness = pid alive AND socket connect; rejected an rpcrequest asking the remote nvim "is your session running?" — it blocks on a busy/prompting nvim, the hook hits Claude's timeout, and a timed-out hook is a non-blocking error (fail-open).
- Session-running encoded as presence of `project_dir` in the record (t-6); rejected checking the vendored lockfile from the hook — couples the hook to vendored lock_dir/CLAUDE_CONFIG_DIR resolution, which differs between the hook env and the nvim env.
- "Most restrictive" = deny if any matched record's own decide() denies; rejected "pick the navigator record" — two navigators with different bash_allow would otherwise depend on scan order.
- Matched record with an unknown role → indeterminate deny (fail-closed); rejected treating it as c-8 "corrupt" — c-8 names unreadable/corrupt/no-project-dir, and a parseable record from a live, connectable session is evidence of a session.
- Scan/match raising → allow; raise after a match → deny. Rejected deny-on-any-error — with no evidence of a live session, c-4 says the unlinked Claude is unaffected.
- Claude dir = CLAUDE_PROJECT_DIR, then payload cwd, no process-cwd fallback; rejected adding vim.uv.cwd() — Claude Code always supplies one of the two, and a cwd fallback would make every existing test that spawns the hook from the repo root self-match.
- Stale linked env (CODRIVER_STATE_FILE to a dead pid) stays "allow, as today" per c-6's literal text; rejected falling through to the unlinked scan. Flag for the judge: this is a tension with no_opt_out (a hand-set CODRIVER_STATE_FILE=/nonexistent is a bypass) that the spec, not the plan, should resolve.
- Notify on detection regardless of role (driver included) and suppress per-call refused() for unlinked denies; rejected notifying only on refusal — c-3 is worded on detection, and per-call refused() would break "not one per tool call".
- Dedupe in the receiving nvim (in-memory, per instance); rejected hook-side dedupe files — the hook is a stateless process and a dedupe file is a new shared-write race between concurrent hook calls.
- t-5 covers no criterion but gates every wave-2 headless check; rejected folding it into t-7 — t-6's check needs it too, and a leaked real XDG_STATE_HOME/CLAUDE_PROJECT_DIR (tests run inside a codriver terminal) would make results depend on the developer's live editor.
- project_dir = global cwd getcwd(-1,-1), republished on DirChanged; rejected snapshotting cwd at :CodriverStart — c-1 says the nvim's working directory, which can move mid-session.
- Out of scope, noted not planned: NVIM_APPNAME divergence between nvim and the hook's stdpath("state"); a Claude launched in a subdirectory not loading the parent's .claude/settings.local.json (the hook never runs); case-insensitive path comparison on APFS.
