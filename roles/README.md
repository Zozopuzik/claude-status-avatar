# Roles

Each folder is one role. An overlay agent is a role plus a project: it runs in
the project folder with that project's CLAUDE.md, skills, hooks and settings,
and gets the role on top.

```
roles/<id>/
  role.json                 name, title, colour, instances, guardrails, skills it prefers
  ROLE.md                   the prompt, appended to Claude Code's system prompt
  .claude-plugin/plugin.json  makes the folder a plugin, so skills/ loads
  skills/<name>/SKILL.md    skills only this role gets (namespaced <id>:<name>)
```

`role.json` fields:

| field | meaning |
|---|---|
| `id` | lowercase latin, used in conversation ids and in `ask_role` |
| `name`, `title` | what the chat shows: "Придира", "ревьюер" |
| `color`, `symbol` | chip colour (`#RRGGBB`) and SF Symbol name |
| `order` | position in the role switcher |
| `maxInstances` | how many agents of this role can run side by side in one project |
| `worktreePerInstance` | instances 2 and up work in their own `git worktree` on branch `overlay/<id>-<n>` |
| `askable` | other roles may consult this one with `ask_role` (default true) |
| `skills` | installed skills that fit the role; named in the prompt, not installed |
| `guardrails.readOnly` | no file edits; Bash limited to reading commands |
| `guardrails.noCodeEdits` | no edits to the project; may write only where `allowWrite` says |
| `guardrails.allowWrite` | globs relative to the project, e.g. `reviews/**` |
| `guardrails.denyTools` | tools the role never gets |

Guardrails are enforced by the sidecar on every tool call (subagents
included), not only asked for in the prompt. See `sidecar/policy.mjs`.

To add a role privately (without changing the repository), put a folder with
the same layout into `~/Library/Application Support/ClaudeStatusAvatar/roles/`.
A folder there with the same `id` replaces the bundled role.
