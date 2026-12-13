// Runs the real sidecar process against the fake SDK and talks to it the way
// the app does: JSON lines in, JSON lines out.
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import { spawn, execFileSync } from 'node:child_process';
import { createInterface } from 'node:readline';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { mkdtempSync, mkdirSync, writeFileSync, realpathSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const here = fileURLToPath(new URL('.', import.meta.url));
const roles = join(here, '..', '..', 'roles');

const children = new Set();
after(() => { for (const c of children) c.kill('SIGKILL'); });

function startSidecar(extraEnv = {}) {
  const support = mkdtempSync(join(tmpdir(), 'csa-test-support-'));
  const child = spawn(process.execPath, [here + '../agent-sidecar.mjs'], {
    env: { ...process.env, CSA_SDK_MODULE: pathToFileURL(here + 'fake-sdk.mjs').href, CSA_SUPPORT_DIR: support, CSA_ROLES_DIR: roles, ...extraEnv },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  children.add(child);
  child.on('exit', () => children.delete(child));
  let stderr = '';
  child.stderr.on('data', (d) => { stderr += d; });
  const events = [];
  const waiters = [];
  createInterface({ input: child.stdout }).on('line', (line) => {
    const e = JSON.parse(line); // stdout must carry JSON only
    events.push(e);
    for (const w of [...waiters]) if (!e.__taken && w.match(e)) { waiters.splice(waiters.indexOf(w), 1); w.resolve(e); }
  });
  const next = (match, ms = 4000) => {
    const found = events.find((e) => match(e) && !e.__taken);
    if (found) { found.__taken = true; return Promise.resolve(found); }
    return new Promise((resolve, reject) => {
      const t = setTimeout(() => reject(new Error('timeout waiting for event; got ' + JSON.stringify(events.slice(-4)) + ' stderr: ' + stderr.slice(-600))), ms);
      waiters.push({ match, resolve: (e) => { clearTimeout(t); e.__taken = true; resolve(e); } });
    });
  };
  const send = (obj) => child.stdin.write(JSON.stringify(obj) + '\n');
  const stop = async () => { send({ cmd: 'shutdown' }); await new Promise((r) => child.on('exit', r)); };
  return { child, events, next, send, stop, support };
}

test('ready lists the roles; a turn runs in auto mode with the role on top of the project', async () => {
  const s = startSidecar();
  const ready = await s.next((e) => e.event === 'ready');
  assert.deepEqual(ready.roles.map((r) => r.id), ['kodzilla', 'bagoed', 'sherlock', 'doproschik', 'pridira']);
  s.send({ cmd: 'send', profile: '/tmp#pridira#1', cwd: '/tmp', role: 'pridira', instance: 1, text: 'options?' });
  const session = await s.next((e) => e.event === 'session');
  assert.equal(session.profile, '/tmp#pridira#1');
  assert.equal(session.role, 'pridira');
  const seen = JSON.parse((await s.next((e) => e.event === 'text')).text);
  assert.equal(seen.cwd, '/tmp');
  assert.equal(seen.permissionMode, 'auto');
  assert.deepEqual(seen.settingSources, ['user', 'project', 'local']);
  assert.equal(seen.preset, 'claude_code');
  assert.match(seen.append, /Role: Придира/);
  assert.match(seen.append, /Project folder: \/tmp/);
  assert.match(seen.append, /ask_role/);
  assert.deepEqual(seen.mcp, ['overlay']);
  assert.deepEqual(seen.origin, { kind: 'human' });
  assert.ok(seen.plugins.some((p) => p.path.endsWith('/roles/pridira')), 'the role folder is a plugin');
  assert.ok(!seen.plugins.some((p) => /support/.test(p.path)), 'no private plugin in a clean support folder');
  assert.equal((await s.next((e) => e.event === 'result')).ok, true);
  await s.stop();
});

test('auto mode: ordinary calls run without a card, critical ones wait for a click', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  const p = '/tmp#kodzilla#1';
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', role: 'kodzilla', text: 'bash npm test' });
  assert.equal((await s.next((e) => e.event === 'text')).text, 'allowed');
  assert.equal((await s.next((e) => e.event === 'auto_allowed')).tool, 'Bash');
  await s.next((e) => e.event === 'result');
  assert.equal(s.events.filter((e) => e.event === 'permission').length, 0);

  s.send({ cmd: 'send', profile: p, cwd: '/tmp', role: 'kodzilla', text: 'bash git push --force origin main' });
  const card = await s.next((e) => e.event === 'permission');
  assert.equal(card.critical, 'push');
  assert.match(card.title, /git push и force push/);
  assert.equal(card.detail, 'git push --force origin main');
  s.send({ cmd: 'decide', profile: p, id: card.id, allow: false });
  assert.match((await s.next((e) => e.event === 'text')).text, /^denied: /);
  await s.next((e) => e.event === 'result');

  s.send({ cmd: 'send', profile: p, cwd: '/tmp', role: 'kodzilla', text: 'bash rm -rf build' });
  const card2 = await s.next((e) => e.event === 'permission');
  assert.equal(card2.critical, 'rm-rf');
  s.send({ cmd: 'decide', profile: p, id: card2.id, allow: true });
  assert.equal((await s.next((e) => e.event === 'text')).text, 'allowed after ask');
  await s.stop();
});

test('ask mode ("default") shows a card for every call, as before', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  s.send({ cmd: 'send', profile: 'p', cwd: '/tmp', mode: 'default', text: 'bash echo hi' });
  const card = await s.next((e) => e.event === 'permission');
  assert.equal(card.critical, null);
  s.send({ cmd: 'decide', profile: 'p', id: card.id, allow: true });
  assert.equal((await s.next((e) => e.event === 'text')).text, 'allowed');
  await s.stop();
});

test('guardrails: the reviewer and QA cannot edit code, the researcher cannot run writes', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  s.send({ cmd: 'send', profile: '/w#pridira#1', cwd: '/w', role: 'pridira', text: 'edit /w/src/app.ts' });
  assert.match((await s.next((e) => e.event === 'text' && e.profile === '/w#pridira#1')).text, /hook deny: Придира: роль не правит код/);
  s.send({ cmd: 'send', profile: '/w#pridira#2', cwd: '/w', role: 'pridira', instance: 2, text: 'edit /w/reviews/pr-1-review.md' });
  assert.equal((await s.next((e) => e.event === 'text' && e.profile === '/w#pridira#2')).text, 'allowed');
  s.send({ cmd: 'send', profile: '/w#bagoed#1', cwd: '/w', role: 'bagoed', text: 'bash git commit -am fix' });
  assert.match((await s.next((e) => e.event === 'text' && e.profile === '/w#bagoed#1')).text, /hook deny: Багоед/);
  s.send({ cmd: 'send', profile: '/w#sherlock#1', cwd: '/w', role: 'sherlock', text: 'bash echo note > notes.md' });
  assert.match((await s.next((e) => e.event === 'text' && e.profile === '/w#sherlock#1')).text, /hook deny: Шерлок: роль только читает/);
  await s.stop();
});

