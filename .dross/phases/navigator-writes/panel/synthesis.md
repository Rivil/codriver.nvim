# navigator-writes — panel synthesis

Code claims checked against the tree before merging:

- **write_allow is lexical (risk). Confirmed.** `decision.lua:74` `path_write_allowed` runs `matches_allowed_prefix` on the raw `file_path`. `notes/../lua/x.lua` passes (`sub(1,6) == "notes/"`), and an absolute `/abs/root/notes/x` never matches `"notes"`. The existing specs at `hook_decision_spec.lua:182-224` pass only because they use relative paths.
- **The encoder corrupts empty arrays (risk). Confirmed, and wider than mvp/verification assume.** `encode_array` calls `encode_value(item, level + 1, {})`, which resets the type path inside every array element. So `hooks.PreToolUse.hooks` / `hooks.Stop.hooks` in `ARRAY_TYPE_PATHS` are dead keys: they can never match. Any nested empty `"hooks": []` under any event encodes as `{}`. Adding `hooks.UserPromptSubmit.hooks` (mvp) has the same dead-key problem.
- **Install counts are asserted in two places.** `session_spec.lua` asserts two installs per arm (lines 221, 239, 256, 298, 312, 485). `tests/nvim/hook_install_check.lua:78-81` also asserts exactly `[install, install, terminal.open]`. Only mvp lists hook_install_check. In risk/verification it would go red at the registration task.
- **README states something that will become false (verification). Confirmed.** `README.md:101-102` says "Omit it and nothing is writable while navigator". After this phase, `.dross/` and the memory dir are writable with write_allow omitted.
- **`harness.run_hook` hardcodes `scripts/codriver-hook.lua`** (`harness.lua:189`). It does not read the registered command. A test that proves the registered UserPromptSubmit command works has to read it back from settings.local.json, as risk t-7 does.
- **`bash.evaluate("git")` refuses** (`segmentRefusal`: `git nil is not a read-only git subcommand`), so verification's "never list bare `git`" contract is real.
- `decision.resolve_path`, `decide_unlinked`, `UNLINKED_NOTE`, `bash.effective_allowlist`, `dross_policy` `GROUP_ALLOW`/`GROUP_DENY`/`VERB_POLICY`, and the probe/`connectable`/`pid_alive`/`realpath` locals in `scripts/codriver-hook.lua` all exist as cited.

## Scores

| Draft | Criteria coverage | Test-contract specificity | Granularity | Wave correctness |
|---|---|---|---|---|
| risk | 10/10. c-5 and c-10 are proved in both directions, both pure and cross-process, and c-9 on real disk after arm(). **But it narrows locked `memory_dir_source`** (the `projects`-parent shape check). | Very high. Every contract names today's failing behaviour ("the lexical match in today's path_write_allowed allows it"), exit-code-2 erasure, mode-000 state dir. | Good: 3–4 files per task. One defect: `write_scope.allows` requires `decision.resolve_path` while `decision.decide` requires `write_scope`, which is a circular require. Misses `hook_install_check.lua`. | Correct. t-4→t-3 is justified, since both edit `codriver-hook.lua`. t-7 correctly waits on t-2/t-4/t-6. |
| mvp | Nominally 10/10, but there are three gaps. c-5's "every allowed location is listed" direction is structural only, never tested. The c-9 encoder fix relies on a dead key, so nested `hooks: []` still corrupts. Rendering "any non-driver role" as navigator lists locations that `decide()` refuses for an indeterminate role (breaks c-5/c-10). Unlinked multi-navigator listing is unspecified. | Good, concrete paths and assertions, but there is no completeness sweep and no exit-code contract for the prompt hook. | t-2 is 5 files (self-justified). Otherwise tight. It is the only draft that catches `hook_install_check.lua`. | Correct and minimal: 3 waves, every edge needed. |
| verification | 10/10, with a per-criterion proving-test table. Shared fixture corpus gives a true bijection for c-5. The non-derivable-slug c-8 test proves "no re-derivation" rather than guessing the slug rule. | Highest. Bijection over one corpus, sha256-identity on denied targets, missing `memory/` dir, bare-`git` trap, backticked spans that make every claim mechanically replayable. | Mostly good. t-7 (README + spec only) is a <10-min doc task that should merge. t-6 bundles entrypoint and cross-process parity. Misses `hook_install_check.lua`. Encoder contract only covers the top-level `[]`. | Two defects. t-6 depends on t-3 (registration) without needing it, because `run_prompt_hook` spawns the script directly. t-7 has no `depends` line yet sits in wave 3. |

