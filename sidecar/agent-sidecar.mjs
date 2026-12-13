// Agent sidecar for Claude Status Avatar.
//
// The app starts this with Node and talks to it in JSON lines: commands on
// stdin, events on stdout (nothing else is ever written to stdout; logs go to
// stderr). Every conversation is one Claude Agent SDK session: a role (roles/)
// in a project folder, so it loads that folder's CLAUDE.md, .claude/skills,
// hooks and settings the way `claude` started there would, plus the role's
// prompt, skills and guardrails.
//
// Conversation ids ("profile" on the wire) are made by the app:
// "<project folder>#<role id>#<instance>".
//
// Commands:
//   {cmd:"send", profile, cwd, role?, instance?, text, attachments?:[{path}], resume?, model?, mode?}
//   {cmd:"decide", profile, id, allow, answers?}
//   {cmd:"interrupt", profile}   {cmd:"reset", profile}
//   {cmd:"meta", profile, cwd, role?, instance?, mode?, model?}   slash commands and models
//   {cmd:"set_model", profile, model}   {cmd:"set_mode", profile, mode}
//   {cmd:"history", profile, cwd}       {cmd:"load", profile, cwd, sessionId, role?, instance?}
//   {cmd:"shutdown"}
// Events: {event:"ready", roles} and, with `profile`: session, activity, text,
//   permission, question, request_closed, result, error, closed, meta,
//   history, transcript, worktree, consult, consult_activity, auto_allowed,
//   notice (a line for the chat), forget (the saved session is gone),
//   consult_session (the session id of a consultant, for its tile).
//   closed carries reset:true when it answers a reset, not a session that ended.

import { createInterface } from 'node:readline';
import { randomUUID } from 'node:crypto';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { extname, join, relative } from 'node:path';
import {
  AsyncQueue,
  agentOptions,
  assistantEvents,
  describeActivity,
  isToolResult,
  parseCommand,
  permissionDetail,
  questionsFrom,
  resultEvent,
  pluginsFor,
  sessionMessagesToChat,
  MODES,
} from './lib.mjs';
import { classifyCritical, roleViolation } from './policy.mjs';
import { NO_ROLE, findRole, loadRoles, rolePrompt } from './roles.mjs';
import { ensureWorktree, gitRoot } from './worktree.mjs';

// Tests swap the SDK for a fake with the same `query()`.
const sdk = await import(process.env.CSA_SDK_MODULE || '@anthropic-ai/claude-agent-sdk');
let z = null;
try {
  z = (await import('zod')).z;
} catch {
  /* no zod: agents simply get no ask_role tool */
}

const emit = (obj) => process.stdout.write(JSON.stringify(obj) + '\n');
const log = (...parts) => process.stderr.write(parts.join(' ') + '\n');

/** Agents asking agents: how deep, how many, how long. */
export const CONSULT = { maxDepth: 1, perTurn: 4, concurrent: 2, timeoutMs: 15 * 60 * 1000, maxTurns: 40 };

let roles = loadRoles(process.env, (m) => log('role:', m));
/** The role for an id; null for an id that is not a loaded role (never silently "no limits"). */
const roleById = (id) => (!id || id === 'none' ? NO_ROLE : findRole(roles, id));

const IMAGE_TYPES = { '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.gif': 'image/gif', '.webp': 'image/webp' };

