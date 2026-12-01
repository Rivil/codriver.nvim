# Panel draft — verification lens (contracts first)

Method: for every criterion I wrote the test that would prove it first, then
cut the smallest task that makes that test satisfiable. Tasks are shaped by
where their tests live: pure busted specs (no vim.*) for matching, selection
and the decision combine; headless `tests/nvim/*_check.lua` for anything about
real pids, real sockets, real symlinks and real RPC.

Record shape this plan assumes (owned by t-3, read by t-1/t-6):
`{ schema, pid, role, test_command, bash_allow, write_allow, review_on_save,
cwd, address, session }` — `cwd` = `vim.fn.getcwd()` at publish time,
`address` = the server address init.lua already computes, `session` = true only
while the `:CodriverStart` server is up.

```
Phase unlinked-session-guard — 7 tasks across 3 waves

Wave 1
  t-1  Add pure unlinked-session matcher and selector
       files:    lua/codriver/hook/unlinked.lua, tests/codriver/hook_unlinked_spec.lua
       covers:   c-4, c-7, c-8, c-9
       contract: contains("/code/app", "/code/app-old") is false while "/code/app/sub" and "/code/app" are true;
                 with an injected realpath mapping /tmp -> /private/tmp, nvim cwd "/tmp/x" matches project "/private/tmp/x"
                 (and the reverse); select() drops a record with cwd missing / "" / non-string, session ~= true,
                 pid_alive false, or connect() returning nil — a record must pass BOTH pid_alive and connect;
                 select() never calls connect() for a record whose cwd does not contain the project;
                 select({}, ...) and an unresolvable project dir both return an empty list

  t-2  Add decide_unlinked combine and unlinked reason
       files:    lua/codriver/hook/decision.lua, tests/codriver/hook_decision_spec.lua
       covers:   c-1, c-2, c-5, c-6
       contract: parity table — for Edit, Write, MultiEdit, NotebookEdit, Bash "rm x", Bash "git status",
                 Bash <test_command>, Read, an unknown tool, a .dross/ write and a write_allow path,
                 decide_unlinked(p, {rec}).permission == decide(p, rec).permission for both roles;
                 {driver, navigator} in either order denies Edit; two navigators whose bash_allow differ deny a
                 command only one allows (intersection, not first-match); every deny reason from decide_unlinked
                 contains decision.UNLINKED_NOTE ("not linked to the live codriver session" + ":CodriverStart")
                 AND the role reason ("Matched rule:" / "role could not be determined"); no reason from plain
                 decide() ever contains UNLINKED_NOTE; decide_unlinked(p, {}) allows

  t-3  Publish cwd, address, session flag; add scan
       files:    lua/codriver/hook/state.lua, lua/codriver/init.lua, tests/codriver/hook_state_spec.lua,
                 tests/nvim/hook_state_check.lua
       covers:   c-1, c-4, c-8
       contract: publish() round-trips cwd, address and session through read(); after set_session(true) a
                 later role republish (handover) still writes session = true — if publish drops the flag, the
                 unlinked guard silently disarms after the first :CodriverHandover and this fails; clear() resets
                 the flag so the next publish writes session ~= true; a DirChanged republishes with the new
                 getcwd(); scan() over a dir holding a corrupt file, a *.tmp, a schema-2 record and a record
                 whose pid ≠ filename pid returns none of them, while a valid record is returned with pid taken
                 from the filename

  t-4  Add per-session unlinked notification in Neovim
       files:    lua/codriver/hook/notify.lua, tests/codriver/hook_notify_spec.lua
       covers:   c-3
       contract: unlinked({session_id = "A"}) three times -> vim.notify called once, at WARN; still once
                 after the fake clock advances 60s (no time window, unlike refused()); session "B" -> second
                 call; message contains "not linked" and ":CodriverStart"; a non-string session_id or non-table
                 payload does not raise and notifies under one shared "unknown" key; _reset() clears the
                 seen set

Wave 2 (t-5 depends t-3; t-6 depends t-1, t-2, t-3, t-4)
  t-5  Flip session flag on server start/stop
       files:    lua/codriver/session.lua, tests/codriver/session_spec.lua
       covers:   c-4
       contract: ensure_server() that brings the server up calls hook_state.set_session(true) exactly once;
                 the already_running path also calls it (idempotent); a failed vendored start never calls it;
                 stop() still calls clear() and never set_session(true) — so a Neovim with codriver loaded but no
                 :CodriverStart never publishes session = true (liveness_means_session_running)

  t-6  Wire unlinked guard into hook entrypoint
       files:    scripts/codriver-hook.lua, tests/nvim/unlinked_guard_check.lua, tests/nvim/unlinked_notify_check.lua
       covers:   c-1, c-2, c-3, c-4, c-5, c-6, c-7, c-8, c-9
       contract: guard check, CODRIVER_STATE_FILE = "" and CLAUDE_PROJECT_DIR set explicitly, records
                 hand-written with a live `sleep` pid and this process's own serverstart() address:
                 (c-1) navigator record -> Edit and Bash "rm x" deny, Bash "git status" and Read allow; driver -> Edit allow;
                 (c-2) every deny stdout reason contains UNLINKED_NOTE; the script's mirrored fallback text
                 contains decision.UNLINKED_NOTE verbatim (source-text assertion, so the two cannot drift);
                 (c-4) empty state dir, a dead-pid record and a session=false record each -> stdout "" ;
                 (c-5) driver + navigator records -> Edit denied;
                 (c-6) CODRIVER_STATE_FILE -> driver record while a live matching navigator record exists -> Edit
                 allowed; -> navigator record -> reason lacks UNLINKED_NOTE;
                 (c-7) nvim cwd reached through a real symlink in the sandbox matches the real project path;
                 sibling "app-old" project -> allowed;
                 (c-8) corrupt / cwd-less / chmod-000 record with live pid + live address, each alone -> allowed;
                 (c-9) live pid + address that is a non-listening socket path -> allowed.
                 notify check (async hook runs, vim.notify spied): three unlinked calls with session_id "S1" ->
                 exactly one unlinked notification and zero refused() notifications; a call with "S2" -> two;
                 driver role still notifies once (detection, not denial); dead/cwd-less/session=false records ->
                 zero notifications; a linked call never produces an unlinked notification
       preconditions: before writing, grep tests/nvim/*_check.lua for every hook run with an empty or absent
                 CODRIVER_STATE_FILE and confirm each sets XDG_STATE_HOME to its sandbox and starts no session —
                 otherwise the new scan can see the developer's real records or the check's own live session and
                 flip a previously-allowed expectation to deny

Wave 3 (depends t-5, t-6)
  t-7  End-to-end guard against a real codriver session
       files:    tests/nvim/unlinked_e2e_check.lua
       covers:   c-1, c-4
       contract: real codriver.setup() + session.ensure_server() in a sandbox project dir, hook run with
                 CODRIVER_STATE_FILE = "" and CLAUDE_PROJECT_DIR = getcwd() -> Edit denied with UNLINKED_NOTE
                 (proves the fields the plugin really publishes are the fields the hook really reads);
                 role.set("driver") -> allowed; role.set("navigator") -> denied again (flag survived republish);
                 :cd to an unrelated dir (DirChanged) -> allowed; session.stop() -> allowed, stdout "";
                 setup() alone without ensure_server() -> allowed
       preconditions: t-5 and t-6 merged; session_lifecycle_check.lua passes (it is the template for bringing
                 a real server up headless)
```