**Skeleton: verification.** Five of the seven merged tasks keep its task boundaries:
- write roots in `decision.lua`
- the separate allowlist-export task
- registration
- the pure prompt builder
- extraction bundled with transcript wiring

Its contract style (shared fixture corpus, backticked spans replayed through the real evaluators) is the strongest proof of c-5/c-10. Risk supplies the late-graph shape: a separate wave-4 parity task on the *registered* command that also absorbs README. Risk also supplies the generalised encoder fix. Mvp supplies the missing `hook_install_check.lua`.

## Merged plan

```
Phase navigator-writes — 7 tasks across 4 waves

Wave 1
  t-1  Resolve write targets for memory dir and write_allow            [verification+mvp+risk]
       files:    lua/codriver/hook/decision.lua,
                 tests/codriver/hook_decision_spec.lua
       covers:   c-1, c-2, c-3, c-8
       depends:  —
       desc:     - Add M.memory_dir(transcript_path). It returns <dirname(transcript_path)>/memory,
                   taken verbatim, or nil when the path is nil, empty or relative (fail closed).
                 - Add M.writable_roots(session, ctx), returning {path, excludes?, label}:
                   - <root>/.dross/ with gate/ and local.toml excluded
                   - the memory dir
                   - each write_allow entry resolved against ctx.project_root
                 - decide()'s write branch resolves the target once through resolve_path and
                   segment-matches it against writable_roots. It is the only allowance source.
                   path_write_allowed's raw-string match goes away.
                 - The memory root is resolve_path(dirname(transcript_path)) .. "/memory". If
                   <parent>/memory itself realpaths elsewhere, the allowance is withheld
                   (see Disagreement 6).
                 - The spec defines a shared fixture corpus table plus a fake realpath map that
                   t-4 imports:
                   repo file, .dross/gate/x, .dross/local.toml, .dross/plan.toml, memory/x,
                   memory/../x.jsonl, other-slug/memory/x, ~/.claude/settings.json, notes/x,
                   notes/../lua/x, notes/link/x, notes-leak/x, memoryx/y
       contract: - Write, Edit, MultiEdit and NotebookEdit (notebook_path) to
                   <dirname(transcript_path)>/memory/x.md all allow. If the NotebookEdit path
                   field isn't routed, the NotebookEdit case fails.
                 - The same memory write with transcript_path nil, "" or "rel/x.jsonl" denies.
                   If memory_dir stops failing closed, these fail.
                 - These deny: memory/../<uuid>.jsonl (transcript), another slug's memory/x.md,
                   .../-a-b/memoryx/y (segment boundary), M/../../settings.json,
                   ~/.claude/settings.json, memory/link/x where link -> repo (fake realpath),
                   and a memory dir that is itself a symlink out of its parent (c-2).
                 - write_allow {"notes"}: notes/../lua/x.lua denies. Today's lexical match
                   allows it, so this fails on unchanged code.
                 - write_allow {"notes"}: notes/link/x (link -> /elsewhere) and a dangling
                   symlink under notes/ deny. notes-leak/x still denies.
                 - write_allow {"notes"}: absolute <root>/notes/todo.md allows. Today's raw match
                   never matches absolute paths, so this fails on unchanged code.
                 - memory_dir("/c/projects/-Users-a-my.proj_x y-ž/abc.jsonl") ==
                   "/c/projects/-Users-a-my.proj_x y-ž/memory" byte-for-byte. The same holds for
                   a parent containing "%", "é" and "日本". Any gsub/match without plain=true
                   fails this (c-8, pure).
                 - Bijection over the corpus:
                   - A probe under each writable_roots entry (minus excludes) allows.
                   - Every corpus path decide() allows lies under some returned root.
                   - A second allowance path added to decide() outside writable_roots fails this.
                 - .dross/gate/ and .dross/local.toml (any case) still deny through the new branch.
                 - With write_allow nil, <root>/notes/x denies exactly as before.
                 - The existing relative-path write_allow specs (lines ~182-224) are converted to
                   pass ctx.project_root, not deleted.
       precond:  - List directory NAMES only (never contents) under ~/.claude/projects/ and one
                   slug dir, to confirm the <config>/projects/<slug>/<session>.jsonl + memory/
                   layout.
                 - Confirm whether subagent PreToolUse payloads carry a nested transcript_path
                   (…/<session>/subagents/a.jsonl). If they do, stop and raise Disagreement 5 with
                   the human before writing code.

  t-2  Export enumerable Bash and dross allowlists                     [verification+risk]
       files:    lua/codriver/hook/bash.lua, lua/codriver/hook/dross_policy.lua,
                 tests/codriver/hook_bash_spec.lua
       covers:   c-10
       depends:  —
       desc:     - dross_policy.allowed_calls() is built from GROUP_ALLOW + VERB_POLICY.allow.
                 - bash.runnable_examples(test_command, bash_allow) returns each allowed head,
                   one `git <sub>` per allowed subcommand, and the exact test_command. Heads that
                   evaluate() would split (e.g. "a;b") are filtered out.
                 - bash.forbidden_options(head) exposes HEAD_FORBIDDEN_OPTIONS for caveat
                   rendering.
                 - Policy is unchanged. Only enumeration is added.
       contract: - Every `dross <group>` / `dross <group> <verb>` from allowed_calls() passes
                   dross_policy.evaluate and bash.evaluate. An allowed_calls() entry the policy
                   refuses fails this.
                 - allowed_calls() contains no GROUP_DENY group and no deny verb. In particular
                   "dross execute", "dross gate", "dross trust", "dross task status",
                   "dross changes record" and "dross env set" never appear.
                 - runnable_examples never contains bare "git" (evaluate("git") refuses).
                 - runnable_examples contains one "git <sub>" per allowed subcommand, and each
                   passes bash.evaluate.
                 - bash_allow heads {"jq", "a;b"}: "jq" is listed and "a;b" isn't.
                 - forbidden_options(head) deep-equals HEAD_FORBIDDEN_OPTIONS[head]. After the
                   refactor, `find . -exec rm {} \;` is still refused.

  t-3  Register UserPromptSubmit hook without clobbering user hooks   [risk+verification+mvp]
       files:    lua/codriver/hook/claude_settings.lua, lua/codriver/session.lua,
                 tests/codriver/hook_claude_settings_spec.lua, tests/codriver/session_spec.lua,
                 tests/nvim/hook_install_check.lua
       covers:   c-9
       depends:  —
       desc:     - Add the marker "codriver%-prompt%-hook%.lua" to HOOK_MARKERS.
                 - Replace the enumerated ARRAY_TYPE_PATHS hook entries with a rule:
                   hooks.<AnyEvent> and hooks.<AnyEvent>[i].hooks always encode as arrays. This
                   needs encode_array to stop resetting the type path to {} for array items, so
                   the nested key can match at all.
                 - arm() gains a third install() of scripts/codriver-prompt-hook.lua under
                   "UserPromptSubmit".
                 - Note: until t-6 lands, the registered script doesn't exist on this branch.
                   Don't dogfood arm() between t-3 and t-6.
       contract: - merge+encode of {"hooks":{"UserPromptSubmit":[],"SessionStart":[{"hooks":[]}]}}
                   round-trips both as []. Today both become {}, so this fails on unchanged code
                   and on an ARRAY_TYPE_PATHS-only fix.
                 - A user UserPromptSubmit entry ("~/bin/my-prompt.sh") and foreign
                   PreToolUse/Stop/PostToolUse entries are kept deep-equal and in order. Exactly
                   one codriver UserPromptSubmit entry is appended. A second merge still leaves
                   exactly one.
                 - A stale codriver-prompt-hook.lua entry from a different plugin root is
                   replaced, not duplicated. A user command that merely contains "codriver"
                   ("codriver-notes.sh") is kept.
                 - Merging UserPromptSubmit leaves hooks.PreToolUse, hooks.Stop and
                   permissions.allow byte-identical after encode.
                 - session_spec: each ensure_server() makes three installs. The third has
                   hook_event "UserPromptSubmit" and a command matching
                   "^nvim %-%-clean %-l .*/scripts/codriver%-prompt%-hook%.lua$". The existing
                   two-install assertions (lines ~221, 239, 256, 298, 312, 485) are updated to
                   three, not deleted.
                 - hook_install_check: real :CodriverStart records three installs before
                   terminal.open, and settings.local.json has exactly one UserPromptSubmit entry.
                   Its current exactly-two assertion at lines 78-81 goes red otherwise.
       precond:  Read tests/nvim/hook_settings_check.lua and the session_spec fake (lines
                 ~100-240) before changing install() call counts.

Wave 2
  t-4  Share live-session resolution; pass transcript to decide       [verification+risk+mvp]
       files:    lua/codriver/hook/live.lua (new), scripts/codriver-hook.lua,
                 tests/nvim/enforcement_memory_check.lua (new)
       covers:   c-1, c-2, c-3, c-8
       depends:  t-1
       desc:     - Move connectable / pid_alive / realpath, the linked probe, the unlinked match
                   and the ctx builder (project_root, cwd, transcript_path) out of
                   codriver-hook.lua into live.resolve(env, payload), which returns
                   { kind = "linked"|"unlinked"|"none", sessions, ctx }.
                 - codriver-hook.lua calls it. Its fail-closed pcall wrapper stays in the script,
                   and its fail-open/fail-closed behaviour is unchanged.
                 - ctx.transcript_path reaches decide and decide_unlinked for every session.
       contract: - Real hook subprocess, real sandbox dirs: Write to
                   <dirname(transcript_path)>/memory/MEMORY.md prints nothing (allowed) for all
                   four write tools, including before memory/ exists.
                 - The same payload without transcript_path prints a deny. If ctx wiring drops
                   transcript_path, the allow cases fail. If it fails open, this case fails.
                 - Each of these prints a deny document and leaves the target sha256-identical:
                   a real symlink memory/out -> sandbox repo, memory/../x.jsonl, a second slug's
                   memory/, and $CLAUDE_CONFIG_DIR/settings.json.
                 - write_allow {"notes"} with a real notes/link -> outside dir denies
                   notes/link/x.lua and <project>/notes/../lua/x.lua.
                 - c-8 encoding:
                   - Project at "my.proj_ñ dir", CLAUDE_CONFIG_DIR containing a space.
                   - A transcript under the non-derivable slug "zz-unrelated" gets its memory/
                     allowed.
                   - The memory/ of the slug a cwd-based derivation would produce is denied.
                   - Re-deriving the slug fails this.
                 - Unlinked path (no CODRIVER_STATE_FILE, live navigator record for the
                   project): the memory write allows, and the other-slug write denies with
                   UNLINKED_NOTE in the reason.
                 - Driver role still allows a write to lua/x.lua.
                 - A record whose pid is alive but whose address refuses a connection still
                   resolves unlinked, not linked.
                 - A state dir with mode 000 resolves "none". The hook exits 0 with no output, as
                   today.
                 - enforcement_liveness_check, enforcement_write_check, enforcement_bash_check,
                   unlinked_guard_check and unlinked_e2e_check stay green with no edits to those
                   files. If the extraction changes resolution, one of these fails.
       precond:  - Run `mise run test` and read the output before the extraction. Every
                   enforcement_* and unlinked_* check must be green first.
                 - Confirm in the Claude Code hooks reference that PreToolUse payloads carry
                   transcript_path.

  t-5  Build navigator/driver prompt context purely                   [verification+risk+mvp]
       files:    lua/codriver/hook/prompt_context.lua (new),
                 tests/codriver/hook_prompt_context_spec.lua (new)
       covers:   c-4, c-5, c-10
       depends:  t-1, t-2
       desc:     - build(resolution, ctx) -> string|nil. Every path and command is a backticked
                   span.
                 - Write locations come from decision.writable_roots.
                 - Shell comes from bash.runnable_examples, forbidden_options caveats and
                   dross_policy.allowed_calls.
                 - Unlinked: candidates come from the union of matched sessions. Each one is kept
                   only if decision.decide_unlinked allows it, so nested write_allow and differing
                   test_commands intersect without set algebra. UNLINKED_NOTE is appended.
                 - Driver follows driver_context: role name plus "no write restrictions", no list.
       contract: - nil / kind "none" returns nil (c-7 at the pure layer).
                 - Driver contains "driver" and "no write restrictions", and contains no ".dross",
                   no memory path, no write_allow entry and no command list.
                 - Navigator text names "navigator".
                 - Every backticked path in its Writes section, joined with /probe.md, makes
                   decision.decide allow.
                 - The listed exclusions (.dross/gate/, .dross/local.toml) are named and deny.
                 - For every t-1 corpus path decide allows, some listed location covers it.
                   A root allowed but not rendered fails this; so does one rendered but denied.
                 - Every backticked command passes bash.evaluate(cmd, test_command, bash_allow),
                   and test_command appears verbatim.
                 - No span equals "git", "dross execute", "dross gate" or "dross task status".
                 - With ctx.transcript_path nil, the memory dir is neither listed nor allowed.
                 - Paths containing spaces, "é" or "日本" render verbatim.
                 - role "banana" / nil does not raise, says the role could not be determined and
                   every tool call is refused, and lists nothing.
                 - Unlinked {nav A{notes}, nav B{notes/sub, docs}, driver C}:
                   - Names "navigator" and lists notes/sub, but not notes or docs.
                   - Every listed path/command is allowed by decide_unlinked.
                   - Contains UNLINKED_NOTE / ":CodriverStart".
                 - Unlinked navigators with different test_commands list no test command.

Wave 3
  t-6  Add UserPromptSubmit entrypoint script                          [risk+verification+mvp]
       files:    scripts/codriver-prompt-hook.lua (new), tests/nvim/harness.lua,
                 tests/nvim/prompt_hook_check.lua (new), tests/nvim/prompt_role_flip_check.lua (new)
       covers:   c-4, c-6, c-7
       depends:  t-4, t-5
       desc:     - `nvim --clean -l` script: read the payload, call live.resolve, then
                   prompt_context.build.
                 - Emit exactly one {hookSpecificOutput:{hookEventName:"UserPromptSubmit",
                   additionalContext}} or nothing.
                 - Always exit 0, fail open. Never notify_unlinked from here.
                 - harness gains run_prompt_hook(payload, env).
       contract: - Linked navigator: stdout decodes as one JSON doc with hookEventName
                   "UserPromptSubmit" and additionalContext naming "navigator", exit 0.
                 - A driver record gives the driver text.
                 - c-7 cases each print "" and exit 0:
                   - no record, no CODRIVER_STATE_FILE, no matching scan entry
                   - a dead-pid record
                   - unparsable stdin
                 - These also exit 0, never 2 (exit 2 would erase the user's prompt), and stdout
                   never contains "\"decision\"" or "block": a mode-000 state dir, and build()
                   raising via a corrupt record.
                 - Unlinked (no CODRIVER_STATE_FILE, live matching navigator record): navigator
                   context plus the :CodriverStart note.
                 - prompt_role_flip_check, real setup() in-process:
                   - :CodriverHandover → the next run_prompt_hook names "driver".
                   - :CodriverTakeback → the next names "navigator".
                   - No re-setup or restart between runs. Any role caching fails this (c-6).
       precond:  Confirm the UserPromptSubmit contract and stdin fields in the hooks reference:
                 additionalContext on exit 0, exit 2 blocks and erases the prompt, non-JSON stdout
                 is injected raw.

Wave 4
  t-7  Prove prompt and tool hook agree end-to-end; document           [risk+verification+mvp]
       files:    tests/nvim/navigator_parity_check.lua (new), README.md, tests/codriver/readme_spec.lua
       covers:   c-3, c-5, c-8, c-9, c-10
       depends:  t-3, t-4, t-6
       desc:     - Headless: arm() a project whose path contains ".", "_", " " and "é日本", with a
                   pre-existing user UserPromptSubmit hook.
                 - Run the REGISTERED prompt command read back from settings.local.json (not
                   harness.run_prompt_hook's hardcoded path).
                 - Replay every backticked span through harness.run_hook.
                 - README documents memory-dir writes, resolved write_allow, and the per-prompt
                   role context.
       contract: - The UserPromptSubmit command read back after arm() names a script path that
                   exists, and running it yields navigator context. A wrong registered path/name
                   fails here, not in production.
                 - The user's own UserPromptSubmit entry is still present after arm() (c-9 on
                   real disk).
                 - Every listed write location: run_hook Write <loc>/parity-probe.md prints
                   nothing (c-5).
                 - Every listed command: run_hook Bash prints nothing (c-10).
                 - Listing/enforcement drift between the two processes fails here.
                 - In the special-char project with transcript_path
                   <sandbox>/claude/projects/<slug>/s1.jsonl:
                   - The memory write and .dross/plan.md write allow.
                   - The context lists that exact memory path (c-8).
                 - readme_spec fails unless README:
                   - names Claude's memory directory as navigator-writable
                   - states write_allow matches the resolved target, naming `..` and symlinks
                   - states every prompt in a live session carries the current role
                 - readme_spec also fails if README still says "nothing is writable while
                   navigator" (README.md:101-102).
       precond:  Run t-4's and t-6's checks green singly first and read their output. A parity
                 failure must mean drift, not a broken prerequisite.
```

