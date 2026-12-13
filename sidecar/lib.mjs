// Pure helpers for the sidecar: no I/O, no SDK, so they can be tested alone.

import { existsSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { isAbsolute, join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';

/** Skills every overlay agent gets on top of the user's own (overlay-plugin/). */
export const OVERLAY_PLUGIN = join(fileURLToPath(new URL('.', import.meta.url)), 'overlay-plugin');

/** Permission modes the chat offers. `auto` is the default: see policy.mjs. */
export const MODES = ['auto', 'default', 'acceptEdits', 'plan'];

function supportDir(env = process.env) {
  return env.CSA_SUPPORT_DIR || join(homedir(), 'Library/Application Support/ClaudeStatusAvatar');
}

function hasSkills(dir) {
  const skills = join(dir, 'skills');
  return existsSync(join(dir, '.claude-plugin/plugin.json')) && existsSync(skills) &&
    readdirSync(skills).some((n) => existsSync(join(skills, n, 'SKILL.md')));
}

/**
 * Plugins an agent gets: the overlay's own (repository), the person's private
 * one (support folder `overlay-plugin/`, never in the repository), and the
 * role's folder when it has skills of its own.
 */
export function pluginsFor(role, env = process.env) {
  const dirs = [OVERLAY_PLUGIN, join(supportDir(env), 'overlay-plugin'), role?.plugin].filter(Boolean);
  return [...new Set(dirs)].filter(hasSkills).map((path) => ({ type: 'local', path }));
}

/**
 * Agent options for a folder, the same for the chat and for checks: like
 * `claude` started there (user, project and local settings: the user's
 * skills, plugins and hooks, the project's CLAUDE.md, skills and settings),
 * plus the overlay's plugins, in `auto` mode (critical actions still come to
 * the person, see policy.mjs).
 */
export function agentOptions(cwd, extra = {}) {
  return {
    cwd,
    settingSources: ['user', 'project', 'local'],
    systemPrompt: { type: 'preset', preset: 'claude_code' },
    // Set explicitly: left out, the SDK may start in a mode a project's
    // settings ask for.
    permissionMode: 'auto',
    plugins: pluginsFor(null),
    ...extra,
  };
}

/** A past session's messages as the chat shows them: what the person wrote and what the agent answered. */
export function sessionMessagesToChat(messages = []) {
  const out = [];
  for (const m of messages ?? []) {
    if (m?.parent_tool_use_id) continue;
    const c = m?.message?.content;
    const texts = typeof c === 'string' ? [c] : Array.isArray(c) ? c.filter((b) => b?.type === 'text').map((b) => String(b.text ?? '')) : [];
    const images = Array.isArray(c) ? c.filter((b) => b?.type === 'image').length : 0;
    let text = texts.join('\n\n').trim();
    if (m.type === 'user') {
      if (!text && !images) continue; // tool results
      if (/^<(command-|local-command|system-reminder|task-notification|bash-)/.test(text) || /^Caveat:/.test(text)) continue;
      if (images) text = (text ? text + '\n' : '') + `🖼 ×${images}`;
      out.push({ role: 'user', text });
    } else if (m.type === 'assistant' && text) {
      const last = out[out.length - 1];
      if (last?.role === 'agent') last.text += '\n\n' + text;
      else out.push({ role: 'agent', text });
    }
  }
  return out.slice(-80);
}

/** An async iterable fed by push(): the prompt stream of one conversation. */
export class AsyncQueue {
  #items = [];
  #waiters = [];
  #closed = false;

  push(value) {
    if (this.#closed) return false;
    const waiter = this.#waiters.shift();
    if (waiter) waiter({ value, done: false });
    else this.#items.push(value);
    return true;
  }

  close() {
    this.#closed = true;
    for (const w of this.#waiters.splice(0)) w({ value: undefined, done: true });
  }

  get closed() {
    return this.#closed;
  }

  [Symbol.asyncIterator]() {
    return {
      next: () => {
        if (this.#items.length) return Promise.resolve({ value: this.#items.shift(), done: false });
        if (this.#closed) return Promise.resolve({ value: undefined, done: true });
        return new Promise((resolve) => this.#waiters.push(resolve));
      },
      return: () => {
        this.close();
        return Promise.resolve({ value: undefined, done: true });
      },
    };
  }
}

/** One line, cut at `max` characters with an ellipsis. */
export function oneLine(text, max = 80) {
  const s = String(text ?? '').replace(/\s+/g, ' ').trim();
  return s.length > max ? s.slice(0, max - 1) + '…' : s;
}

/** A path as short as it can be: relative to the project, else with `~`. */
export function shortPath(path, cwd) {
  if (!path) return '';
  const p = String(path);
  if (cwd && isAbsolute(p)) {
    const rel = relative(cwd, p);
    if (rel && !rel.startsWith('..') && !isAbsolute(rel)) return rel;
  }
  const home = homedir();
  return p === home ? '~' : p.startsWith(home + '/') ? '~' + p.slice(home.length) : p;
}

function host(url) {
  try {
    return new URL(url).host;
  } catch {
    return oneLine(url, 40);
  }
}

/** "What the agent is doing now", in a few Russian words, from a tool call. */
export function describeActivity(tool, input = {}, cwd) {
  const i = input ?? {};
  switch (tool) {
    case 'Read':
      return `читает ${shortPath(i.file_path, cwd)}`;
    case 'Write':
      return `пишет ${shortPath(i.file_path, cwd)}`;
    case 'Edit':
    case 'MultiEdit':
      return `правит ${shortPath(i.file_path, cwd)}`;
    case 'NotebookEdit':
      return `правит ${shortPath(i.notebook_path, cwd)}`;
    case 'Bash':
      return `запускает: ${oneLine(i.description || i.command, 60)}`;
    case 'Grep':
      return `ищет «${oneLine(i.pattern, 40)}»`;
    case 'Glob':
      return `ищет файлы ${oneLine(i.pattern, 40)}`;
    case 'WebFetch':
      return `открывает ${host(i.url)}`;
    case 'WebSearch':
      return `ищет в сети «${oneLine(i.query, 40)}»`;
    case 'Task':
    case 'Agent':
      return `субагент: ${oneLine(i.description || i.subagent_type, 50)}`;
    case 'TodoWrite':
      return 'обновляет список задач';
    case 'Skill':
      return `скилл ${oneLine(i.skill || i.name || i.command, 40)}`;
    case 'AskUserQuestion':
      return 'задаёт вопрос';
    case 'ExitPlanMode':
      return 'предлагает план';
    default: {
      const m = /^mcp__(.+?)__(.+)$/.exec(tool ?? '');
      if (m) return `${m[2]} (${m[1]})`;
      return String(tool ?? 'работает');
    }
  }
}

/** The part of a tool call a person needs to decide on it. */
export function permissionDetail(tool, input = {}, cwd) {
  const i = input ?? {};
  switch (tool) {
    case 'Bash':
      return String(i.command ?? '');
    case 'Read':
    case 'Write':
    case 'Edit':
    case 'MultiEdit':
      return shortPath(i.file_path, cwd);
    case 'NotebookEdit':
      return shortPath(i.notebook_path, cwd);
    case 'WebFetch':
      return String(i.url ?? '');
    case 'WebSearch':
      return String(i.query ?? '');
    default: {
      let s;
      try {
        s = JSON.stringify(i);
      } catch {
        s = String(i);
      }
      return s.length > 400 ? s.slice(0, 399) + '…' : s;
    }
  }
}

/** AskUserQuestion's input, reduced to what the overlay draws. */
export function questionsFrom(input) {
  const qs = Array.isArray(input?.questions) ? input.questions : [];
  return qs.map((q) => ({
    question: String(q?.question ?? ''),
    header: String(q?.header ?? ''),
    multiSelect: !!q?.multiSelect,
    options: (Array.isArray(q?.options) ? q.options : []).map((o) => ({
      label: String(o?.label ?? ''),
      description: String(o?.description ?? ''),
    })),
  }));
}

/**
 * Events for the overlay from one assistant message: text the agent wrote,
 * and an activity line for each tool it calls. Subagent messages only move
 * the activity line.
 */
export function assistantEvents(message, cwd) {
  const blocks = Array.isArray(message?.message?.content) ? message.message.content : [];
  const sub = message?.parent_tool_use_id != null;
  const events = [];
  for (const b of blocks) {
    if (b?.type === 'text' && !sub) {
      if (String(b.text ?? '').trim()) events.push({ event: 'text', text: String(b.text) });
    } else if (b?.type === 'tool_use') {
      const what = describeActivity(b.name, b.input, cwd);
      events.push({ event: 'activity', text: sub ? `субагент · ${what}` : what });
    } else if ((b?.type === 'thinking' || b?.type === 'redacted_thinking') && !sub) {
      events.push({ event: 'activity', text: 'думает…' });
    }
  }
  return events;
}

/** A user-message frame carrying tool results: the agent is back to thinking. */
export function isToolResult(message) {
  const c = message?.message?.content;
  return message?.parent_tool_use_id == null && Array.isArray(c) && c.some((b) => b?.type === 'tool_result');
}

/** The overlay's result event from the SDK's result message. */
export function resultEvent(m) {
  const ok = m?.subtype === 'success' && !m?.is_error;
  return {
    event: 'result',
    ok,
    text: typeof m?.result === 'string' ? m.result : '',
    error: ok ? '' : (Array.isArray(m?.errors) && m.errors.length ? m.errors.join('\n') : String(m?.subtype ?? 'error')),
    costUSD: typeof m?.total_cost_usd === 'number' ? m.total_cost_usd : null,
    durationMs: typeof m?.duration_ms === 'number' ? m.duration_ms : null,
    sessionId: m?.session_id ?? null,
  };
}

/** A command line from the app, or null when it is not one. */
export function parseCommand(line) {
  let c;
  try {
    c = JSON.parse(line);
  } catch {
    return null;
  }
  if (!c || typeof c !== 'object' || typeof c.cmd !== 'string') return null;
  if (c.cmd !== 'shutdown' && (typeof c.profile !== 'string' || !c.profile)) return null;
  if (c.cmd === 'send' && (typeof c.text !== 'string' || typeof c.cwd !== 'string' || !c.cwd)) return null;
  if (c.cmd === 'send' && c.attachments != null && !Array.isArray(c.attachments)) return null;
  if (c.cmd === 'decide' && (typeof c.id !== 'string' || typeof c.allow !== 'boolean')) return null;
  if ((c.cmd === 'meta' || c.cmd === 'history' || c.cmd === 'load') && (typeof c.cwd !== 'string' || !c.cwd)) return null;
  if (c.cmd === 'load' && (typeof c.sessionId !== 'string' || !c.sessionId)) return null;
  if (c.cmd === 'set_mode' && !MODES.includes(c.mode)) return null;
  if (c.cmd === 'set_model' && c.model != null && typeof c.model !== 'string') return null;
  return c;
}