## Coverage

| Criterion | Tasks |
|---|---|
| c-1 enforce under live Neovim's current role | t-2, t-3, t-6, t-7 |
| c-2 unlinked refusal names link + :CodriverStart | t-2, t-6 |
| c-3 one notification per session_id | t-4, t-6 |
| c-4 no live Neovim → unaffected | t-1, t-3, t-5, t-6, t-7 |
| c-5 most restrictive across matches | t-2, t-6 |
| c-6 linked Claude unchanged | t-2, t-6 |
| c-7 symlink resolution + segment boundary | t-1, t-6 |
| c-8 unreadable/corrupt/cwd-less never matched | t-1, t-3, t-6 |
| c-9 pid reuse — address must accept connection | t-1, t-6 |

9/9 criteria covered. Locked decisions: `unlinked_role` → t-2 parity table;
`liveness_means_session_running` → t-1 (session ~= true dropped), t-5, t-7
(setup alone allows); `no_opt_out` → t-6 (`CODRIVER_STATE_FILE = ""` is unlinked,
not a bypass; no config key added).

## Judgment calls

- c-5 "most restrictive": chose intersection (deny if any matched record's `decide()` denies) over picking the navigator record — two navigators with different bash_allow/write_allow have no single "most restrictive" record, and intersection needs no tie-break.
- Unlinked denies send only the deduped `unlinked()` notification, not the per-call `refused()` one — c-3 says one per session, "not one per tool call"; rejected sending both because refused() would reintroduce per-call chatter.
- Notification fires on detection, including driver-role allows — c-3 keys on "detected", not "refused"; rejected deny-only because a driver-role unlinked Claude is still something the human should know about.
- Liveness = record `session == true` AND pid alive AND address accepts a connection — rejected reading the vendored lockfile (it carries the auth token; secret material does not belong in the hook's read path).
- Session flag lives in state.lua module memory and is re-applied by every publish() — rejected computing it in init.lua's publish_role, because session.lua would then need a back-channel into init.lua and the handover republish is exactly where a dropped flag would fail open (t-3's key contract).
- Republish on DirChanged — c-1 says the Neovim's *current* working directory; rejected cwd-at-setup-only because a `:cd` away would otherwise keep restricting the old project.
- "Linked" = CODRIVER_STATE_FILE non-empty, decided exactly as today even when its probe is not live — c-6 is literal; residual hole flagged for the judge: a hand-forged non-empty CODRIVER_STATE_FILE still bypasses the guard. Closing it (fall through to the scan when the probe is not live) conflicts with c-6's "never overrides it", so I did not.
- Notification dedupe lives in the Neovim (notify.lua), not the hook — the hook is a fresh `nvim --clean -l` per call and has nowhere to remember session_ids.
- Matcher in a new pure module (unlinked.lua) and combine in decision.lua — split so t-1 and t-2 parallelise in wave 1 on disjoint files and both stay busted-testable with no vim.*.
- Separate wave-3 e2e task (t-7) rather than folding it into t-6 — t-6's checks hand-write records, so only a test against the real publisher proves the two sides agree on field names; folding it in would push all of t-6 to wave 3.
- t-4 kept as its own small task rather than merged — it is the only Neovim-receiver change, has its own spec file, and merging it into t-3 would push that task past 5 files.
- Known out-of-scope risk, not tasked: the hook scans `stdpath("state")` of a `--clean` nvim; a user running Neovim under NVIM_APPNAME publishes elsewhere and the unlinked guard silently fails open for them.
