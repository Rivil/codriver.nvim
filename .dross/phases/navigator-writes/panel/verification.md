# navigator-writes — verification-lens draft

Lens: every criterion's ideal test was written first; each task is the smallest change that makes those tests satisfiable. Two structural choices come from that:
(a) the prompt context is **derived from the same functions the hook decides with**, and anything it lists is checked against the real evaluator, so c-5/c-10 hold by construction and can be tested mechanically (pull every backticked span out of the context and feed it back to `decision.decide` / `bash.evaluate`);
(b) every pure contract has a matching headless check through the real process boundary, using real symlinks and real directories in the harness sandbox.

```
Phase navigator-writes — 7 tasks across 3 waves

Wave 1
  t-1  Resolve write targets for memory and write_allow
       files:    lua/codriver/hook/decision.lua, tests/codriver/hook_decision_spec.lua
       covers:   c-1, c-2, c-3
       contract: decide(Write|Edit|MultiEdit|NotebookEdit, <dirname(transcript_path)>/memory/x.md) allows for all four tools;
                 memory/../<uuid>.jsonl, a memory/link -> repo symlink, another slug's memory/, ~/.claude/settings.json,
                 a nil or relative transcript_path, and a memory dir that is itself a symlink out of its parent each deny;
                 write_allow {"notes"} denies notes/../lua/x.lua and notes/link/x (link -> /elsewhere), allows the
                 absolute <root>/notes/x.md, and still denies notes-leak/x;
                 writable_roots(session, ctx) is the only source decide() uses: a probe under each returned root
                 (minus excludes) allows, and every path in the fixture corpus that decide allows lies under one of them

  t-2  Export enumerable Bash and dross allowlists
       files:    lua/codriver/hook/bash.lua, lua/codriver/hook/dross_policy.lua, tests/codriver/hook_bash_spec.lua
       covers:   c-10
       contract: each `dross <group>` / `dross <group> <verb>` from dross_policy.allowed_calls() makes evaluate() allow;
                 no GROUP_DENY group or deny-verb (gate, trust, execute, task status, changes record, env set…) appears;
                 bash.runnable_examples(test_command, bash_allow) never includes bare `git` (evaluate("git") refuses),
                 includes one `git <sub>` per allowed subcommand, and each one passes bash.evaluate;
                 bash.forbidden_options(head) returns the same refusal table as HEAD_FORBIDDEN_OPTIONS
                 (find -exec is still refused after the refactor)

  t-3  Register codriver's UserPromptSubmit hook
       files:    lua/codriver/hook/claude_settings.lua, lua/codriver/session.lua, tests/codriver/hook_claude_settings_spec.lua,
                 tests/codriver/session_spec.lua
       covers:   c-9
       contract: merge(doc with the user's own UserPromptSubmit entry + foreign PreToolUse/Stop/PostToolUse entries,
                 cmd, "UserPromptSubmit") keeps every non-codriver entry deep-equal and in order, appends exactly one
                 codriver entry, and a second merge still leaves exactly one (marker "codriver%-prompt%-hook%.lua" recognised);
                 encode() renders an empty hooks.UserPromptSubmit as [] not {};
                 arm() makes three installs per ensure_server() (PreToolUse, Stop, UserPromptSubmit → scripts/codriver-prompt-hook.lua)
       precondition: session_spec asserts exactly two installs per ensure_server() (around lines 221 and 256). Update those
                     asserts to three; do not delete them

Wave 2 (depends t-1, t-2)
  t-4  Build navigator/driver prompt context purely
       files:    lua/codriver/hook/prompt_context.lua (new), tests/codriver/hook_prompt_context_spec.lua (new)
       covers:   c-4, c-5, c-10
       contract: build(navigator session, ctx) names "navigator"; every backticked path in its Writes section, joined with
                 /probe.md, makes decision.decide allow, every listed exclusion (.dross/gate/, .dross/local.toml) denies, and
                 for each path in the t-1 fixture corpus that decide allows, some listed location covers it (bijection);
                 every backticked command in its Shell section passes bash.evaluate(cmd, test_command, bash_allow), and
                 test_command appears verbatim;
                 build(driver session) names "driver", says codriver places no write restrictions, and has no Writes list;
                 build(nil / not live) returns nil;
                 build(role="banana") does not raise and says the role could not be determined;
                 build_unlinked({nav A{notes}, nav B{notes/sub, docs}, driver C}) lists notes/sub but not notes or docs,
                 every listed path/command is allowed by decision.decide_unlinked, the text names "navigator", and the
                 text contains the :CodriverStart not-linked note

Wave 2 (depends t-1)
  t-5  Share live-session resolution; pass transcript to decide
       files:    lua/codriver/hook/live.lua (new), scripts/codriver-hook.lua, tests/nvim/enforcement_memory_check.lua (new)
       covers:   c-1, c-2, c-3, c-8
       contract: real hook subprocess, real sandbox dirs: Write to <dirname(transcript_path)>/memory/MEMORY.md prints
                 nothing (allowed) for all four write tools, including before memory/ exists;
                 a real symlink memory/out -> sandbox repo, memory/../x.jsonl, a second slug's memory/, and
                 $CLAUDE_CONFIG_DIR/settings.json each print a deny document and leave the target sha256-identical;
                 write_allow {"notes"} with a real notes/link -> outside dir denies notes/link/x.lua and notes/../lua/x.lua;
                 encoding: with the project at "my.proj_ñ dir" and CLAUDE_CONFIG_DIR containing a space, a transcript under
                 a slug that is deliberately not codriver-derivable ("zz-unrelated") still gets its memory/ allowed, and the
                 memory/ of the slug a cwd-based derivation would produce is denied (proves no re-derivation)
       precondition: Claude Code's PreToolUse payload carries transcript_path (common hook input). Confirm this in the
                     hooks reference before wiring ctx.transcript_path. Existing enforcement_*/unlinked_* checks must
                     stay green after the live.lua extraction; run them before adding the new check

Wave 3 (depends t-3, t-4, t-5)
  t-6  Add prompt hook entrypoint and end-to-end checks
       files:    scripts/codriver-prompt-hook.lua (new), tests/nvim/harness.lua, tests/nvim/prompt_hook_check.lua (new),
                 tests/nvim/prompt_role_flip_check.lua (new)
       covers:   c-4, c-5, c-6, c-7, c-10
       contract: harness.run_prompt_hook against a linked navigator record prints one JSON doc with
                 hookSpecificOutput.hookEventName == "UserPromptSubmit" and additionalContext naming "navigator";
                 a driver record gives the driver text; no record, a dead CODRIVER_STATE_FILE with no matching scan
                 entry, or an unparsable stdin each print "" and exit 0 (c-7), and no output ever carries decision "block";
                 parity (c-5/c-10): every backticked path from that context, with /probe.md added, run through the
                 PreToolUse hook prints nothing, and every backticked command run as Bash through it prints nothing;
                 unlinked: no CODRIVER_STATE_FILE + a live matching navigator record gives navigator context + the
                 :CodriverStart note;
                 role flip (c-6): real setup() in-process, :CodriverHandover → the next run_prompt_hook names "driver",
                 :CodriverTakeback → the next names "navigator", with no re-setup and no restart in between
       precondition: Confirm the UserPromptSubmit output contract in the hooks reference: exit 0 with
                     hookSpecificOutput.additionalContext adds context, and exit 2 blocks the prompt. The script must
                     never exit 2 or emit decision "block"

  t-7  Document memory writes and prompt context
       files:    README.md, tests/codriver/readme_spec.lua
       covers:   c-3, c-5
       contract: readme_spec fails unless README states that write_allow matches the resolved target (naming `..`
                 and symlinks), that Claude's memory directory for this project is navigator-writable, and that every
                 prompt in a live session carries role context;
                 it also fails if README still says "nothing is writable while navigator" when write_allow is omitted
                 (false since .dross/ and memory/ are writable)
```

