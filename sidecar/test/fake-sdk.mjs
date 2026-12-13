// A stand-in for @anthropic-ai/claude-agent-sdk: query() answers each user
// message from a tiny script, so the sidecar's protocol can be tested without
// the API. It goes through the sidecar's PreToolUse hook and canUseTool the
// way Claude Code does: hook deny wins, hook ask or a non-bypass mode reaches
// canUseTool.

export function tool(name, description, inputSchema, handler) {
  return { name, description, inputSchema, handler };
}

export function createSdkMcpServer({ name, tools }) {
  return { type: 'sdk', name, instance: { tools } };
}

export async function listSessions({ dir }) {
  return [{ sessionId: 'old-1', summary: 'Earlier work in ' + dir, lastModified: 1800000000000, gitBranch: 'main' }];
}

export async function getSessionMessages(id) {
  if (id === 'empty') return [];
  return [
    { type: 'user', message: { role: 'user', content: 'hello from ' + id }, parent_tool_use_id: null },
    { type: 'assistant', message: { role: 'assistant', content: [{ type: 'text', text: 'hi back' }] }, parent_tool_use_id: null },
    { type: 'user', message: { role: 'user', content: [{ type: 'tool_result', content: 'x' }] }, parent_tool_use_id: null },
  ];
}

function textOf(content) {
  if (typeof content === 'string') return content;
  return content.filter((b) => b.type === 'text').map((b) => b.text).join('\n');
}

async function useTool(options, name, input) {
  const hook = options.hooks?.PreToolUse?.[0]?.hooks?.[0];
  const out = hook ? await hook({ hook_event_name: 'PreToolUse', tool_name: name, tool_input: input }) : {};
  const d = out?.hookSpecificOutput?.permissionDecision;
  if (d === 'deny') return { ran: false, why: 'hook deny: ' + out.hookSpecificOutput.permissionDecisionReason };
  const r = await options.canUseTool(name, input, { signal: new AbortController().signal, title: `Claude wants to use ${name}` });
  return r.behavior === 'allow' ? { ran: true, why: d === 'ask' ? 'allowed after ask' : 'allowed' } : { ran: false, why: 'denied: ' + r.message };
}

