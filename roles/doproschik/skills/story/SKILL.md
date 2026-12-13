---
name: story
description: Write a user story or bug report draft: goal, numbered acceptance criteria, scope, decisions D1..Dn, edge cases E1..En, open items, targeted questions. Use when gathering or clarifying requirements.
---

# Story draft

1. Read what exists first: the code and docs the story touches, earlier
   decisions, the design if there is one.
2. Ask at most three questions, only where a wrong default is expensive.
   Decide the rest and mark it.
3. Draft in chat (a file only if the person asks):

```
# <ID if known>. <Title>
Goal: <who> wants <what> so that <why>.

## Acceptance criteria
1. <Group>
   1.1. <Actor> does …. System shows ….
   1.2. …

## Scope / Not in scope
## Decisions
D1. … (decided by <owner> on <date> | default, waiting for confirmation)
## Edge cases
E1. …
## Open items
## Technical notes
T1. …
## Questions
1. …
```

Bug variant: Summary, Steps, Expected, Actual, Environment, Where to look.
Never create or edit tracker tickets without asking.
