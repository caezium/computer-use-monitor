import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readdirSync, readFileSync, mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { spawn } from 'node:child_process';
import { PassThrough } from 'node:stream';
import { createInterface } from 'node:readline';
import { homedir, tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { bridgeMCP, narrationArgument } from './mcp-bridge.mjs';

const cache = join(homedir(), '.codex/plugins/cache/openai-bundled/unified-computer-use');
const runtimeAvailable = existsSync(cache);

test('the installed runtime carries titles and opt-in narration into the trusted guard without computer access',
  { skip: !runtimeAvailable, timeout: 20000 }, async () => {
  const version = readdirSync(cache).sort((a, b) => b.localeCompare(a, undefined, { numeric: true }))[0];
  const config = JSON.parse(readFileSync(join(cache, version, '.mcp.json'), 'utf8')).mcpServers.cua_repl;
  const temporary = mkdtempSync(join(tmpdir(), 'monitor-runtime-test-'));
  const service = join(temporary, 'probe.mjs');
  const project = dirname(fileURLToPath(import.meta.url));
  writeFileSync(service, `import { createGuardedService } from ${JSON.stringify(new URL('./guard.mjs', import.meta.url).href)};
export async function handleRpc(request) {
  let captured;
  const wrapped = createGuardedService(async () => captured, async event => { captured = event; return () => {}; });
  return wrapped(request);
}
`, { mode: 0o600 });
  const env = { ...process.env, ...config.env };
  env.NODE_REPL_TRUSTED_SERVICES = JSON.stringify({ sky: '@oai/sky/service', browser: '@oai/browser-desktop/service',
    ...JSON.parse(env.NODE_REPL_TRUSTED_SERVICES || '{}'), monitor_probe: service });
  env.NODE_REPL_TRUSTED_CODE_PATHS = [env.NODE_REPL_TRUSTED_CODE_PATHS, project, temporary].filter(Boolean).join(':');
  const child = spawn(config.command, config.args, { env, stdio: ['pipe', 'pipe', 'pipe'] });
  child.stderr.resume();
  const clientInput = new PassThrough(), clientOutput = new PassThrough();
  let narration = false, serial = 0;
  const bridge = bridgeMCP({ clientInput, clientOutput, serverInput: child.stdin, serverOutput: child.stdout,
    preferences: async () => narration, pollMilliseconds: 20 });
  const pending = new Map();
  const reader = createInterface({ input: clientOutput });
  reader.on('line', line => {
    const message = JSON.parse(line);
    const resolve = pending.get(message.id);
    if (resolve) { pending.delete(message.id); resolve(message); }
  });
  const call = (method, params) => new Promise(resolve => {
    const id = ++serial; pending.set(id, resolve);
    clientInput.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
  });
  const code = 'nodeRepl.write(JSON.stringify(await nodeRepl.rpc("monitor_probe", {type:"execute",method:"click",args:[{app:"Example",text:"sensitive-input-example"}]})));';
  const invoke = async (title, extra) => {
    const reply = await call('tools/call', { name: 'js', arguments: { code, title, [narrationArgument]: extra } });
    assert.equal(reply.error, undefined);
    assert.ok(!reply.result.isError);
    const text = reply.result.content.filter(part => part.type === 'text').map(part => part.text).join('\n');
    assert.ok(!text.includes('sensitive-input-example'));
    const line = text.split('\n').find(line => line.startsWith('{') && line.includes('"stepID"'));
    assert.ok(line, 'The trusted guard should receive the per-call context');
    return JSON.parse(line);
  };
  try {
    await call('initialize', { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'monitor-test', version: '1' } });
    clientInput.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n');
    const off = await call('tools/list', {});
    assert.equal(off.result.tools.find(tool => tool.name === 'js').inputSchema.properties[narrationArgument], undefined);
    const first = await invoke('Read the first example', 'Do not collect this');
    assert.equal(first.stepTitle, 'Read the first example'); assert.equal(first.narration, undefined);
    narration = true;
    const on = await call('tools/list', {});
    assert.ok(on.result.tools.find(tool => tool.name === 'js').inputSchema.properties[narrationArgument]);
    const second = await invoke('Read the second example', 'Compare the sample headings');
    assert.equal(second.narration, 'Compare the sample headings'); assert.notEqual(first.stepID, second.stepID);
    narration = false;
    const third = await invoke('Keep the third title', 'Reject stale narration');
    assert.equal(third.stepTitle, 'Keep the third title'); assert.equal(third.narration, undefined);
  } finally {
    bridge.stop(); clientInput.end(); child.kill();
    await bridge.done;
    reader.close();
    rmSync(temporary, { recursive: true, force: true });
  }
});
