# mvp draft — navigator-writes

```
Phase navigator-writes — 4 tasks across 3 waves

Wave 1
  t-1  Resolve navigator writes against memory dir
       files:    lua/codriver/hook/decision.lua
                 tests/codriver/hook_decision_spec.lua
                 scripts/codriver-hook.lua
                 tests/nvim/enforcement_write_check.lua
       covers:   c-1, c-2, c-3, c-8
       description:
                 Add pure decision.memory_dir(transcript_path) (`<parent of transcript_path>/memory`,
                 nil for a missing/relative path) and decision.write_locations(session, ctx) returning the
                 resolved allowed roots: <root>/.dross/ (gate/ + local.toml still excluded), ctx.memory_dir,
                 and each write_allow entry resolved against project_root. decide()'s write branch resolves
                 the target once and segment-matches it against write_locations — write_allow no longer
                 matches the raw string. Entrypoint puts memory_dir(payload.transcript_path) into ctx.
       contract: Write to <memdir>/feedback.md with ctx.memory_dir set is allowed; the same call with
                 ctx.memory_dir nil is denied (memory_dir_source fails closed)
                 Write to <memdir>/../other-project/memory/x.md, to <memdir>-evil/x.md, to
                 ~/.claude/settings.json and to <projects>/<slug>/<uuid>.jsonl is denied (c-2 boundary)
                 Write to <memdir>/link/x.md where link -> /tmp/out (injected realpath) is denied
                 Write to notes/../lua/x.lua with write_allow={"notes"} is denied; Write to notes/link/x.lua
                 where notes/link resolves to <root>/lua is denied; absolute <root>/notes/todo.md is allowed
                 (existing relative-path write_allow specs updated to pass a ctx with project_root)
                 memory_dir("/c/projects/-Users-a-my.proj_x y-ž/abc.jsonl") returns
                 "/c/projects/-Users-a-my.proj_x y-ž/memory" byte-for-byte (no slug re-derivation)
                 enforcement_write_check: real hook, live navigator record, payload.transcript_path under a
                 sandbox CLAUDE_CONFIG_DIR/projects/<slug with `.`, `_`, space, non-ASCII>/ — Write into
                 its memory/ emits no deny; Write into a sibling project's memory/ emits a deny
       depends:  —
       preconditions: confirm from Claude Code hook docs that PreToolUse payloads carry transcript_path
       status:   pending

  t-2  Register UserPromptSubmit hook on arm
       files:    lua/codriver/hook/claude_settings.lua
                 lua/codriver/session.lua
                 tests/codriver/hook_claude_settings_spec.lua
                 tests/codriver/session_spec.lua
                 tests/nvim/hook_install_check.lua
       covers:   c-9
       description:
                 arm() makes a third install() of hook_command() (the existing codriver-hook.lua) under
                 "UserPromptSubmit"; add hooks.UserPromptSubmit(.hooks) to ARRAY_TYPE_PATHS. Update the
                 install-count assertions in session_spec and hook_install_check.
       contract: merge() of a doc holding the user's own UserPromptSubmit entry, a PreToolUse user entry
                 and a Stop entry keeps all three verbatim and adds exactly one codriver UserPromptSubmit
                 entry; merging twice still yields exactly one codriver entry
                 encode() of an empty hooks.UserPromptSubmit renders `[]`, not `{}`
                 session_spec: ensure_server() makes 3 installs, the 3rd with hook_event "UserPromptSubmit"
                 and a command matching scripts/codriver-hook.lua
                 hook_install_check: after real :CodriverStart, settings.local.json has exactly one
                 UserPromptSubmit entry whose script path exists
       depends:  —
       preconditions: none (the script's UserPromptSubmit branch lands in t-4; both merge before ship)
       status:   pending

Wave 2 (depends t-1)
  t-3  Render role prompt context (pure)
       files:    lua/codriver/hook/prompt_context.lua (new)
                 tests/codriver/hook_prompt_context_spec.lua (new)
                 lua/codriver/hook/dross_policy.lua
       covers:   c-4, c-5, c-10
       description:
                 prompt_context.render(sessions, linked, ctx) -> string|nil. nil for no sessions. Driver:
                 names the role, says no write restrictions, no list (driver_context). Navigator (or any
                 non-driver role — most restrictive wins across several sessions): role name, write
                 locations from decision.write_locations, runnable shell from bash.effective_allowlist
                 (+ its forbidden-option/redirection caveats), test_command, and dross_policy.allowed_calls()
                 (new export built from GROUP_ALLOW + VERB_POLICY.allow). Unlinked appends UNLINKED_NOTE.
       contract: navigator render contains "navigator"; driver render contains "driver" and none of
                 ".dross/", the memdir, or write_allow entries
                 for every location render lists, decide(Write <location>/x) allows; <root>/.dross/gate/x and
                 <root>/.dross/local.toml are named as excluded and decide denies them; with ctx.memory_dir
                 nil the memdir is neither listed nor allowed (list and hook share write_locations)
                 every command form render presents — each `<head>`, each `git <sub>`, test_command, each
                 `dross <group>[ <verb>]` from allowed_calls() — returns allow from bash.evaluate
                 allowed_calls() contains no GROUP_DENY group and no VERB_POLICY deny verb
                 sessions {driver, navigator} renders navigator; unlinked=true render contains
                 decision.UNLINKED_NOTE and ":CodriverStart"; empty sessions returns nil
       depends:  t-1
       preconditions: t-1's write_locations signature landed and green
       status:   pending

Wave 3 (depends t-1, t-3)
  t-4  Answer UserPromptSubmit in hook entrypoint
       files:    scripts/codriver-hook.lua
                 tests/nvim/prompt_context_check.lua (new)
       covers:   c-4, c-6, c-7
       description:
                 After reading the payload, branch on hook_event_name == "UserPromptSubmit": sessions =
                 {probe} when linked, else unlinked.match(...); render via prompt_context; print one
                 hookSpecificOutput{hookEventName="UserPromptSubmit", additionalContext} JSON. Nothing
                 matched or any internal error -> print nothing, exit 0 (never a block/deny for a prompt).
       contract: prompt_context_check, real hook + real setup(): UserPromptSubmit under a live navigator
                 record yields additionalContext naming navigator; after :CodriverHandover the next run
                 names driver; after :CodriverTakeback it names navigator again (c-6)
                 no live record and no matching unlinked session: stdout is empty, exit 0 (c-7)
                 no CODRIVER_STATE_FILE, CLAUDE_PROJECT_DIR inside a live session's project_dir:
                 additionalContext names that session's role and contains the UNLINKED_NOTE text
                 a UserPromptSubmit payload never produces a permissionDecision "deny" document
       depends:  t-1, t-3
       preconditions: confirm UserPromptSubmit stdin fields (transcript_path, cwd, session_id) and the
                 additionalContext output shape from Claude Code hook docs before writing the emitter
       status:   pending
```

