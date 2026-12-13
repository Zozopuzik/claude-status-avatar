---
name: qa-report
description: Write a QA report: verdict per acceptance criterion, bugs with steps, edge cases E1..En, evidence, what was not checked. Use after testing a feature or a fix.
---

# QA report

```
# QA: <feature or ticket>, <date>, <build / branch / commit>

Environment: <app, device or browser, OS, build mode, data set>
Suite: <command> → passed N, failed N, skipped N (failures already on base: …)

## Acceptance criteria
| # | criterion (verbatim) | verdict | evidence |
|---|---|---|---|
| 1.1 | … | met / partly met: … / not met | test name, screenshot, recording, DB read-back |

## Bugs
### B1. <area>: <symptom>
Steps: 1. … 2. …
Expected: …   Actual: …
Environment: …   Where to look (hypothesis): …   Severity: …

## Edge cases
| id | case | result |
|---|---|---|
| E1 | 320 px wide, no horizontal scroll | ok / bug B2 / not checked |

## Not checked
- … and why (no device, no access, out of scope)
```

Rules: no verdict without evidence; "not measured" beats a guess; never test on
production; label causes as hypotheses.
