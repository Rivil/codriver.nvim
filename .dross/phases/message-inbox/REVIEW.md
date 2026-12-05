# Plan Review — message-inbox

Reviewed: 2026-12-04
Plan: 13 tasks across 4 waves

## BLOCKING
(none)

## FLAG
- [granularity/contract gap] t-1 can break c-12's send-order guarantee. The lock is `.<final>.lock` on the full final name, and the "name is free" check also uses the full final name. A message and a draft sent in the same second therefore never contend, and both get `-0001` (`…-0001.md` and `…-0001.draft.md`). `.draft.md` sorts before `.md` (`d` < `m`), so a message sent first followed by a draft in the same second comes back from pending() in reverse order. Every c-12 contract line uses either all-normal writes or name() on pairs given up front, so nothing catches this. A related problem: stale `.X-NNNN.md.lock` files from crashed writers are skipped but never removed, so they pile up in the folder.
  Suggestion: reserve the `<stamp>-<seq>` stem regardless of suffix. Add a t-1 contract line: "write(msg) then write(draft) in one fake second -> `-0001.md`, `-0002.draft.md`, pending() in that order".
- [test contract / cross-task] The t-9 BACKGROUND fragment is only required to contain the word `background`, and t-8 explicitly refuses `<cmd> &`. A Claude that reads "run it in the background" as a trailing `&` gets denied by the hook. t-12's cross-check validates only the bare command string, so it stays green while this fails.
  Suggestion: have t-9's text say to use the Bash tool's background option and not append `&`. Add a t-9 contract line asserting the text never shows the command with `&`.
- [test contract] t-9's draft path (show, delete, wait, never act, no reply) never says to re-arm the watch. The re-arm instruction and its ordering test cover only non-draft messages. If Claude follows the draft instructions literally, the watch is dead after the first draft. Later messages then surface only through the c-7 prompt line on the user's next prompt, and the c-5/c-6 loop breaks.
  Suggestion: state that the watch is re-armed after a draft too, and add a contract line that fails if the draft flow omits REARM.
- [antipattern: cross-feature gap] For c-2, t-6 sends review-on-save prompts into the inbox, but no task checks that the review still renders. scripts/codriver-review-hook.lua (the Stop hook) parses REVIEW lines from the last text-bearing assistant message. Under t-9's flow (answer, write the reply, rm, re-arm the watch), any closing text from Claude ("re-armed the watch") becomes that last message, and the review annotations are silently dropped. Separately, the same review answer is written as a reply file, so it also appears in the :CodriverReplies buffer with a notification. That may be intended, but nothing in the plan says so.
  Suggestion: decide whether inbox-delivered reviews must still render. If yes, add a t-9 instruction and test (for example, answer last, or no trailing narration). If not, record it as deferred so it is not lost.
- [test contract] t-11 says ":CodriverStart starts replies.start()". init.lua has two callers of start_session(): the :CodriverStart command and the `auto_start` path at setup. Wiring this into start_command instead of start_session leaves auto-started sessions with no reply poller, no winbar count and no reply ingestion. No t-11 contract line starts a session through auto_start.
  Suggestion: name start_session as the hook point, or add an auto_start case to inbox_lifecycle_check.
- [test contract] t-3's `no_claude_send` line tests `listening=false`, which status.describe renders as "no session". `no_claude_send` is about a session that is up with no Claude connected (`listening=true, connected=false`, rendered as "waiting for Claude"), and that state has no inbox-count contract line.
  Suggestion: change the case to `listening=true, connected=false, inbox_pending=2`, expecting "waiting for Claude" plus the count. Keep the listening=false case only if there is a real path that shows a count with no session.
- [test contract] t-2's ensure_file writes "atomically (temp + rename)". Renaming onto a symlinked .gitignore (common in dotfile-managed repos) replaces the link with a regular file, and the rename drops the original file mode. The content stays intact, so c-9's "existing lines intact" still passes, but the user's file is no longer the same file.
  Suggestion: add a contract line for a symlinked .gitignore (write through to the target, or refuse with a reason), or append in place.
- [wave order] t-13 (README) is in wave 2 and depends only on t-1. It documents the session-start instructions (t-9, wave 3), :CodriverReplies and the reply buffer (t-11, wave 3), and the status and winbar display (t-11). readme_spec checks only for keywords, so prose written before those tasks can drift from what ships without failing anything.
  Suggestion: move t-13 to wave 4 (it has no dependents), or add t-9 and t-11 to its depends_on.

## NOTE
- [strengths] The test contracts name the wrong implementation each test exists to kill: "a check-then-rename without the O_EXCL lock fails this", "a count cached at send time fails", and "a numeric/alpha sort mismatch fails". This is well above the usual bar.
- [strengths] t-10 ("with decide stubbed to deny either, that line disappears") and t-12 (every instruction in the emitted session text gets `allow` from decision.decide) tie what Claude is told to what the hook enforces. That closes the usual drift between prompt text and enforcement.
- [strengths] r-02 is encoded as a real precondition (`git diff --quiet -- lua/codriver/vendor`) on t-6 and t-11, not stated in prose. The shared-inbox risk with multiple Neovims was recorded as a deferred item instead of being quietly absorbed into a task.
- [coverage] All 16 criteria are covered: c-1 t-6, c-2 t-6, c-3 t-5/t-8/t-10, c-4 t-5/t-8, c-5 t-4/t-8/t-12, c-6 t-9/t-12, c-7 t-10, c-8 t-3/t-11, c-9 t-2/t-6, c-10 t-13, c-11 t-1/t-4/t-10/t-11, c-12 t-1, c-13 t-6, c-14 t-1/t-6/t-9, c-15 t-1/t-5/t-8/t-9/t-12, c-16 t-7/t-11. No task contradicts a locked decision. No two tasks in the same wave share a file.
- [interim state] t-5 (wave 2) adds a root of kind `inbox`, but prompt_context.describe() treats unknown kinds as `write_allow entry <label>`. Until t-10 (wave 4) lands, the navigator context mislabels the inbox. This is harmless because t-10's contract fixes and asserts it. Expect it if you dogfood between waves.
- [tooling] The plan commit (5f7e1e1) added a stray top-level key, `new = [".draft.md", …, "codriver-session-notes.sh"]`, to line 1 of spec.toml. It holds fixture names from the test contracts. The same artefact appears in the navigator-writes and unlinked-session-guard specs, so it looks like recurring dross plan-time behaviour, not an author error. It is not a plan defect.

## Summary
The plan is sound and can proceed. Coverage, locked decisions, rules and wave ordering hold. The eight flags are gaps in the instructions Claude is given and in the edge-case contracts: draft/message seq ordering, `&` versus the background option, no re-arm after a draft, and review rendering through the inbox. Each is cheap to close before execution.