## Coverage

| Criterion | Tasks |
|---|---|
| c-1 memory-dir writes allowed while navigator | t-1 |
| c-2 escapes / other project / rest of ~/.claude denied | t-1 |
| c-3 write_allow matches resolved target only | t-1 |
| c-4 every prompt names current role | t-3 (render), t-4 (delivery) |
| c-5 navigator context lists exactly the allowed write locations | t-3 |
| c-6 context reflects role at submit time | t-4 |
| c-7 no live session -> no context | t-4 |
| c-8 memory dir is Claude's own, odd-character paths | t-1 |
| c-9 registration leaves non-codriver hooks intact | t-2 |
| c-10 context lists runnable shell commands, none refused | t-3 |

Locked decisions: unlinked_prompt_context -> t-3 (most-restrictive + note), t-4 (unlinked match path); memory_dir_source -> t-1; driver_context -> t-3.

## Judgment calls

- Reuse scripts/codriver-hook.lua for UserPromptSubmit (branch on hook_event_name) over a new codriver-prompt-hook.lua: reuses probe/connectable/pid_alive/realpath and the existing HOOK_MARKERS, no duplicated session-resolution code, no new marker.
- Shared decision.write_locations() feeds both decide() and the prompt render, rejecting a separately maintained list: makes c-5's two-way "listed == allowed" structural instead of a test-only promise.
- write_allow entries resolve against project_root and match the resolved target, rejecting raw-string matching: c-3 demands it, and the existing raw match never fired for Claude's absolute file_path anyway. Existing relative-path specs get a ctx rather than being deleted.
- c-10 "test command(s)" uses the single existing test_command field; the list-of-entries shape belongs to the later scoped-test-commands phase.
- Prompt-hook failure fails open (no output), rejecting the PreToolUse fail-closed pattern: blocking the user's prompt on a codriver bug is worse than a missing hint, and enforcement still sits in PreToolUse.
- c-9 registration kept as one 5-file task: three of the files are mechanical install-count test updates forced by the third install(); splitting would create a task with no criterion of its own.
- No README/ARCHITECTURE task: no criterion requires it and readme_spec does not assert on the memory dir or prompt context.
- t-3/t-4 kept split (pure vs entrypoint) rather than merged: merged would be 5 files across two layers, and t-3's busted spec gates c-5/c-10 before the process-boundary work starts.