/** The user's message: text plus images and PDFs as content blocks, other files by path. */
export function userContent(text, attachments = []) {
  const blocks = [];
  const paths = [];
  for (const a of Array.isArray(attachments) ? attachments : []) {
    const p = String(a?.path ?? '');
    if (!p || !existsSync(p)) continue;
    try {
      const st = statSync(p);
      const ext = extname(p).toLowerCase();
      if (st.isFile() && IMAGE_TYPES[ext] && st.size <= 5 * 1024 * 1024) {
        blocks.push({ type: 'image', source: { type: 'base64', media_type: IMAGE_TYPES[ext], data: readFileSync(p).toString('base64') } });
      } else if (st.isFile() && ext === '.pdf' && st.size <= 20 * 1024 * 1024) {
        blocks.push({ type: 'document', source: { type: 'base64', media_type: 'application/pdf', data: readFileSync(p).toString('base64') } });
      } else {
        paths.push(p); // folders, big or unreadable files: by path
      }
    } catch {
      paths.push(p);
    }
  }
  let body = String(text ?? '');
  if (paths.length) body += `\n\nПриложенные файлы (прочитай их, если нужно):\n${paths.map((p) => `- ${p}`).join('\n')}`;
  if (!blocks.length) return body;
  return [...(body.trim() ? [{ type: 'text', text: body }] : [{ type: 'text', text: 'См. вложение.' }]), ...blocks];
}

class Conversation {
  constructor(key, { cwd, role, instance = 1, resume, mode, model, depth = 0, chain = [], owner = null }) {
    this.key = key;
    this.project = cwd;
    this.role = typeof role === 'object' && role ? role : roleById(role) ?? NO_ROLE;
    this.instance = Math.min(Math.max(1, Math.floor(Number(instance) || 1)), this.role.maxInstances ?? 1);
    this.generation = 0;
    this.resume = resume || null;
    this.mode = MODES.includes(mode) ? mode : 'auto';
    this.model = model || process.env.CSA_AGENT_MODEL || null;
    this.depth = depth;
    this.chain = chain;
    this.owner = owner; // the conversation a consult answers to
    this.workCwd = null;
    this.worktree = null;
    this.q = null;
    this.inbox = null;
    this.pending = new Map();
    this.consults = new Map();
    this.consultsThisTurn = 0;
  }

  emit(obj) {
    emit({ profile: this.owner?.key ?? this.key, ...obj });
  }

  /** Where the agent works: the project, or its own worktree for a parallel instance. */
  place() {
    if (this.workCwd) return;
    this.workCwd = this.project;
    if (this.role.worktreePerInstance && this.instance > 1 && this.depth === 0) {
      const root = gitRoot(this.project);
      const shared = (why) => this.emit({ event: 'notice', text: `${this.role.name} ${this.instance} работает в общей папке проекта: ${why}. Правки параллельных агентов могут пересекаться.` });
      if (!root) return shared('папка не в git, отдельный worktree не сделать');
      try {
        const wt = ensureWorktree(root, `${this.role.id}-${this.instance}`);
        const sub = relative(root, this.project);
        const inWorktree = sub && !sub.startsWith('..') ? join(wt.path, sub) : wt.path;
        if (!existsSync(inWorktree)) return shared(`подпапка ${sub} не в git, в worktree её нет`);
        this.workCwd = inWorktree;
        this.worktree = wt;
        this.emit({ event: 'worktree', path: this.workCwd, branch: wt.branch, created: wt.created });
        if (wt.dirty > 0) {
          this.emit({ event: 'notice', text: `В основной папке ${wt.dirty} незакоммиченных изменений: в worktree ${wt.branch} их нет.` });
        }
      } catch (err) {
        shared(`worktree не создан (${String(err.message).split('\n')[0]})`);
      }
    }
  }

  options() {
    this.place();
    const append = rolePrompt(this.role, {
      project: this.project, cwd: this.workCwd, worktree: this.worktree, instance: this.instance,
      others: roles, depth: this.depth, chain: this.chain,
    });
    const options = agentOptions(this.workCwd, {
      systemPrompt: { type: 'preset', preset: 'claude_code', ...(append ? { append } : {}) },
      permissionMode: this.mode,
      plugins: pluginsFor(this.role),
      canUseTool: (tool, input, opts) => this.canUseTool(tool, input, opts),
      hooks: { PreToolUse: [{ hooks: [async (input) => this.guard(input)] }] },
      stderr: (data) => log(`[${this.key}]`, String(data).trimEnd()),
    });
    if (this.depth < CONSULT.maxDepth && z && sdk.createSdkMcpServer && sdk.tool) {
      options.mcpServers = { overlay: this.overlayServer() };
    }
    if (this.resume) options.resume = this.resume;
    if (this.model) options.model = this.model;
    return options;
  }

