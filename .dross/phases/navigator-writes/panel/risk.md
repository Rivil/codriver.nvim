# navigator-writes: risk-lens draft

Lens: the failure modes drive the graph, and each one has a single owner. Three risks found in the code today shaped the plan:

- **write_allow is matched lexically against the raw `file_path` (decision.lua `path_write_allowed`).** `notes/../lua/x.lua` passes today, which is exactly what c-3 forbids. Claude sends absolute paths, so `"notes"` never matches `/abs/project/notes/x.md`. In practice write_allow does nothing for real calls, and the existing spec only passes because it uses relative paths.
- **`claude_settings.encode` corrupts empty arrays under hook events it doesn't name.** I ran it against `{"hooks":{"UserPromptSubmit":[],"SessionStart":[{"hooks":[]}]}}` and it wrote `"UserPromptSubmit": {}` and `"hooks": {}`. Every `arm()` already does this to a user's settings file, and c-9 depends on fixing it.
- **The prompt hook and the tool hook could resolve the session differently.** For example, one could treat the session as linked and the other as unlinked, or one could cache the role. If that happens, the context names a role or allowlist that the PreToolUse hook doesn't enforce. So session discovery is extracted once and shared, and parity is tested across both processes.

```
Phase navigator-writes — 7 tasks across 4 waves

Wave 1
  t-1  Add resolved navigator write-scope module
       files:    lua/codriver/hook/write_scope.lua (new),
                 tests/codriver/hook_write_scope_spec.lua (new)
       covers:   c-1, c-2, c-3, c-8
       desc:     Pure module with three functions:
                 - memory_dir(transcript_path) returns <parent of transcript_path>/memory.
                   It returns nil (fail closed) when the path is nil, empty or relative,
                   or when the parent's parent isn't named `projects`.
                 - roots(session, ctx) returns the resolved .dross/ (gate/ and local.toml
                   excluded), the memory dir, and each write_allow entry resolved against
                   ctx.project_root.
                 - allows(path, session, ctx) resolves the target through
                   decision.resolve_path and does a segment-boundary match against those roots.
       contract: - write_allow {"notes"}: Write to "notes/../lua/x.lua" is denied (the lexical
                   match in today's path_write_allowed allows it).
                 - A fake realpath maps <root>/notes/link to /etc. Write to notes/link/passwd
                   is denied, and so is a dangling symlink under notes/.
                 - write_allow {"notes"} + absolute file_path "<root>/notes/todo.md" is allowed.
                   This catches the current raw-string match that never matches absolute paths.
                 - memory_dir("/h/.claude/projects/-a-b/s1.jsonl") == "/h/.claude/projects/-a-b/memory".
                   The same holds verbatim for a parent dir containing ".", "_", " ", "%", "-",
                   "é" and "日本". Any gsub/match on the path without plain=true fails this.
                 - memory_dir(nil / "" / "rel/x.jsonl" / "/h/.claude/projects/-a-b/s1/subagents/a.jsonl")
                   == nil. A nested transcript can't open some other dir under ~/.claude.
                 - With memory_dir M = ".../projects/-a-b/memory", these writes are all denied:
                   .../projects/-a-b-c/memory/x.md (sibling project), .../projects/-a-b/s1.jsonl
                   (transcript), M/../../settings.json, .../-a-b/memoryx/y (boundary), and
                   ~/.claude/settings.json.
                 - Writes under .dross/gate/ and .dross/local.toml (any case) are still denied
                   through allows().
       depends:  —
       precond:  - Before you fix the shape check, list the directory NAMES only (never file
                   contents) under ~/.claude/projects/ and one slug dir. This confirms the
                   <config>/projects/<slug>/<session>.jsonl + memory/ layout.
                 - Confirm whether subagent PreToolUse payloads carry a nested transcript_path.
                   If they do, record it as a known fail-closed gap (memory writes from subagents
                   are denied).
       status:   pending

  t-2  Register UserPromptSubmit hook without clobbering user hooks
       files:    lua/codriver/hook/claude_settings.lua, lua/codriver/session.lua,
                 tests/codriver/hook_claude_settings_spec.lua, tests/codriver/session_spec.lua
       covers:   c-9
       desc:     - Add a "codriver%-prompt%-hook%.lua" marker.
                 - Replace the enumerated ARRAY_TYPE_PATHS with a rule: hooks.<AnyEvent> and
                   hooks.<AnyEvent>[i].hooks always encode as arrays.
                 - arm() gains a third install() for scripts/codriver-prompt-hook.lua under
                   "UserPromptSubmit".
       contract: - merge+encode of {"hooks":{"UserPromptSubmit":[],"SessionStart":[{"hooks":[]}]}}
                   round-trips both as [] (today both become {}).
                 - A user UserPromptSubmit entry ("~/bin/my-prompt.sh") survives the merge,
                   unchanged and in order, next to exactly one codriver entry.
                 - A stale codriver-prompt-hook.lua entry from a different plugin root is
                   replaced, never duplicated. Arming twice still leaves exactly one.
                 - A user hook whose command merely contains "codriver" ("codriver-notes.sh")
                   is kept.
                 - Merging UserPromptSubmit leaves hooks.PreToolUse, hooks.Stop and
                   permissions.allow byte-identical after encode.
                 - session_spec: arm() records three installs, and the third has hook_event
                   "UserPromptSubmit" and a command matching
                   "^nvim %-%-clean %-l .*/scripts/codriver%-prompt%-hook%.lua$". The existing
                   two-install assertion is updated, not deleted.
       depends:  —
       precond:  Read tests/nvim/hook_settings_check.lua and the session_spec fake (lines
                 ~100-240) before changing install() call counts.
       status:   pending

  t-3  Extract shared live-session resolution from PreToolUse hook
       files:    lua/codriver/hook/sessions.lua (new), scripts/codriver-hook.lua,
                 tests/nvim/hook_sessions_check.lua (new)
       covers:   c-4, c-7
       desc:     - Move rpc_channel / connectable / pid_alive / realpath, the linked probe and
                   the unlinked match out of codriver-hook.lua into sessions.resolve(env, payload).
                 - It returns { kind = "linked"|"unlinked"|"none", sessions, ctx }.
                 - codriver-hook.lua calls it. Fail-open and fail-closed behaviour doesn't change.
       contract: - A record whose pid is alive but whose address refuses a connection resolves
                   to the unlinked guard, not linked. enforcement_liveness_check keeps passing
                   unmodified.
                 - CODRIVER_STATE_FILE unset with no matching record resolves kind "none".
                   CODRIVER_STATE_FILE pointing at a dead pid with a live matching record for
                   the project resolves "unlinked" with that session.
                 - A state dir that can't be scanned (mode 000) resolves "none", not an error.
                   The tool hook still exits 0 with no output, as today.
                 - unlinked_guard_check, unlinked_e2e_check, enforcement_write_check and
                   enforcement_bash_check still pass, with no edits to those files.
       depends:  —
       precond:  Run `mise run test` and read the output before the extraction. Every
                 enforcement_* and unlinked_* check must be green first. A red baseline makes
                 the regression net worthless.
       status:   pending

Wave 2 (t-4 depends t-1, t-3; t-5 depends t-1)
  t-4  Enforce resolved write scope in PreToolUse decision
       files:    lua/codriver/hook/decision.lua, scripts/codriver-hook.lua,
                 tests/codriver/hook_decision_spec.lua, tests/nvim/navigator_writes_check.lua (new)
       covers:   c-1, c-2, c-3
       desc:     - decide()'s write branch replaces path_write_allowed + dross_write with
                   write_scope.allows(path, session, ctx).
                 - The entrypoint puts payload.transcript_path into ctx, so decide_unlinked
                   gets it for every session.
                 - Existing write_allow specs move to absolute paths with ctx.project_root.
       contract: - Headless, via harness.run_hook: Write, Edit, MultiEdit and NotebookEdit
                   (notebook_path) to <sandbox>/claude/projects/<slug>/memory/feedback.md are
                   allowed while navigator when the payload carries transcript_path
                   <sandbox>/claude/projects/<slug>/s1.jsonl.
                 - Without transcript_path, the same memory write is denied.
                 - Headless: a real symlink <project>/notes/escape -> <sandbox>/outside makes
                   Write to notes/escape/x.md deny. A Write to <project>/notes/../lua/x.lua also
                   denies, with write_allow {"notes"}.
                 - Headless denies: <sandbox>/claude/settings.json,
                   <sandbox>/claude/projects/<slug>/s1.jsonl,
                   <sandbox>/claude/projects/<other-slug>/memory/x.md.
                 - The unlinked path (no CODRIVER_STATE_FILE, live navigator record for the
                   project) allows the memory write and denies the other-slug write. The deny
                   reason carries UNLINKED_NOTE.
                 - The driver role still allows a write to lua/x.lua. With write_allow nil,
                   a Write to <project>/notes/x denies exactly as before.
       depends:  t-1, t-3
       precond:  The hook_decision_spec write_allow cases (lines ~182-224) use relative paths
                 with no ctx. Converting them is in scope. Deleting them isn't.
       status:   pending

  t-5  Render role prompt context from enforcement sources
       files:    lua/codriver/hook/prompt_context.lua (new), lua/codriver/hook/dross_policy.lua,
                 tests/codriver/hook_prompt_context_spec.lua (new)
       covers:   c-4, c-5, c-7, c-10
       desc:     - A pure render(resolution, ctx) returns a string or nil.
                 - Write locations come from write_scope.roots(). Each one is kept only if
                   write_scope.allows(root.."/probe") holds.
                 - Shell commands come from bash.effective_allowlist and from a new
                   dross_policy.allowed() export. Each one is kept only if bash.evaluate
                   allows its rendered form.
                 - Unlinked: most restrictive role, plus UNLINKED_NOTE.
                 - Multiple navigator sessions: list the intersection.
       contract: - kind "none" returns nil (c-7).
                 - Driver: contains "driver" and "no write restrictions". It has no ".dross",
                   no memory path and no command list (locked driver_context).
                 - Navigator lists ".dross/", names gate/ and local.toml as excluded, and lists
                   the memory dir and each resolved write_allow entry. Every listed location
                   L gives write_scope.allows(L.."/probe.md") == true.
                 - Completeness sweep: for a fixed set of ~20 probe paths, every one that
                   allows() returns true for lies under some listed location. A root that
                   allows() grants but render omits fails this.
                 - bash_allow heads {"jq", "a;b"}: "jq" is listed and "a;b" isn't, because the
                   evaluator splits on ";".
                 - Every listed head h passes bash.evaluate(h.." x"), every git sub s passes
                   "git "..s, the test_command passes, and every dross_policy.allowed() pair
                   passes dross_policy.evaluate.
                 - "dross execute", "dross gate" and "dross task status" never appear as
                   runnable.
                 - Unlinked with [navigator{write_allow={"notes"}}, navigator{write_allow={"notes/sub"}}, driver]:
                   names navigator, lists <root>/notes/sub, never lists <root>/notes, and
                   contains decision.UNLINKED_NOTE / ":CodriverStart".
                 - Unlinked navigators with different test_commands list no test command.
                 - Role nil or "banana" (indeterminate) says every tool call is refused and
                   lists nothing.
                 - With ctx.transcript_path nil, the memory dir isn't listed. Paths with
                   spaces/"é"/"日本" render verbatim.
       depends:  t-1
       precond:  —
       status:   pending

Wave 3 (depends t-3, t-5)
  t-6  Add UserPromptSubmit entrypoint script
       files:    scripts/codriver-prompt-hook.lua (new), tests/nvim/harness.lua,
                 tests/nvim/prompt_hook_check.lua (new)
       covers:   c-4, c-6, c-7
       desc:     - `nvim --clean -l` script: read the payload, call sessions.resolve, then
                   prompt_context.render.
                 - Emit exactly one {hookSpecificOutput:{hookEventName:"UserPromptSubmit",
                   additionalContext}} or nothing, and always exit 0.
                 - harness gains run_prompt_hook(payload, env).
       contract: - Linked navigator: stdout decodes as one JSON doc with hookEventName
                   "UserPromptSubmit" and additionalContext containing "navigator", exit 0.
                 - c-6: in the same nvim run :CodriverHandover and then run_prompt_hook, and
                   the context says "driver". Run :CodriverTakeback, and the next run says
                   "navigator". Any caching of role fails this.
                 - c-7: with no record, no CODRIVER_STATE_FILE and no matching session,
                   stdout == "" and exit 0. A dead-pid record behaves the same.
                 - Garbage stdin, a state dir with mode 000, and render() raising (via a
                   corrupt record) all exit 0. Exit code is never 2 (2 would erase the user's
                   prompt). stdout never contains "\"decision\"".
                 - Unlinked Claude in the project of a live navigator session: context contains
                   UNLINKED_NOTE.
       depends:  t-3, t-5
       precond:  Before writing the output code, confirm Claude Code's UserPromptSubmit
                 contract in its hooks docs: JSON additionalContext on exit 0, exit 2 blocks
                 and erases the prompt, non-JSON stdout is injected as raw context.
       status:   pending

Wave 4 (depends t-2, t-4, t-6)
  t-7  Prove prompt and tool hook agree end-to-end
       files:    tests/nvim/navigator_parity_check.lua (new), README.md, tests/codriver/readme_spec.lua
       covers:   c-5, c-8, c-9, c-10
       desc:     - Headless: arm() a project whose path contains ".", "_", " " and "é日本", with
                   a pre-existing user UserPromptSubmit hook.
                 - Run the REGISTERED prompt command from settings.local.json, and read each
                   listed location/command from its context.
                 - Probe each one through harness.run_hook.
                 - README documents memory-dir writes, resolved write_allow, and the per-prompt
                   role context.
       contract: - The UserPromptSubmit command read back from settings.local.json after arm()
                   runs and yields navigator context. A wrong script path or name fails here,
                   not in production.
                 - The user's own UserPromptSubmit entry is still present after arm() (c-9 on
                   real disk).
                 - For every write location listed in the context, run_hook Write
                   <loc>/parity-probe.md is allowed. For every runnable command listed,
                   run_hook Bash with that command is allowed. A listing/enforcement drift fails
                   here (c-5, c-10).
                 - In the special-char project with transcript_path
                   <sandbox>/claude/projects/<claude-style slug>/s1.jsonl: the memory write and
                   the .dross/plan.md write are allowed, and the context lists that exact
                   memory path (c-8).
                 - readme_spec: README names "memory", states write_allow entries are
                   "resolved" against the project root (so ".." and symlinks can't escape),
                   and states every prompt carries the current role.
       depends:  t-2, t-4, t-6
       precond:  Run t-4's and t-6's checks green singly first, and read their output. A
                 parity failure must mean drift, not a broken prerequisite.
       status:   pending
```