**Coverage**

| Criterion | Tasks |
|---|---|
| c-1 | t-1, t-4 |
| c-2 | t-1, t-4 |
| c-3 | t-1, t-4, t-7 |
| c-4 | t-5, t-6 |
| c-5 | t-5 (pure bijection), t-7 (cross-process) |
| c-6 | t-6 |
| c-7 | t-5, t-6 |
| c-8 | t-1 (verbatim), t-4 (non-derivable slug), t-7 (special-char e2e) |
| c-9 | t-3, t-7 |
| c-10 | t-2, t-5, t-7 |

| Decision | Tasks |
|---|---|
| unlinked_prompt_context (locked) | t-5, t-6 |
| memory_dir_source (locked) | t-1, t-4; not narrowed (see D5) |
| driver_context | t-5 |

## Disagreements

1. **Prompt-hook entrypoint: separate script, or a branch inside codriver-hook.lua.**
   - **What each draft says:** mvp branches on `hook_event_name` inside the existing script. That reuses the probe and HOOK_MARKERS and needs no new marker. Risk and verification add `scripts/codriver-prompt-hook.lua`.
   - **Default:** separate script.
   - **Why it matters:** The two hooks have opposite failure polarity. PreToolUse fails closed (deny); the prompt hook must never block or exit 2. One script mixes the two pcall contracts, so a fail-closed path firing on a prompt payload could block the user's prompt. The separate script costs a new marker (t-3), a shared resolution module (t-4) and a wave-1→wave-3 window in which arm() registers a script that doesn't exist yet.