  ensure() {
    if (this.q) return;
    this.inbox = new AsyncQueue();
    const q = sdk.query({ prompt: this.inbox, options: this.options() });
    this.q = q;
    this.pump(q);
  }

  async pump(q) {
    try {
      for await (const m of q) {
        if (this.q !== q) break; // reset or switched away: this query's news is stale
        this.onMessage(m);
      }
    } catch (err) {
      if (this.q === q) this.emit({ event: 'error', message: err?.message || String(err) });
    } finally {
      if (this.q === q) {
        this.q = null;
        this.inbox = null;
        this.closeRequests('сессия завершилась');
        this.emit({ event: 'closed' });
      }
    }
  }

  onMessage(m) {
    switch (m?.type) {
      case 'system':
        if (m.subtype === 'init') {
          this.resume = m.session_id || this.resume;
          this.emit({
            event: 'session',
            sessionId: m.session_id ?? null,
            model: m.model ?? null,
            permissionMode: m.permissionMode ?? null,
            skills: Array.isArray(m.skills) ? m.skills : [],
            commands: Array.isArray(m.slash_commands) ? m.slash_commands : [],
            cwd: m.cwd ?? this.workCwd,
            role: this.role.id,
          });
        } else if (m.subtype === 'api_retry') {
          this.emit({ event: 'activity', text: 'повторяет запрос к API…' });
        } else if (m.subtype === 'compact_boundary') {
          this.emit({ event: 'activity', text: 'сжимает контекст…' });
        }
        break;
      case 'assistant':
        for (const e of assistantEvents(m, this.workCwd)) this.emit(e);
        break;
      case 'user':
        if (isToolResult(m)) this.emit({ event: 'activity', text: 'думает…' });
        break;
      case 'result': {
        this.closeRequests('ход закончился');
        this.consultsThisTurn = 0;
        const r = resultEvent(m);
        if (!r.ok && /No conversation found|session.*not found/i.test(r.error)) {
          // The session file is gone (Claude Code cleans old ones): start over.
          this.restart(null);
          this.emit({ event: 'forget' });
          this.emit({ ...r, sessionId: null, error: 'Прошлая сессия не найдена (её файл удалён). Следующее сообщение начнёт новый диалог.' });
          break;
        }
        if (m.session_id) this.resume = m.session_id;
        this.emit(r);
        break;
      }
      default:
        break;
    }
  }

  send(text, attachments) {
    this.ensure();
    this.consultsThisTurn = 0;
    this.inbox.push({
      type: 'user',
      message: { role: 'user', content: userContent(text, attachments) },
      parent_tool_use_id: null,
      origin: { kind: 'human' },
    });
    this.emit({ event: 'activity', text: 'думает…' });
  }

  // --- Permissions ---------------------------------------------------------