## Coverage

| Criterion | Tasks |
|---|---|
| c-1 memory-dir writes allowed while navigator | t-1, t-4 |
| c-2 escapes / other project / ~/.claude denied | t-1, t-4 |
| c-3 write_allow matches resolved target only | t-1, t-4 |
| c-4 every prompt carries role context | t-3, t-5, t-6 |
| c-5 listing == hook-allowed set | t-5 (pure soundness + completeness), t-7 (cross-process) |
| c-6 role current at submit time | t-6 |
| c-7 no session → no context, passthrough | t-3, t-5, t-6 |
| c-8 memory dir correct for special-char paths | t-1 (pure, verbatim derivation), t-7 (end-to-end) |
| c-9 user hooks intact on registration | t-2 (merge/encode), t-7 (on-disk after arm) |
| c-10 runnable commands listed are allowed | t-5 (pure), t-7 (cross-process) |
| decision unlinked_prompt_context (locked) | t-5 (render + intersection), t-6 (entrypoint) |
| decision memory_dir_source (locked) | t-1 |
| decision driver_context | t-5 |

All 10 criteria are covered.

## Judgment calls

- **write_allow anchor.** Relative entries resolve against ctx.project_root, the same anchor as .dross/. I rejected session.project_dir because nested sessions would resolve "notes" differently, which breaks unlinked intersection and c-5 parity.
- **Fixing write_allow's absolute-path non-match.** It's fixed in this phase, by t-1 and t-4. Deferring it isn't possible: c-3's "resolved target" makes it unavoidable, and today's raw match both leaks via `..` and never matches what Claude actually sends.
- **Shape check on memory_dir.** The parent's parent must be named `projects`, or the result is nil. I rejected trusting any parent dir: a nested subagent transcript_path would otherwise open an arbitrary dir under ~/.claude, against c-2. The check only narrows the locked decision and still fails closed.
- **Listing by filtering through the real evaluators.** Each listed write root or command is first checked with write_scope.allows / bash.evaluate. I rejected rendering straight from config, because a config value the evaluator splits (e.g. head "a;b") would be listed but refused.
- **Unlinked multi-session listing.** It's the intersection across navigator sessions: a candidate root is kept only if every session allows it. I rejected "pick the most restrictive single session", because it can list a root another matched session denies. decide_unlinked denies if any session denies.
- **Shared sessions.resolve for both hooks.** One function serves both, with existing checks as the regression net. I rejected duplicating the probe/match logic in the prompt script, because divergence there is the exact failure c-5/c-6 describe.
- **Generalised array encoding.** Every hooks.<Event> and its nested .hooks always encode as arrays. I rejected just adding UserPromptSubmit to ARRAY_TYPE_PATHS, because the probe showed SessionStart's nested `hooks: []` also corrupts. c-9 says every non-codriver hook stays intact.
- **Prompt hook failure policy.** It fails open (no context) and always exits 0. I rejected the PreToolUse hook's fail-closed deny: the context is advisory, the tool hook still enforces, and exit 2 would erase the user's prompt.
- **No prompt-side unlinked notification.** I rejected also calling notify_unlinked from the prompt hook. The tool hook already notifies once per Claude session, and a second channel adds RPC latency to every prompt.
- **Keeping three separate install() calls in arm().** I rejected a single multi-event atomic write. It would narrow the lost-update window against Claude's own settings.local.json writes, but it reshapes install()'s contract for a race that already exists and that no criterion asks for.
- **Matcher on the UserPromptSubmit entry.** merge() keeps emitting matcher "*", consistent with the existing Stop entry that already works in production. I rejected special-casing it per event.
- **README in t-7, not split across t-4 and t-6.** One doc edit lands after the behaviour is proven, so readme_spec asserts against final semantics.
