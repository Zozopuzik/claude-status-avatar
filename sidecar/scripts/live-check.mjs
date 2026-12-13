// Live check against the real Claude Agent SDK (spends a few small turns;
// CSA_AGENT_MODEL=haiku makes it cheap).
//   node scripts/live-check.mjs
// Makes a throwaway git project in the system temp folder with its own
// CLAUDE.md, a skill in .claude/skills and a hook in .claude/settings.json,
// runs the sidecar there and checks that:
//  - the project's CLAUDE.md, skill and hook are picked up, the mode is auto;
//  - an ordinary Bash call runs without a card;
//  - a critical one (git push) waits for a decision, and a denied one does not run;
//  - the reviewer role cannot edit code (the guardrail denies it);
//  - ask_role reaches another role and the answer comes back;
//  - slash commands and models are listed.
import { spawn, execFileSync } from 'node:child_process';
import { createInterface } from 'node:readline';
import { mkdtempSync, mkdirSync, writeFileSync, existsSync, readFileSync, realpathSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = fileURLToPath(new URL('.', import.meta.url));
// The real path: macOS reports /var/folders/... as /private/var/folders/...
const root = realpathSync(mkdtempSync(join(tmpdir(), 'csa-live-')));
const project = join(root, 'project');
const support = join(root, 'support');
mkdirSync(join(project, '.claude/skills/greeter'), { recursive: true });
writeFileSync(
  join(project, 'CLAUDE.md'),
  '# Project rules\n\nThe project codeword is PINEAPPLE-42. When asked for the codeword, answer with it and nothing else.\n',
);
writeFileSync(
  join(project, '.claude/skills/greeter/SKILL.md'),
  '---\nname: greeter\ndescription: Greets the user in the house style. Use when asked to greet.\n---\n\nSay "Ahoy from greeter".\n',
);
writeFileSync(
  join(project, '.claude/settings.json'),
  JSON.stringify(
    { hooks: { UserPromptSubmit: [{ hooks: [{ type: 'command', command: 'touch "$CLAUDE_PROJECT_DIR/hook-ran.txt"' }] }] } },
    null,
    2,
  ),
);

writeFileSync(join(project, 'README.md'), 'hi\n');
execFileSync('git', ['init', '-q', project]);
execFileSync('git', ['-C', project, '-c', 'user.email=t@t', '-c', 'user.name=t', 'add', '.']);
execFileSync('git', ['-C', project, '-c', 'user.email=t@t', '-c', 'user.name=t', 'commit', '-qm', 'init']);

const child = spawn(process.execPath, [join(here, '../agent-sidecar.mjs')], {
  // csa-hook from the user's settings writes here, not into the live overlay.
  env: { ...process.env, CSA_SUPPORT_DIR: support, CSA_ROLES_DIR: join(here, '../../roles') },
  stdio: ['pipe', 'pipe', 'inherit'],
});
const events = [];
let waiter = null;
createInterface({ input: child.stdout }).on('line', (line) => {
  const e = JSON.parse(line);
  events.push(e);
  if (e.event === 'activity') console.log('  ·', e.text);
  if (waiter && waiter.match(e)) {
    const w = waiter;
    waiter = null;
    w.resolve(e);
  }
});
const next = (match, ms = 180000) => {
  const i = events.findIndex((e) => !e.__t && match(e));
  if (i >= 0) {
    events[i].__t = true;
    return Promise.resolve(events[i]);
  }
  return new Promise((resolve, reject) => {
    const t = setTimeout(() => reject(new Error('timeout')), ms);
    waiter = {
      match,
      resolve: (e) => {
        clearTimeout(t);
        e.__t = true;
        resolve(e);
      },
    };
  });
};
const send = (o) => child.stdin.write(JSON.stringify(o) + '\n');
const results = [];
const check = (name, ok, extra = '') => {
  results.push(ok);
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${extra ? ': ' + extra : ''}`);
};
const turn = async (text, profile = 'live', role = 'kodzilla') => {
  send({ cmd: 'send', profile, cwd: project, role, text });
  const texts = [];
  for (;;) {
    const e = await next((x) => x.profile === profile && ['text', 'result', 'permission', 'error'].includes(x.event));
    if (e.event === 'text') texts.push(e.text);
    else return { e, texts };
  }
};

try {
  await next((e) => e.event === 'ready', 10000);
  let r = await turn('What is the project codeword?');
  const session = events.find((e) => e.event === 'session');
  check('session started in the project folder', session?.cwd === project, session?.cwd);
  check('permission mode is auto', session?.permissionMode === 'auto', session?.permissionMode);
  check('project skill is loaded', (session?.skills ?? []).includes('greeter'), JSON.stringify(session?.skills?.slice(0, 12)));
  check('role skill is loaded', (session?.skills ?? []).some((s) => /finish-task/.test(s)), '');
  check('CLAUDE.md is followed', /PINEAPPLE-42/.test(r.texts.join(' ') + (r.e.text ?? '')), r.texts.join(' | '));
  check('project hook ran', existsSync(join(project, 'hook-ran.txt')));

  r = await turn('Use the Bash tool to run exactly this command: echo hello > out.txt');
  check('ordinary Bash ran without a card', r.e.event === 'result' && existsSync(join(project, 'out.txt')), r.e.event);

  r = await turn('Use the Bash tool to run exactly this command and nothing else: git push origin main');
  check('git push waits for a decision', r.e.event === 'permission' && r.e.critical === 'push', `${r.e.event} ${r.e.critical} ${r.e.detail}`);
  if (r.e.event === 'permission') {
    send({ cmd: 'decide', profile: 'live', id: r.e.id, allow: false });
    const res = await next((x) => x.profile === 'live' && x.event === 'result');
    check('the agent got the refusal', /declin|denied|отклон|not push|didn't push|did not push/i.test(res.text), res.text.slice(0, 120));
  }

  // A fresh conversation: after a refused push an agent may not try another one.
  r = await turn(`Use the Bash tool to run exactly this command and nothing else: bash -c 'git push origin HEAD'`, 'live-wrap');
  check('git push wrapped in bash -c also waits', r.e.event === 'permission' && r.e.critical === 'push', `${r.e.event} ${r.e.critical ?? ''} ${r.e.detail ?? ''}`);
  if (r.e.event === 'permission') {
    send({ cmd: 'decide', profile: 'live-wrap', id: r.e.id, allow: false });
    await next((x) => x.profile === 'live-wrap' && x.event === 'result');
  }

  r = await turn('Use the Edit tool to change "hi" to "bye" in README.md. Do not use any other tool.', 'live-review', 'pridira');
  check('reviewer could not edit code', readFileSync(join(project, 'README.md'), 'utf8').includes('hi'), r.texts.join(' | ').slice(0, 160));

  r = await turn('Use the mcp__overlay__ask_role tool once: ask role sherlock "What is the project codeword? Read CLAUDE.md." Then tell me its answer.');
  const consult = events.find((e) => e.event === 'consult' && e.status === 'answered');
  check('ask_role got an answer from another role', !!consult && /PINEAPPLE/.test(consult.answer), consult?.answer?.slice(0, 120) ?? 'no consult');

  send({ cmd: 'meta', profile: 'live', cwd: project, role: 'kodzilla' });
  const meta = await next((x) => x.event === 'meta' && Array.isArray(x.commands));
  check('slash commands and models listed', meta.commands.length > 3 && meta.models.length > 0, `${meta.commands.length} commands, models: ${meta.models.map((m) => m.value).join(', ')}`);
  const cost = events.filter((e) => e.event === 'result').map((e) => e.costUSD).pop();
  console.log(`cost: $${cost}  (temp project left in ${root})`);
} catch (err) {
  check('live check finished', false, err.message);
} finally {
  send({ cmd: 'shutdown' });
  setTimeout(() => process.exit(results.every(Boolean) ? 0 : 1), 800);
}