### Task notes (for the judge)

- **t-1** turns `path_write_allowed` from a lexical match into a resolved one. It resolves each entry against `ctx.project_root` and the target against `ctx.cwd`/`project_root` through `resolve_path`, then compares on the segment boundary. It adds `memory_write`: root = `resolve_path(dirname(ctx.transcript_path))` + `/memory`. When `realpath(<parent>/memory)` exists and differs from that lexical root, the allowance is withheld. It also adds `M.writable_roots(session, ctx) -> { {path, excludes?, label}… }`, and `decide` routes every write allowance through it. The spec defines a shared fixture corpus as a table (repo files, .dross/gate/x, .dross/local.toml, .dross/plan.toml, memory/x, ../x.jsonl, other-slug/memory/x, ~/.claude/settings.json, notes/x, notes/../lua/x, notes/link/x, notes-leak/x) with a fake `realpath` map. t-4 imports the corpus, so both bijection directions are tested against the same paths.
- **t-2** only exposes existing data. `dross_policy.allowed_calls()` comes from GROUP_ALLOW plus VERB_POLICY.allow. `bash.runnable_examples()` gives the allowed heads, each git subcommand as `git <sub>`, and the exact test_command. `bash.forbidden_options()` supplies the caveats rendered next to `find`/`rg`/`git`. The policy itself does not change.
- **t-4** builds the unlinked "most restrictive" context by filtering. It takes the candidate spans from the union of the matched sessions and keeps a span only if `decide_unlinked` allows it. Nested intersections like notes vs notes/sub fall out without set algebra, and "listed ⇒ allowed" holds by construction.
- **t-5** moves `connectable`, `pid_alive`, `realpath`, the probe-or-unlinked-match flow and the ctx builder (`project_root`, `cwd`, `transcript_path`) out of `scripts/codriver-hook.lua` into `lua/codriver/hook/live.lua`. The prompt hook then resolves the same session set the PreToolUse hook does. The PreToolUse fail-closed wrapper stays in the script.