test('ask_role: the question and the answer show in the overlay, the answer goes back to the asker, consults cannot ask further', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  const p = '/tmp#kodzilla#1';
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', role: 'kodzilla', text: 'consult pridira is the diff ok?' });
  const asking = await s.next((e) => e.event === 'consult' && e.status === 'asking');
  assert.equal(asking.profile, p);
  assert.equal(asking.from, 'Кодзилла');
  assert.equal(asking.to, 'Придира');
  assert.equal(asking.question, 'is the diff ok?');
  const cs = await s.next((e) => e.event === 'consult_session');
  assert.deepEqual([cs.id, cs.sessionId, cs.role], [asking.id, 'fake-consult', 'pridira']);
  const act = await s.next((e) => e.event === 'consult_activity');
  assert.equal(act.id, asking.id);
  const answered = await s.next((e) => e.event === 'consult' && e.status === 'answered');
  assert.match(answered.answer, /answer in \/tmp; mcp=\[\]; consulted=true/);
  const back = await s.next((e) => e.event === 'text' && e.text.startsWith('tool said:'));
  assert.match(back.text, /Придира \(ревьюер\) отвечает:/);
  // No asking yourself, no unknown roles.
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', role: 'kodzilla', text: 'consult kodzilla anything' });
  assert.match((await s.next((e) => e.event === 'text' && e.text.startsWith('tool said:'))).text, /Свою роль спрашивать нельзя/);
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', role: 'kodzilla', text: 'consult nobody anything' });
  assert.match((await s.next((e) => e.event === 'text' && e.text.startsWith('tool said:'))).text, /Роли «nobody» нет/);
  await s.stop();
});

