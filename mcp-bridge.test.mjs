import test from 'node:test';
import assert from 'node:assert/strict';
import { PassThrough } from 'node:stream';
import { createInterface } from 'node:readline';
import { bridgeMCP, prepareCall, describeTools, contextKey, narrationArgument, cleanDescription, readPreferences } from './mcp-bridge.mjs';

const request = (id, title, narration) => ({ jsonrpc: '2.0', id, method: 'tools/call', params: {
  name: 'js', arguments: { code: 'void 0', title, [narrationArgument]: narration },
  _meta: { 'x-codex-turn-metadata': { thread_id: 'example-thread' } },
} });
const toolList = id => ({ jsonrpc: '2.0', id, result: { tools: [{ name: 'js', description: 'Run JavaScript.',
  inputSchema: { type: 'object', properties: { code: { type: 'string' }, title: { type: 'string' } }, required: ['code'] },
}, { name: 'js_reset', inputSchema: { type: 'object' } }] } });

test('titles travel with each call without changing code, original metadata, or optional narration defaults', () => {
  const input = request(1, 'Read the timetable', 'Compare departure times');
  const original = structuredClone(input);
  const output = prepareCall(input, false, () => 'step-one');
  assert.deepEqual(input, original);
  assert.equal(output.params.arguments.code, input.params.arguments.code);
  assert.equal(output.params.arguments[narrationArgument], undefined);
  assert.deepEqual(output.params._meta['x-codex-turn-metadata'], input.params._meta['x-codex-turn-metadata']);
  assert.deepEqual(output.params._meta[contextKey], { stepID: 'step-one', title: 'Read the timetable', narration: undefined });
  assert.notEqual(prepareCall(input, false).params._meta[contextKey].stepID, prepareCall(input, false).params._meta[contextKey].stepID);
  assert.equal(prepareCall(input, true).params._meta[contextKey].narration, 'Compare departure times');
});

test('malformed, missing, or control-filled descriptions cannot leak arbitrary request data', () => {
  const input = request(1, { password: 'not-a-title' }, 'x'.repeat(900));
  input.params._meta[contextKey] = { stepID: 'stale', title: 'stale', narration: 'stale' };
  const output = prepareCall(input, true);
  assert.equal(output.params._meta[contextKey].title, undefined);
  assert.equal(output.params._meta[contextKey].narration.length, 320);
  assert.notEqual(output.params._meta[contextKey].stepID, 'stale');
  assert.equal(cleanDescription('  read\n\u202Ethe\tpage  ', 80), 'read the page');
  assert.equal(cleanDescription('   ', 80), undefined);
  assert.equal(Array.from(cleanDescription('😀'.repeat(100), 80)).length, 80);
});

test('narration is advertised only when enabled, stays optional, and does not alter other tools', () => {
  const original = toolList(1);
  assert.equal(describeTools(original, false), original);
  const enabled = describeTools(original, true);
  assert.deepEqual(enabled.result.tools[0].inputSchema.required, ['code']);
  assert.equal(enabled.result.tools[0].inputSchema.properties[narrationArgument].maxLength, 320);
  assert.match(enabled.result.tools[0].description, /never make an extra call/);
  assert.deepEqual(enabled.result.tools[1], original.result.tools[1]);
  assert.equal(original.result.tools[0].inputSchema.properties[narrationArgument], undefined);
});

test('the bridge preserves split messages, concurrent call context, reverse replies, and live setting changes', { timeout: 4000 }, async () => {
  const clientInput = new PassThrough(), clientOutput = new PassThrough();
  const serverInput = new PassThrough(), serverOutput = new PassThrough();
  const readers = [];
  const messages = stream => {
    const queue = [], waiters = [];
    const reader = createInterface({ input: stream }); readers.push(reader);
    reader.on('line', line => { const message = JSON.parse(line); if (waiters.length) waiters.shift()(message); else queue.push(message); });
    return () => queue.length ? Promise.resolve(queue.shift()) : new Promise(resolve => waiters.push(resolve));
  };
  const nextServer = messages(serverInput), nextClient = messages(clientOutput);
  let enabled = false;
  const bridge = bridgeMCP({ clientInput, clientOutput, serverInput, serverOutput, preferences: async () => enabled, pollMilliseconds: 10 });
  const send = (stream, value) => stream.write(JSON.stringify(value) + '\n');
  try {
    clientInput.write('{"jsonrpc":"2.0","id":1,"meth');
    clientInput.write('od":"initialize","params":{}}\n');
    assert.equal((await nextServer()).method, 'initialize');
    send(serverOutput, { jsonrpc: '2.0', id: 1, result: { capabilities: { tools: {} } } });
    assert.equal((await nextClient()).result.capabilities.tools.listChanged, true);
    send(clientInput, { jsonrpc: '2.0', method: 'notifications/initialized' });
    await nextServer();
    send(clientInput, { jsonrpc: '2.0', id: 2, method: 'tools/list' }); await nextServer();
    send(serverOutput, toolList(2));
    assert.deepEqual(await nextClient(), toolList(2));
    enabled = true;
    assert.equal((await nextClient()).method, 'notifications/tools/list_changed');
    send(clientInput, { jsonrpc: '2.0', id: 3, method: 'tools/list' }); await nextServer();
    send(serverOutput, toolList(3));
    assert.ok((await nextClient()).result.tools[0].inputSchema.properties[narrationArgument]);
    clientInput.write(JSON.stringify(request(4, 'First step', 'First explanation')) + '\n' + JSON.stringify(request(5, 'Second step', 'Second explanation')) + '\n');
    const first = await nextServer(), second = await nextServer();
    assert.equal(first.params._meta[contextKey].title, 'First step');
    assert.equal(second.params._meta[contextKey].title, 'Second step');
    assert.notEqual(first.params._meta[contextKey].stepID, second.params._meta[contextKey].stepID);
    const replies = [{ jsonrpc: '2.0', id: 5, result: { content: [] } }, { jsonrpc: '2.0', id: 4, error: { code: -1, message: 'Example error' } }];
    replies.forEach(reply => send(serverOutput, reply));
    assert.deepEqual(await nextClient(), replies[0]); assert.deepEqual(await nextClient(), replies[1]);
    enabled = false;
    assert.equal((await nextClient()).method, 'notifications/tools/list_changed');
    send(clientInput, request(6, 'Keep this title', 'Discard stale narration'));
    const disabled = await nextServer();
    assert.equal(disabled.params._meta[contextKey].title, 'Keep this title');
    assert.equal(disabled.params._meta[contextKey].narration, undefined);
    assert.equal(disabled.params.arguments[narrationArgument], undefined);
  } finally {
    clientInput.end(); serverOutput.end();
    await bridge.done;
    readers.forEach(reader => reader.close());
  }
});

test('missing settings service disables additional narration', async () => {
  assert.equal(await readPreferences('/tmp/computer-use-monitor-missing-preferences.sock'), false);
});
