import { test } from 'node:test';
import assert from 'node:assert/strict';
import { homedir } from 'node:os';
import {
  AsyncQueue, assistantEvents, describeActivity, isToolResult, oneLine, parseCommand,
  permissionDetail, questionsFrom, resultEvent, shortPath,
} from '../lib.mjs';

test('activity line names the tool and its target', () => {
  const cwd = '/work/app';
  assert.equal(describeActivity('Read', { file_path: '/work/app/src/main.js' }, cwd), 'читает src/main.js');
  assert.equal(describeActivity('Edit', { file_path: '/elsewhere/x.txt' }, cwd), 'правит /elsewhere/x.txt');
  assert.equal(describeActivity('Bash', { command: 'npm   test\n--watch' }, cwd), 'запускает: npm test --watch');
  assert.equal(describeActivity('Bash', { command: 'x', description: 'Run the tests' }), 'запускает: Run the tests');
  assert.equal(describeActivity('Grep', { pattern: 'TODO' }), 'ищет «TODO»');
  assert.equal(describeActivity('WebFetch', { url: 'https://example.com/a?b' }), 'открывает example.com');
  assert.equal(describeActivity('mcp__argent__gesture-tap', {}), 'gesture-tap (argent)');
  assert.equal(describeActivity('SomethingNew', {}), 'SomethingNew');
});

test('paths are shortened relative to the project or home', () => {
  assert.equal(shortPath('/p/a/b.txt', '/p'), 'a/b.txt');
  assert.equal(shortPath(homedir() + '/x/y', '/p'), '~/x/y');
  assert.equal(shortPath('/p', '/p'), '/p');
  assert.equal(oneLine('a'.repeat(100), 10), 'aaaaaaaaa…');
});

test('permission detail shows what is being approved', () => {
  assert.equal(permissionDetail('Bash', { command: 'rm -rf build' }), 'rm -rf build');
  assert.equal(permissionDetail('Write', { file_path: '/p/new.txt' }, '/p'), 'new.txt');
  assert.match(permissionDetail('mcp__x__y', { a: 1 }), /"a":1/);
});

test('questions keep labels and descriptions only', () => {
  const qs = questionsFrom({ questions: [{ question: 'Q?', header: 'H', multiSelect: true, options: [{ label: 'A', description: 'd', preview: 'big' }] }] });
  assert.deepEqual(qs, [{ question: 'Q?', header: 'H', multiSelect: true, options: [{ label: 'A', description: 'd' }] }]);
  assert.deepEqual(questionsFrom(null), []);
});

test('assistant messages become text and activity events', () => {
  const main = { parent_tool_use_id: null, message: { content: [
    { type: 'thinking', thinking: '' },
    { type: 'text', text: 'Hello' },
    { type: 'text', text: '   ' },
    { type: 'tool_use', name: 'Read', input: { file_path: '/p/a' } },
  ] } };
  assert.deepEqual(assistantEvents(main, '/p'), [
    { event: 'activity', text: 'думает…' },
    { event: 'text', text: 'Hello' },
    { event: 'activity', text: 'читает a' },
  ]);
  const sub = { parent_tool_use_id: 't1', message: { content: [{ type: 'text', text: 'inner' }, { type: 'tool_use', name: 'Grep', input: { pattern: 'x' } }] } };
  assert.deepEqual(assistantEvents(sub), [{ event: 'activity', text: 'субагент · ищет «x»' }]);
  assert.equal(isToolResult({ parent_tool_use_id: null, message: { content: [{ type: 'tool_result' }] } }), true);
  assert.equal(isToolResult({ parent_tool_use_id: 'x', message: { content: [{ type: 'tool_result' }] } }), false);
});

test('result event reports success and errors', () => {
  assert.deepEqual(resultEvent({ subtype: 'success', is_error: false, result: 'ok', total_cost_usd: 0.5, duration_ms: 10, session_id: 's' }),
    { event: 'result', ok: true, text: 'ok', error: '', costUSD: 0.5, durationMs: 10, sessionId: 's' });
  const err = resultEvent({ subtype: 'error_during_execution', is_error: true, errors: ['boom'] });
  assert.equal(err.ok, false);
  assert.equal(err.error, 'boom');
});

test('commands are validated', () => {
  assert.equal(parseCommand('nope'), null);
  assert.equal(parseCommand('{"cmd":"send","profile":"p","text":"hi"}'), null); // no cwd
  assert.equal(parseCommand('{"cmd":"decide","profile":"p","id":"1"}'), null); // no allow
  assert.equal(parseCommand('{"cmd":"shutdown"}').cmd, 'shutdown');
  assert.equal(parseCommand('{"cmd":"send","profile":"p","cwd":"/x","text":"hi"}').text, 'hi');
});

test('the queue hands items to a waiting reader and ends on close', async () => {
  const q = new AsyncQueue();
  const it = q[Symbol.asyncIterator]();
  const waiting = it.next();
  q.push(1);
  assert.deepEqual(await waiting, { value: 1, done: false });
  q.push(2);
  assert.deepEqual(await it.next(), { value: 2, done: false });
  q.close();
  assert.equal(q.push(3), false);
  assert.deepEqual(await it.next(), { value: undefined, done: true });
});