test('ask_role: at most four consults per turn', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  const p = '/tmp#kodzilla#1';
  for (let i = 0; i < 5; i++) s.send({ cmd: 'send', profile: p, cwd: '/tmp', role: 'kodzilla', text: 'consult sherlock q' + i });
  const said = [];
  for (let i = 0; i < 5; i++) said.push((await s.next((e) => e.event === 'text' && e.text.startsWith('tool said:'), 8000)).text);
  // Queued messages are separate turns: the limit resets per turn.
  assert.equal(said.filter((t) => /Лимит/.test(t)).length, 0);
  await s.stop();
});

test('a second developer in a git repository gets its own worktree and branch', async () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'csa-repo-')));
  const repo = join(root, 'repo');
  mkdirSync(join(repo, 'app'), { recursive: true });
  writeFileSync(join(repo, 'app/README.md'), 'hi\n');
  execFileSync('git', ['init', '-q', repo]);
  execFileSync('git', ['-C', repo, '-c', 'user.email=t@t', '-c', 'user.name=t', 'add', '.']);
  execFileSync('git', ['-C', repo, '-c', 'user.email=t@t', '-c', 'user.name=t', 'commit', '-qm', 'init']);
  const wts = join(root, 'worktrees');
  const s = startSidecar({ CSA_WORKTREES_DIR: wts });
  await s.next((e) => e.event === 'ready');
  const project = join(repo, 'app');
  s.send({ cmd: 'send', profile: `${project}#kodzilla#1`, cwd: project, role: 'kodzilla', instance: 1, text: 'options?' });
  const one = JSON.parse((await s.next((e) => e.event === 'text' && e.profile.endsWith('#1'))).text);
  assert.equal(one.cwd, project);
  s.send({ cmd: 'send', profile: `${project}#kodzilla#2`, cwd: project, role: 'kodzilla', instance: 2, text: 'options?' });
  const wt = await s.next((e) => e.event === 'worktree');
  assert.equal(wt.branch, 'overlay/kodzilla-2');
  assert.ok(wt.path.startsWith(wts) && wt.path.endsWith('/kodzilla-2/app'), wt.path);
  assert.ok(existsSync(join(wt.path, 'README.md')));
  const two = JSON.parse((await s.next((e) => e.event === 'text' && e.profile.endsWith('#2'))).text);
  assert.equal(two.cwd, wt.path);
  assert.match(two.append, /own git worktree/);
  assert.match(execFileSync('git', ['-C', repo, 'worktree', 'list'], { encoding: 'utf8' }), /overlay\/kodzilla-2/);
  // Asked again (an app restart), the same worktree is reused.
  await s.stop();
  const s2 = startSidecar({ CSA_WORKTREES_DIR: wts });
  await s2.next((e) => e.event === 'ready');
  s2.send({ cmd: 'send', profile: `${project}#kodzilla#2`, cwd: project, role: 'kodzilla', instance: 2, text: 'hi' });
  const again = await s2.next((e) => e.event === 'worktree');
  assert.equal(again.created, false);
  assert.equal(again.path, wt.path);
  await s2.stop();
});

test('meta, model and mode switches, history and loading a past session', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  const p = '/tmp#none#1';
  s.send({ cmd: 'meta', profile: p, cwd: '/tmp' });
  const meta = await s.next((e) => e.event === 'meta' && e.commands);
  assert.deepEqual(meta.commands.map((c) => c.name), ['compact', 'review']);
  assert.equal(meta.models[1].value, 'haiku');
  assert.equal(meta.mode, 'auto');
  s.send({ cmd: 'set_model', profile: p, model: 'haiku' });
  assert.equal((await s.next((e) => e.event === 'meta' && e.model === 'haiku')).mode, 'auto');
  s.send({ cmd: 'set_mode', profile: p, mode: 'plan' });
  assert.equal((await s.next((e) => e.event === 'meta' && e.mode === 'plan')).model, 'haiku');
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', text: 'options?' });
  const seen = JSON.parse((await s.next((e) => e.event === 'text')).text);
  assert.deepEqual(seen.calls, [['setModel', 'haiku'], ['setPermissionMode', 'plan']]);
  s.send({ cmd: 'history', profile: p, cwd: '/tmp' });
  const h = await s.next((e) => e.event === 'history');
  assert.equal(h.sessions[0].id, 'old-1');
  assert.match(h.sessions[0].title, /Earlier work/);
  s.send({ cmd: 'load', profile: p, cwd: '/tmp', sessionId: 'old-1' });
  const t = await s.next((e) => e.event === 'transcript');
  assert.deepEqual(t.messages, [{ role: 'user', text: 'hello from old-1' }, { role: 'agent', text: 'hi back' }]);
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', text: 'options?' });
  const resumed = JSON.parse((await s.next((e) => e.event === 'text' && e.text.startsWith('{'))).text);
  assert.equal(resumed.resume, 'old-1');
  await s.stop();
});