  /**
   * PreToolUse, for every call (subagents' too): the role's own limits deny
   * outright; a critical action is sent to the person even where the mode or
   * the user's allow rules would let it through.
   */
  guard(input) {
    const tool = input?.tool_name;
    const toolInput = input?.tool_input ?? {};
    const violation = roleViolation(this.guardrails(), tool, toolInput, this.workCwd);
    if (violation) {
      log(`[${this.key}] guardrail: ${tool} denied (${violation})`);
      return { hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'deny', permissionDecisionReason: `${this.role.name}: ${violation}` } };
    }
    const critical = classifyCritical(tool, toolInput, this.workCwd);
    if (critical) {
      if (this.depth > 0) {
        return { hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'deny',
          permissionDecisionReason: `Критичное действие (${critical.label}) из консультации не выполняется: верни ответ тому, кто спросил.` } };
      }
      return { hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'ask', permissionDecisionReason: `Критичное действие: ${critical.label}` } };
    }
    return {};
  }

  /**
   * The role's limits; a consultant answers and does not change the project
   * (it may write only where its role writes reports, and to temp folders).
   */
  guardrails() {
    const g = this.role.guardrails ?? {};
    if (this.depth === 0) return g;
    return g.readOnly ? g : { ...g, noCodeEdits: true, allowWrite: g.allowWrite ?? [] };
  }

  /** canUseTool: what reaches the person. In auto mode only critical calls, questions and plans. */
  canUseTool(tool, input, opts = {}) {
    if (this.depth > 0) {
      const critical = classifyCritical(tool, input, this.workCwd);
      if (tool === 'AskUserQuestion') return Promise.resolve({ behavior: 'deny', message: 'В консультации вопросы пользователю не задаются: ответь сам по тому, что знаешь.' });
      if (critical) return Promise.resolve({ behavior: 'deny', message: `Критичное действие (${critical.label}) из консультации не выполняется.` });
      return Promise.resolve({ behavior: 'allow', updatedInput: input });
    }
    if (tool === 'AskUserQuestion' || tool === 'ExitPlanMode') return this.ask(tool, input, opts);
    const critical = classifyCritical(tool, input, this.workCwd);
    if (critical) return this.ask(tool, input, opts, critical);
    if (this.mode === 'default') return this.ask(tool, input, opts);
    log(`[${this.key}] auto-allowed ${tool}`);
    this.emit({ event: 'auto_allowed', tool });
    return Promise.resolve({ behavior: 'allow', updatedInput: input });
  }

  /** Show the request in the overlay and wait for a click. */
  ask(tool, input, opts = {}, critical = null) {
    const id = randomUUID();
    const question = tool === 'AskUserQuestion';
    if (question) {
      this.emit({ event: 'question', id, tool, title: opts.title || 'Агент задаёт вопрос', questions: questionsFrom(input) });
    } else if (tool === 'ExitPlanMode') {
      this.emit({ event: 'permission', id, tool, title: 'План готов. Начать?', detail: String(input?.plan ?? '').slice(0, 4000), description: '' });
    } else {
      this.emit({
        event: 'permission',
        id,
        tool,
        title: critical ? `Критичное действие: ${critical.label}` : opts.title || `Разрешить ${opts.displayName || tool}?`,
        detail: permissionDetail(tool, input, this.workCwd),
        description: critical ? critical.reason : opts.description || opts.decisionReason || '',
        critical: critical?.category ?? null,
      });
    }
    this.emit({ event: 'activity', text: question ? 'ждёт ответа на вопрос' : `ждёт разрешения: ${describeActivity(tool, input, this.workCwd)}` });
    return new Promise((resolve) => {
      const done = (result) => {
        if (!this.pending.delete(id)) return;
        this.emit({ event: 'request_closed', id });
        resolve(result);
      };
      this.pending.set(id, { tool, input, done });
      opts.signal?.addEventListener?.('abort', () => {
        log(`[${this.key}] request ${id} (${tool}) cancelled by the agent`);
        done({ behavior: 'deny', message: 'Запрос отменён.' });
      }, { once: true });
    });
  }

  decide(id, allow, answers) {
    const p = this.pending.get(id);
    log(`[${this.key}] decision ${allow ? 'allow' : 'deny'} for ${p ? p.tool : 'unknown request'} ${id}`);
    if (!p) return;
    if (!allow) {
      p.done({ behavior: 'deny', message: 'Пользователь отклонил это в оверлее.' });
    } else if (p.tool === 'AskUserQuestion') {
      p.done({ behavior: 'allow', updatedInput: { ...p.input, answers: answers ?? {} } });
    } else {
      // Runs the call exactly as requested; the permission rules are untouched.
      p.done({ behavior: 'allow', updatedInput: p.input });
    }
  }

  closeRequests(reason) {
    for (const p of [...this.pending.values()]) p.done({ behavior: 'deny', message: reason });
  }

  // --- Asking another role -------------------------------------------------

  overlayServer() {
    const askable = roles.filter((r) => r.askable && r.id !== this.role.id).map((r) => r.id);
    const ask = sdk.tool(
      'ask_role',
      'Ask another overlay role (a separate agent with its own context, working in this project) one question and get its answer back. ' +
        `Roles: ${askable.join(', ') || 'none'}. Use it when another role's view changes what you do (review a diff, find edge cases, ` +
        'clarify a requirement, research an API). Give the context it needs; it does not see your conversation.',
      { role: z.string().describe('Role id or name, e.g. pridira'), question: z.string(), context: z.string().optional() },
      async (args) => this.consult(args),
    );
    return sdk.createSdkMcpServer({ name: 'overlay', version: '1.0.0', tools: [ask] });
  }

  async consult({ role, question, context }) {
    const text = (t) => ({ content: [{ type: 'text', text: t }] });
    const target = findRole(roles, role);
    if (!target) return text(`Роли «${role}» нет. Есть: ${roles.map((r) => r.id).join(', ')}.`);
    if (target.id === this.role.id) return text('Свою роль спрашивать нельзя: реши сам.');
    if (this.depth >= CONSULT.maxDepth) return text('Из консультации нельзя спрашивать дальше: ответь сам тому, кто спросил.');
    if (this.chain.includes(target.id)) return text(`${target.name} уже в цепочке вопросов: так получился бы цикл.`);
    if (this.consultsThisTurn >= CONSULT.perTurn) return text(`Лимит: не больше ${CONSULT.perTurn} вопросов другим ролям за один ход.`);
    if (this.consults.size >= CONSULT.concurrent) return text('Уже идут две консультации: дождись ответов.');
    this.consultsThisTurn++;
    const id = randomUUID();
    const generation = this.generation;
    const head = { event: 'consult', id, from: this.role.name, fromRole: this.role.id, to: target.name, toRole: target.id, question };
    const say = (obj) => { if (this.generation === generation) this.emit(obj); };
    say({ ...head, status: 'asking' });
    const helper = new Conversation(`${this.key}~${target.id}`, {
      cwd: this.project, role: target, depth: this.depth + 1, chain: [...this.chain, this.role.id], owner: this, model: this.model,
    });
    helper.mode = this.mode === 'auto' || this.mode === 'acceptEdits' ? 'auto' : 'plan';
    helper.workCwd = this.workCwd; // same checkout as the asker: it sees the same code
    helper.worktree = this.worktree;
    this.consults.set(id, helper);
    try {
      const answer = await helper.oneShot(
        `Вопрос от ${this.role.name}${this.role.title ? ` (${this.role.title})` : ''}:\n\n${question}` + (context ? `\n\nКонтекст от спрашивающего:\n${context}` : ''),
        (activity) => say({ event: 'consult_activity', id, text: activity }),
        (sessionId) => say({ event: 'consult_session', id, sessionId, role: target.id }),
      );
      say({ ...head, status: 'answered', answer });
      return text(`${target.name} (${target.title}) отвечает:\n\n${answer}`);
    } catch (err) {
      const message = err?.message || String(err);
      say({ ...head, status: 'failed', answer: message });
      return text(`${target.name} не ответил: ${message}`);
    } finally {
      this.consults.delete(id);
    }
  }

  /** A consult: one question, the answer text back; no person in the loop. */
  async oneShot(prompt, onActivity, onSession = () => {}) {
    const inbox = new AsyncQueue();
    const abort = new AbortController();
    this.abort = abort;
    const options = { ...this.options(), abortController: abort, maxTurns: CONSULT.maxTurns, persistSession: false };
    const q = sdk.query({ prompt: inbox, options });
    inbox.push({ type: 'user', message: { role: 'user', content: prompt }, parent_tool_use_id: null, origin: { kind: 'peer' } });
    const timer = setTimeout(() => abort.abort(), CONSULT.timeoutMs);
    const texts = [];
    try {
      for await (const m of q) {
        if (m?.type === 'system' && m.subtype === 'init' && m.session_id) onSession(m.session_id);
        if (m?.type === 'assistant') {
          for (const e of assistantEvents(m, this.workCwd)) {
            if (e.event === 'text') texts.push(e.text);
            else if (e.event === 'activity') onActivity(e.text);
          }
        } else if (m?.type === 'result') {
          inbox.close();
          if (m.subtype !== 'success' || m.is_error) throw new Error(resultEvent(m).error || 'ошибка');
          return (typeof m.result === 'string' && m.result.trim()) ? m.result : texts.join('\n\n') || '(пустой ответ)';
        }
      }
      throw new Error(abort.signal.aborted ? 'остановлено' : 'сессия закончилась без ответа');
    } finally {
      clearTimeout(timer);
      inbox.close();
    }
  }

  // --- Control -------------------------------------------------------------

  async interrupt() {
    this.closeRequests('Пользователь остановил ход.');
    for (const c of this.consults.values()) c.abort?.abort();
    try {
      await this.q?.interrupt();
    } catch (err) {
      log(`[${this.key}] interrupt:`, err?.message || err);
    }
  }

  async setModel(model) {
    this.model = model || null;
    try {
      await this.q?.setModel(model || undefined);
    } catch (err) {
      this.emit({ event: 'error', message: `модель не переключена: ${err?.message || err}` });
    }
    this.emit({ event: 'meta', model: this.model, mode: this.mode });
  }

  async setMode(mode) {
    if (!MODES.includes(mode)) return;
    this.mode = mode;
    try {
      await this.q?.setPermissionMode(mode);
    } catch (err) {
      this.emit({ event: 'error', message: `режим не переключён: ${err?.message || err}` });
    }
    this.emit({ event: 'meta', model: this.model, mode: this.mode });
  }

  /** Slash commands and models, from a started (not yet prompted) session. */
  async meta() {
    this.ensure();
    try {
      const init = await this.q.initializationResult?.();
      const commands = init?.commands ?? (await this.q.supportedCommands?.()) ?? [];
      const models = init?.models ?? (await this.q.supportedModels?.()) ?? [];
      this.emit({
        event: 'meta',
        commands: commands.map((c) => ({ name: c.name, description: c.description ?? '', argumentHint: c.argumentHint ?? '' })),
        models: models.map((m) => ({ value: m.value, displayName: m.displayName ?? m.value, description: m.description ?? '' })),
        model: this.model,
        mode: this.mode,
        cwd: this.workCwd,
        worktree: this.worktree,
      });
    } catch (err) {
      this.emit({ event: 'error', message: `не получилось прочитать команды и модели: ${err?.message || err}` });
    }
  }

  /** Back to a past session: the next message resumes it. */
  restart(resume) {
    this.closeRequests('Диалог переключён.');
    this.generation++;
    for (const c of this.consults.values()) c.abort?.abort();
    this.consults.clear();
    const q = this.q;
    this.q = null;
    this.inbox?.close();
    this.inbox = null;
    this.resume = resume;
    try {
      q?.close();
    } catch {
      /* already gone */
    }
  }

  reset() {
    this.restart(null);
    // Marked, so the app does not end a turn it already started after the reset.
    this.emit({ event: 'closed', reset: true });
  }
}

