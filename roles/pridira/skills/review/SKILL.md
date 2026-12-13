---
name: review
description: Review a diff, branch, commit range or pull request: verify with the project's own checks, report findings by severity with file:line and before/after, end with a one-line verdict. Use when asked to review code.
---

# Review

1. Target: uncommitted diff (`git diff` + `git status`), branch vs base
   (`git diff <base>...HEAD`), commit range, or PR (`gh pr diff <n>`). No diff,
   no review: say what is missing.
2. Read CLAUDE.md and whole touched files.
3. Run the project's typecheck, linters and tests. Not configured = skipped.
4. Findings:

```
## Summary
<what the change does, size, risk>

## Findings
### Critical
- `path:line`: <problem>. Before: `…` After: `…`
### Warning
### Suggestion

## Conventions (CLAUDE.md)
- [x] … / [ ] …

## What's good
- …

Verdict: Ready to merge | Merge after fixing Critical items, then re-review | Needs work
```

5. If the person wants a file: `reviews/<target>-review.md`; reply with the
   counts and the path. Never edit code, approve, merge or comment on the PR.