test('attachments: images go as image blocks, other files by path', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'csa-att-'));
  const png = join(dir, 'shot.png');
  writeFileSync(png, Buffer.from('89504e470d0a1a0a', 'hex'));
  const log = join(dir, 'build.log');
  writeFileSync(log, 'error at line 3\n');
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  s.send({ cmd: 'send', profile: 'p', cwd: '/tmp', text: 'options?', attachments: [{ path: png }, { path: log }, { path: '/nope.png' }] });
  const seen = JSON.parse((await s.next((e) => e.event === 'text')).text);
  assert.deepEqual(seen.kinds, ['text', 'image']);
  assert.ok(seen.text.includes(log), 'the log goes by path');
  assert.ok(!seen.text.includes('/nope.png'), 'missing files are dropped');
  await s.stop();
});

test('AskUserQuestion: answers go back as updatedInput.answers; bad lines are ignored; closing stdin ends the process', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  s.send({ cmd: 'send', profile: 'p', cwd: '/tmp', text: 'ask' });
  const q = await s.next((e) => e.event === 'question');
  assert.equal(q.questions[0].options[1].label, 'B');
  s.send({ cmd: 'decide', profile: 'p', id: q.id, allow: true, answers: { 'Which?': 'B' } });
  assert.equal((await s.next((e) => e.event === 'text')).text, 'answers: {"Which?":"B"}');
  s.send({ cmd: 'send', profile: 'x', text: 'no cwd' });
  s.send({ cmd: 'set_mode', profile: 'p', mode: 'yolo' });
  s.child.stdin.end();
  assert.equal(await new Promise((r) => s.child.on('exit', r)), 0);
});

// Regression tests for the independent edge-case review.

test('an unknown role is refused instead of running without limits; instance is clamped', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  s.send({ cmd: 'send', profile: '/tmp#my_reader#1', cwd: '/tmp', role: 'my_reader', text: 'edit /tmp/src/app.ts' });
  const err = await s.next((e) => e.event === 'error');
  assert.match(err.message, /роль «my_reader» не найдена/);
  await new Promise((r) => setTimeout(r, 150));
  assert.equal(s.events.filter((e) => e.event === 'text').length, 0);
  await s.stop();
});

test('a consultant does not edit code and is not looser than the asker', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  s.send({ cmd: 'send', profile: '/w#none#1', cwd: '/w', role: 'none', mode: 'default', text: 'consult kodzilla try-edit' });
  const answered = await s.next((e) => e.event === 'consult' && e.status === 'answered');
  assert.match(answered.answer, /edit hook deny: Кодзилла: роль не правит код/);
  assert.match(answered.answer, /mode=plan/);
  await s.stop();
});

test('reset during a consult: nothing from the old consult arrives afterwards', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  const p = '/tmp#kodzilla#1';
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', role: 'kodzilla', text: 'consult sherlock slow question' });
  await s.next((e) => e.event === 'consult_activity');
  s.send({ cmd: 'reset', profile: p });
  const closed = await s.next((e) => e.event === 'closed');
  const at = s.events.indexOf(closed);
  await new Promise((r) => setTimeout(r, 700));
  const after = s.events.slice(at + 1).filter((e) => e.profile === p);
  assert.deepEqual(after.map((e) => e.event), [], JSON.stringify(after.slice(0, 3)));
  await s.stop();
});