export function query({ prompt, options }) {
  let closed = false;
  const calls = [];
  async function* run() {
    let first = true;
    for await (const msg of prompt) {
      if (closed) return;
      const content = msg.message.content;
      const text = textOf(content);
      const base = { session_id: 'fake-session', parent_tool_use_id: null };
      if (options.resume === 'missing') {
        yield { type: 'result', subtype: 'error_during_execution', is_error: true, errors: ['No conversation found with session ID: missing'], session_id: 'missing' };
        return;
      }
      if (first) {
        first = false;
        yield { type: 'system', subtype: 'init', session_id: text.startsWith('Вопрос от') ? 'fake-consult' : 'fake-session', model: options.model ?? 'fake-model', permissionMode: options.permissionMode, skills: ['demo-skill'], slash_commands: ['compact'], cwd: options.cwd };
      }
      const say = (t) => ({ ...base, type: 'assistant', message: { content: [{ type: 'text', text: t }] } });
      if (text.startsWith('options?')) {
        const seen = {
          cwd: options.cwd, settingSources: options.settingSources, permissionMode: options.permissionMode,
          preset: options.systemPrompt?.preset, append: options.systemPrompt?.append ?? null, plugins: options.plugins,
          mcp: Object.keys(options.mcpServers ?? {}), resume: options.resume ?? null, model: options.model ?? null,
          text, origin: msg.origin, kinds: typeof content === 'string' ? ['string'] : content.map((b) => b.type), calls,
        };
        yield say(JSON.stringify(seen));
      } else if (text.startsWith('bash ')) {
        const r = await useTool(options, 'Bash', { command: text.slice(5) });
        yield say(r.why);
      } else if (text.startsWith('edit ')) {
        const r = await useTool(options, 'Edit', { file_path: text.slice(5), old_string: 'a', new_string: 'b' });
        yield say(r.why);
      } else if (text === 'ask') {
        const input = { questions: [{ question: 'Which?', header: 'Pick', multiSelect: false, options: [{ label: 'A', description: 'first' }, { label: 'B', description: 'second' }] }] };
        const r = await options.canUseTool('AskUserQuestion', input, { signal: new AbortController().signal });
        yield say('answers: ' + JSON.stringify(r.updatedInput?.answers ?? null));
      } else if (text.startsWith('consult ')) {
        const [, role, ...q] = text.split(' ');
        const server = options.mcpServers?.overlay;
        if (!server) { yield say('no overlay tools'); } else {
          yield { ...base, type: 'assistant', message: { content: [{ type: 'tool_use', name: 'mcp__overlay__ask_role', input: { role } }] } };
          const t = server.instance.tools.find((x) => x.name === 'ask_role');
          const r = await t.handler({ role, question: q.join(' ') }, {});
          yield say('tool said: ' + r.content[0].text);
        }
      } else if (text.startsWith('Вопрос от') && text.includes('slow')) {
        for (let k = 0; k < 6; k++) {
          await new Promise((r) => setTimeout(r, 80));
          if (closed || options.abortController?.signal.aborted) return;
          yield { ...base, type: 'assistant', message: { content: [{ type: 'tool_use', name: 'Read', input: { file_path: 'x' + k } }] } };
        }
        yield { type: 'result', subtype: 'success', is_error: false, result: 'slow answer', session_id: 'fake-consult' };
        continue;
      } else if (text.startsWith('Вопрос от') && text.includes('try-edit')) {
        const r = await useTool(options, 'Edit', { file_path: options.cwd + '/src/app.ts' });
        yield { type: 'result', subtype: 'success', is_error: false, result: `edit ${r.why}; mode=${options.permissionMode}`, session_id: 'fake-consult' };
        continue;
      } else if (text.startsWith('Вопрос от')) {
        // A consult: show what the consulted agent got.
        yield { ...base, type: 'assistant', message: { content: [{ type: 'tool_use', name: 'Read', input: { file_path: options.cwd + '/README.md' } }] } };
        yield say(`answer in ${options.cwd}; mcp=${JSON.stringify(Object.keys(options.mcpServers ?? {}))}; consulted=${/You were consulted by/.test(options.systemPrompt?.append ?? '')}; persist=${options.persistSession}`);
        yield { type: 'result', subtype: 'success', is_error: false, result: `answer in ${options.cwd}; mcp=${JSON.stringify(Object.keys(options.mcpServers ?? {}))}; consulted=${/You were consulted by/.test(options.systemPrompt?.append ?? '')}`, total_cost_usd: 0.001, duration_ms: 5, session_id: 'fake-consult' };
        continue;
      } else {
        yield { ...base, type: 'assistant', message: { content: [{ type: 'thinking', thinking: '' }, { type: 'text', text: 'echo: ' + text }] } };
      }
      yield { type: 'result', subtype: 'success', is_error: false, result: 'done', total_cost_usd: 0.001, duration_ms: 5, session_id: 'fake-session' };
    }
  }
  const gen = run();
  gen.interrupt = async () => {};
  gen.close = () => { closed = true; };
  gen.setModel = async (m) => { calls.push(['setModel', m]); };
  gen.setPermissionMode = async (m) => { calls.push(['setPermissionMode', m]); };
  gen.initializationResult = async () => ({
    commands: [{ name: 'compact', description: 'Compact the conversation', argumentHint: '' }, { name: 'review', description: 'Review', argumentHint: '[pr]' }],
    models: [{ value: 'default', displayName: 'Default', description: '' }, { value: 'haiku', displayName: 'Haiku', description: 'fast' }],
  });
  return gen;
}