2. **Where session-resolution extraction lands.**
   - **What each draft says:** Risk makes it its own wave-1 task (t-3, `sessions.lua`). The wiring task then depends on it, and the existing checks are a pure-refactor regression net. Verification bundles extraction with transcript wiring and the new memory e2e check (t-5, `live.lua`). Mvp needs no extraction (follows from D1).
   - **Default:** bundled (verification).
   - **Why it matters:** Both versions edit `codriver-hook.lua`, so risk's split still serialises them, and bundling saves a task without lengthening the graph. The cost is that a red enforcement_* check after t-4 could come from either the refactor or the behaviour change. Risk's "baseline green first" precondition is grafted to limit that. If the human wants refactor-only commits, re-split per risk.

3. **Write-scope logic: new `write_scope.lua`, or inside `decision.lua`.**
   - **What each draft says:** Risk adds a pure `write_scope` module. Mvp and verification add `writable_roots`/`write_locations` to `decision.lua`.
   - **Default:** `decision.lua`.
   - **Why it matters:** Risk's module calls `decision.resolve_path` while `decision.decide` calls `write_scope.allows`, which is a circular require. It needs a lazy require or moving `resolve_path`. `decision.lua` already owns `resolve_path` and `dross_write`.

4. **Scope of the settings-encoder fix.**
   - **What each draft says:** Risk generalises: every `hooks.<Event>` and its nested `.hooks` always encode as arrays. Mvp adds `hooks.UserPromptSubmit(.hooks)` to ARRAY_TYPE_PATHS. Verification only asserts the top-level `UserPromptSubmit: []`.
   - **Default:** generalise (risk).
   - **Why it matters:** Verified in the source: `encode_array` resets the type path to `{}` for each item, so the nested `.hooks` keys are already dead. Mvp's fix leaves a user's `SessionStart: [{"hooks": []}]` rewritten as `{}` on every arm(), which violates c-9's "every non-codriver hook intact".

