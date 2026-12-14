// Roles: one folder each, in the repository's roles/ and (to add or override
// a role privately) in the support folder's roles/.
//
//   roles/<id>/role.json   name, title, colour, instances, guardrails, skills to prefer
//   roles/<id>/ROLE.md     the role's prompt, appended to Claude Code's system prompt
//   roles/<id>/skills/     skills only this role gets (the folder is a plugin:
//                          roles/<id>/.claude-plugin/plugin.json)
//
// An agent is a role plus the project: it runs in the project folder with the
// project's CLAUDE.md, skills, hooks and settings, and the role on top.

import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = fileURLToPath(new URL('.', import.meta.url));

export function supportDir(env = process.env) {
  return env.CSA_SUPPORT_DIR || join(homedir(), 'Library/Application Support/ClaudeStatusAvatar');
}

/** Folders roles are read from, later ones override earlier ones by id. */
export function roleDirs(env = process.env) {
  const dirs = [env.CSA_ROLES_DIR || join(here, '..', 'roles'), join(supportDir(env), 'roles')];
  return [...new Set(dirs)];
}

/** The plain Claude Code agent: no role prompt, no limits beyond the critical list. */
export const NO_ROLE = Object.freeze({
  id: 'none', name: 'Claude', title: 'без роли', color: '#D97757', symbol: 'sparkles', maxInstances: 1,
  worktreePerInstance: false, guardrails: {}, skills: [], prompt: '', dir: null, plugin: null, order: 0,
});

export function loadRole(dir) {
  const file = join(dir, 'role.json');
  if (!existsSync(file)) return null;
  const j = JSON.parse(readFileSync(file, 'utf8'));
  if (!j.id || !/^[a-z0-9-]+$/.test(j.id)) throw new Error(`${file}: id must be lowercase latin letters, digits, dashes`);
  if (j.id === 'none') throw new Error(`${file}: id "none" is reserved for the plain agent`);
  const promptFile = join(dir, 'ROLE.md');
  const prompt = existsSync(promptFile) ? readFileSync(promptFile, 'utf8').trim() : '';
  const plugin = existsSync(join(dir, '.claude-plugin/plugin.json')) && existsSync(join(dir, 'skills')) ? dir : null;
  return {
    id: j.id,
    name: j.name ?? j.id,
    title: j.title ?? '',
    color: j.color ?? '#64748B',
    symbol: j.symbol ?? 'person.fill',
    maxInstances: Math.max(1, Math.min(Math.floor(Number(j.maxInstances ?? 1)) || 1, 5)),
    worktreePerInstance: !!j.worktreePerInstance,
    guardrails: j.guardrails ?? {},
    skills: Array.isArray(j.skills) ? j.skills : [],
    askable: j.askable !== false,
    order: Number(j.order ?? 50),
    prompt,
    dir,
    plugin,
  };
}

/** Every role, by id, sorted for the switcher. Broken role folders are reported, not fatal. */
export function loadRoles(env = process.env, onError = () => {}) {
  const byId = new Map();
  for (const base of roleDirs(env)) {
    if (!existsSync(base)) continue;
    for (const name of readdirSync(base).sort()) {
      const dir = join(base, name);
      if (name.startsWith('.') || !statSync(dir).isDirectory()) continue;
      try {
        const role = loadRole(dir);
        if (role) byId.set(role.id, role);
      } catch (err) {
        onError(`${dir}: ${err.message}`);
      }
    }
  }
  return [...byId.values()].sort((a, b) => a.order - b.order || a.name.localeCompare(b.name));
}

/** A role by id or by name ("Придира", "pridira"), case-insensitive. */
export function findRole(roles, key) {
  const k = String(key ?? '').trim().toLowerCase();
  return roles.find((r) => r.id === k || r.name.toLowerCase() === k || r.title.toLowerCase() === k) ?? null;
}

/**
 * The text appended to Claude Code's system prompt for an agent: the role,
 * where it works, who it can ask.
 */
export function rolePrompt(role, { project, cwd, worktree, instance, others = [], depth = 0, chain = [] }) {
  const parts = [];
  if (role.prompt) parts.push(role.prompt);
  const where = [`Project folder: ${project}.`];
  if (worktree) {
    where.push(`You are ${role.name} #${instance}. You work in your own git worktree ${cwd} on branch ${worktree.branch}, ` +
      `so parallel agents of your role do not touch each other's files. The main checkout is ${project}; do not edit it. ` +
      `The worktree starts from the last commit: uncommitted changes in the main checkout are not here. ` +
      `Commit on your branch only when the user asks.`);
  } else if (instance > 1) {
    where.push(`You are ${role.name} #${instance}; another agent of your role may work in the same folder, so keep to the files of your task.`);
  }
  parts.push(where.join(' '));
  parts.push('Commits, pushes and anything that sends data off this Mac (requests with a body to outside hosts, copies to other ' +
    'machines, messages to people) wait for the person to click "Разрешить" in the overlay, and they may be away. Do not commit ' +
    'unless the task asks for a commit; leave the changes uncommitted and say what changed.');
  if (role.skills.length) {
    parts.push(`Skills that fit this role (use them when the task matches; they may be absent on this machine): ${role.skills.join(', ')}.`);
  }
  const askable = others.filter((r) => r.askable && r.id !== role.id && !chain.includes(r.id));
  if (depth < 1 && askable.length) {
    parts.push('Other roles you can consult with the mcp__overlay__ask_role tool (they answer in a separate context and see this project; ' +
      'ask only when their answer changes what you do; one question at a time, with the context they need): ' +
      askable.map((r) => `${r.id} (${r.name}, ${r.title})`).join('; ') + '.');
  } else if (depth >= 1) {
    parts.push(`You were consulted by ${chain.map((id) => others.find((r) => r.id === id)?.name ?? id).join(' → ')}. ` +
      'Answer the question directly and stop: the answer goes back to the agent that asked. You cannot consult other roles from here.');
  }
  return parts.join('\n\n');
}