const conversations = new Map();

function conversation(cmd) {
  const { profile, cwd } = cmd;
  let c = conversations.get(profile);
  if (c && cwd && c.project !== cwd) {
    // The profile now points at another folder: that is another conversation.
    c.reset();
    c = null;
  }
  if (!c) {
    if (!cwd) return null;
    const role = roleById(cmd.role);
    if (!role) {
      emit({ profile, event: 'error', message: `роль «${cmd.role}» не найдена в roles/: агент не запущен, чтобы не работать без её ограничений` });
      return null;
    }
    c = new Conversation(profile, { cwd, role, instance: cmd.instance, resume: cmd.resume, mode: cmd.mode, model: cmd.model });
    conversations.set(profile, c);
  }
  return c;
}

function shutdown() {
  for (const c of conversations.values()) c.reset();
  setTimeout(() => process.exit(0), 300).unref();
}

async function handle(cmd) {
  switch (cmd.cmd) {
    case 'send': {
      const c = conversation(cmd);
      if (!c) break;
      if (cmd.mode && cmd.mode !== c.mode) await c.setMode(cmd.mode);
      if (cmd.model !== undefined && (cmd.model || null) !== c.model) await c.setModel(cmd.model);
      c.send(cmd.text, cmd.attachments);
      break;
    }
    case 'decide':
      conversations.get(cmd.profile)?.decide(cmd.id, cmd.allow, cmd.answers);
      break;
    case 'interrupt':
      await conversations.get(cmd.profile)?.interrupt();
      break;
    case 'reset':
      conversations.get(cmd.profile)?.reset();
      conversations.delete(cmd.profile);
      break;
    case 'meta': {
      const c = conversation(cmd);
      if (c) await c.meta();
      break;
    }
    case 'set_model':
      await (conversations.get(cmd.profile) ?? conversation(cmd))?.setModel(cmd.model);
      break;
    case 'set_mode':
      await (conversations.get(cmd.profile) ?? conversation(cmd))?.setMode(cmd.mode);
      break;
    case 'history': {
      const list = sdk.listSessions ? await sdk.listSessions({ dir: cmd.cwd, limit: 40 }) : [];
      emit({
        profile: cmd.profile,
        event: 'history',
        sessions: list.map((s) => ({
          id: s.sessionId, title: s.customTitle || s.summary || s.firstPrompt || s.sessionId,
          lastModified: s.lastModified ?? null, branch: s.gitBranch ?? null,
        })),
      });
      break;
    }
    case 'load': {
      const c = conversation(cmd);
      if (!c) break;
      const messages = sdk.getSessionMessages ? await sdk.getSessionMessages(cmd.sessionId, { dir: c.workCwd ?? cmd.cwd }) : [];
      if (!messages.length) {
        // Gone or empty: do not resume something that is not there.
        emit({ profile: cmd.profile, event: 'forget' });
        emit({ profile: cmd.profile, event: 'notice', text: 'Сессия не найдена или пуста (её файл мог быть удалён). Начни новый диалог.' });
        break;
      }
      c.restart(cmd.sessionId);
      emit({ profile: cmd.profile, event: 'transcript', sessionId: cmd.sessionId, messages: sessionMessagesToChat(messages) });
      break;
    }
    case 'shutdown':
      shutdown();
      break;
    default:
      log('unknown command', cmd.cmd);
  }
}

const rl = createInterface({ input: process.stdin });
rl.on('line', (line) => {
  if (!line.trim()) return;
  const cmd = parseCommand(line);
  if (!cmd) {
    log('bad command line:', line.slice(0, 200));
    return;
  }
  handle(cmd).catch((err) => {
    if (cmd.profile) emit({ profile: cmd.profile, event: 'error', message: err?.message || String(err) });
    else log('command failed:', err?.message || err);
  });
});
// The app quit or closed the pipe: end every conversation with it.
rl.on('close', shutdown);

emit({
  event: 'ready',
  pid: process.pid,
  roles: roles.map((r) => ({ id: r.id, name: r.name, title: r.title, color: r.color, maxInstances: r.maxInstances })),
});