## Coverage

| Criterion | Tasks | Proving test(s) |
|---|---|---|
| c-1 | t-1, t-5 | hook_decision_spec (4 tools × memory/x), enforcement_memory_check (real subprocess, missing memory/) |
| c-2 | t-1, t-5 | hook_decision_spec escape table; enforcement_memory_check with real symlink + sha256 identity |
| c-3 | t-1, t-5, t-7 | hook_decision_spec notes/../ + notes/link; enforcement_memory_check real symlink; readme_spec |
| c-4 | t-4, t-6 | hook_prompt_context_spec role naming; prompt_hook_check navigator/driver JSON |
| c-5 | t-4, t-6, t-7 | bijection spec over the t-1 corpus; prompt_hook_check listed-path → PreToolUse parity |
| c-6 | t-6 | prompt_role_flip_check (:CodriverHandover / :CodriverTakeback in-process) |
| c-7 | t-6 | prompt_hook_check: no record, dead record, bad stdin → "" + exit 0, never "block" |
| c-8 | t-5 | enforcement_memory_check encoding case (non-derivable slug allowed, derived slug denied, space/ñ/./_ paths) |
| c-9 | t-3 | hook_claude_settings_spec user UserPromptSubmit preserved + idempotent; session_spec three installs |
| c-10 | t-2, t-4, t-6 | allowed_calls/runnable_examples each evaluate allow; backticked-command extraction spec; e2e Bash parity |
| locked: unlinked_prompt_context | t-4, t-6 | build_unlinked intersection + note; prompt_hook_check unlinked case |
| locked: memory_dir_source | t-1, t-5 | nil/relative transcript denies; non-derivable slug allowed |
| decision: driver_context | t-4 | driver build has no Writes list, states no restrictions |

All 10 criteria covered.

## Judgment calls

- **Context derived from the decision core, not hand-written.** I rejected a static template listing the locations. A template drifts from the hook silently, and the c-5/c-10 bijection could then only be checked by reading it.
- **The context uses backticked spans for every path and command.** I rejected compact prose like "dross groups: a, b, c" because extracting spans is what lets a test feed each claim back to the evaluator. The cost is a longer context.
- **The unlinked intersection is computed by filtering candidates through `decide_unlinked`.** I rejected explicit set intersection of write_allow and bash_allow across sessions, which is harder to get right for nested prefixes and differing test_commands.
- **A separate `scripts/codriver-prompt-hook.lua`.** I rejected dispatching on hook_event_name inside codriver-hook.lua because the two have opposite failure polarity: PreToolUse fails closed (deny), while the prompt hook must never block (no exit 2, no "block"). One script would mix the two pcall contracts.
- **Shared session resolution goes in `hook/live.lua`.** I rejected copying connectable/pid_alive/match into the new script. A copy could resolve a different session set than PreToolUse, and then the context would describe a role the hook isn't enforcing.
- **A memory dir that is itself a symlink out of its parent gets no allowance.** I rejected following it. If `memory -> repo root`, the navigator could write the whole repo, and memory_dir_source already says a mismatch fails closed. The `autoMemoryDirectory` relocation is deferred anyway.
- **write_allow entries resolve against Claude's project_root.** I rejected the Neovim record's `project_dir`, for consistency with the .dross/ rule. This also fixes the latent bug where absolute Write paths never matched a relative entry.
- **The prompt hook fails open (no context) on internal error.** I rejected emitting a deny-ish context, because UserPromptSubmit output can only add context or block, and blocking a prompt over a codriver bug is worse. The t-4 spec makes the builder total over malformed sessions instead, so c-4 doesn't hinge on the fallback.
- **README/readme_spec is its own task (t-7).** Folding it into t-6 would have pushed that task to 6 files. I kept it because README's "nothing is writable while navigator" line becomes false.
- **The c-8 test uses a deliberately non-derivable slug.** I rejected recomputing Claude's slug rule in the test. That would only prove codriver matches the test's guess at the rule. The non-derivable slug proves the stronger property the locked decision promises: the path is taken from transcript_path, never re-derived.