5. **`memory_dir` shape check. This narrows a locked decision.**
   - **What each draft says:** Risk returns nil unless the transcript's parent's parent is named `projects`. Its aim is to stop a nested subagent transcript_path (`…/<session>/subagents/a.jsonl`) from opening an arbitrary dir under ~/.claude. Mvp and verification take `<parent>/memory` as locked.
   - **Default:** excluded. `memory_dir_source` is locked as "`<parent dir of payload.transcript_path>/memory`", and the shape check adds a condition to it. Risk's precondition is kept: t-1 confirms whether subagent payloads carry a nested transcript_path, and if so stops for a human ruling.
   - **Why it matters:** If subagent payloads are nested and the check stays out, subagent memory writes land in `…/subagents/memory`. That is a non-memory path under ~/.claude, which c-2 forbids. Either the human amends the locked decision to allow the narrowing, or that hole is accepted and deferred.

6. **A `memory/` dir that is itself a symlink.**
   - **What each draft says:** Verification withholds the allowance when `<parent>/memory` realpaths elsewhere: the root is lexical after resolving the parent. Risk's `roots()` returns "resolved" roots, so it would follow `memory -> repo` and grant repo writes. Mvp is silent.
   - **Default:** verification (withhold).
   - **Why it matters:** Following the link lets a planted `memory -> <repo>` make the whole repo navigator-writable (c-2). Withholding also denies anyone who has hand-relocated memory/ by symlink, which is consistent with the deferred `autoMemoryDirectory` item.