test('a saved session that no longer exists is forgotten, not retried forever', async () => {
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  const p = '/tmp#none#1';
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', resume: 'missing', text: 'hi' });
  await s.next((e) => e.event === 'forget');
  const r = await s.next((e) => e.event === 'result');
  assert.equal(r.ok, false);
  assert.equal(r.sessionId, null);
  assert.match(r.error, /не найдена/);
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', text: 'options?' });
  const seen = JSON.parse((await s.next((e) => e.event === 'text' && e.text.startsWith('{'))).text);
  assert.equal(seen.resume, null);
  s.send({ cmd: 'load', profile: p, cwd: '/tmp', sessionId: 'empty' });
  await s.next((e) => e.event === 'forget');
  assert.match((await s.next((e) => e.event === 'notice')).text, /не найдена или пуста/);
  await s.stop();
});

test('worktrees: untracked subfolder and a branch checked out elsewhere are told, not silently shared', async () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'csa-repo2-')));
  const repo = join(root, 'repo');
  mkdirSync(join(repo, 'newpkg'), { recursive: true });
  writeFileSync(join(repo, 'README.md'), 'hi\n');
  execFileSync('git', ['init', '-q', repo]);
  execFileSync('git', ['-C', repo, '-c', 'user.email=t@t', '-c', 'user.name=t', 'add', 'README.md']);
  execFileSync('git', ['-C', repo, '-c', 'user.email=t@t', '-c', 'user.name=t', 'commit', '-qm', 'init']);
  writeFileSync(join(repo, 'newpkg/a.txt'), 'untracked\n');
  const s = startSidecar({ CSA_WORKTREES_DIR: join(root, 'wt') });
  await s.next((e) => e.event === 'ready');
  const sub = join(repo, 'newpkg');
  s.send({ cmd: 'send', profile: `${sub}#kodzilla#2`, cwd: sub, role: 'kodzilla', instance: 2, text: 'options?' });
  assert.match((await s.next((e) => e.event === 'notice')).text, /общей папке.*подпапка newpkg не в git/);
  assert.equal(JSON.parse((await s.next((e) => e.event === 'text')).text).cwd, sub);
  // The branch overlay/kodzilla-3 is checked out in the main checkout: the agent gets overlay/kodzilla-3-2.
  execFileSync('git', ['-C', repo, 'checkout', '-qb', 'overlay/kodzilla-3']);
  s.send({ cmd: 'send', profile: `${repo}#kodzilla#99`, cwd: repo, role: 'kodzilla', instance: 99, text: 'options?' });
  const wt = await s.next((e) => e.event === 'worktree');
  assert.equal(wt.branch, 'overlay/kodzilla-3-2');
  assert.match(wt.path, /kodzilla-3$/);
  assert.match((await s.next((e) => e.event === 'notice')).text, /незакоммиченных изменений/);
  await s.stop();
});

test('a folder named like a picture goes by path instead of dropping the message', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'csa-att2-'));
  mkdirSync(join(dir, 'x.png'));
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  s.send({ cmd: 'send', profile: 'p', cwd: '/tmp', text: 'options?', attachments: [{ path: join(dir, 'x.png') }] });
  const seen = JSON.parse((await s.next((e) => e.event === 'text')).text);
  assert.ok(seen.text.includes('x.png'));
  await s.stop();
});

test('a reset is confirmed with closed reset:true ahead of a send that follows it at once', async () => {
  // The dispatcher's --new resets and sends in one go: the app must be able
  // to tell this "closed" from a session that ended under a running turn.
  const s = startSidecar();
  await s.next((e) => e.event === 'ready');
  const p = '/tmp#none#1';
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', text: 'first' });
  await s.next((e) => e.event === 'session' && e.profile === p);
  await s.next((e) => e.event === 'result' && e.profile === p);
  s.send({ cmd: 'reset', profile: p });
  s.send({ cmd: 'send', profile: p, cwd: '/tmp', text: 'second' });
  const closed = await s.next((e) => e.event === 'closed' && e.profile === p);
  assert.equal(closed.reset, true);
  const text = await s.next((e) => e.event === 'text' && e.profile === p && e.text === 'echo: second');
  assert.ok(s.events.indexOf(closed) < s.events.indexOf(text));
  const r = await s.next((e) => e.event === 'result' && e.profile === p);
  assert.equal(r.ok, true);
  // Nothing else closed the new conversation.
  assert.equal(s.events.filter((e) => e.event === 'closed' && e.profile === p).length, 1);
  await s.stop();
});
