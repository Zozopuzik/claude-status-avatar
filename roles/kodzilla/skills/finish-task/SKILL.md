---
name: finish-task
description: Close a development task: run the project's checks, prepare the commit, write the hand-over summary. Use when a code change is about to be called done.
---

# Finish a task

1. Find the project's checks: CLAUDE.md first, then package scripts, Makefile,
   CI workflow. Run all of them that apply: typecheck, lint, unit tests, build,
   e2e when a covered flow changed. Write down each command and its result
   (counts, not adjectives).
2. If something fails, fix it or say plainly that it fails and why. Do not
   weaken a test to make it pass.
3. Look at your own diff (`git diff` and `git status`): no debug output, no
   unrelated changes, no secrets, no generated files that the project does not
   commit.
4. For a non-trivial change, ask Придира for a review with
   `mcp__overlay__ask_role` (role `pridira`), giving the branch or the diff
   range. Apply what you agree with; say what you did not apply and why.
5. Prepare the commit only if the person asked for one: explicit paths,
   Conventional Commit subject under 72 characters, body with the why and,
   for performance work, the numbers before and after.
6. Hand over in two or three lines: what changed, how it was checked, what was
   skipped or is still open. Then a ready PR title and description if the
   person will open one. Never push yourself.