7. **Unlinked multi-session listing semantics.**
   - **What each draft says:** Mvp renders the single most-restrictive role. Its handling of two navigators with different write_allow is unspecified, so in effect one session's list. Risk takes the intersection across navigator sessions. Verification filters union candidates through `decide_unlinked`.
   - **Default:** verification's filter, which matches risk's intersection by construction.
   - **Why it matters:** `decide_unlinked` denies if any session denies, so a single-session listing can present a root another matched session refuses (breaks c-5 under the locked `unlinked_prompt_context`).

8. **Rendering an indeterminate role.**
   - **What each draft says:** Mvp renders "any non-driver role" as navigator. Risk and verification say the role could not be determined and every call is refused, and list nothing.
   - **Default:** risk/verification.
   - **Why it matters:** `decide()` denies everything when the role isn't navigator/driver (`INDETERMINATE_REASON`), so mvp's context would list locations and commands the hook refuses (breaks c-5/c-10).

9. **Allowlist enumeration as its own task.**
   - **What each draft says:** Verification adds wave-1 t-2 (`bash.runnable_examples`, `forbidden_options`, `dross_policy.allowed_calls`). Risk and mvp fold a `dross_policy` export into the render task and enumerate from `effective_allowlist` directly.
   - **Default:** separate task (verification).
   - **Why it matters:** Folding it in makes the render task 5 files across two modules' policy surfaces. Separating it pins the bare-`git` and deny-verb traps in the module that owns them, and the separate task runs in parallel in wave 1.

10. **Cross-process parity and README placement.**
    - **What each draft says:** Risk has a wave-4 parity task that runs the registered command after arm() and also carries README. Verification puts parity inside the entrypoint task and README in a standalone two-file task with no `depends`. Mvp has no README task and no cross-process parity.
    - **Default:** risk's shape.
    - **Why it matters:** Only a test that reads the command back from settings.local.json catches a wrong registered path. `harness.run_hook` hardcodes its script, so verification's in-task parity can't. README must change because `README.md:101-102` becomes false. Folding it here removes verification's <10-min doc task. The cost is one extra wave.

11. **Registration task size versus the 5-file split rule.**
    - **What each draft says:** Mvp includes `tests/nvim/hook_install_check.lua` (5 files) and argues for keeping it whole. Risk and verification omit it (4 files), but its exactly-two-installs assertion (lines 78-81) would go red at that task, so the omission is a bug, not a slimmer plan.
    - **Default:** one 5-file task. It is a single layer (settings + arm), and three of the files are forced assertion updates.
    - **Alternative:** split encoder+marker (claude_settings + spec) from arm (session + session_spec + hook_install_check). The arm half would then depend on the marker for re-arm idempotency, which adds a wave-2 edge.
