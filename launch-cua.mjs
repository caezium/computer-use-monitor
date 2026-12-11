import { readFileSync, readdirSync, existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn, execFileSync } from 'node:child_process';
import net from 'node:net';
import { bridgeMCP, readPreferences } from './mcp-bridge.mjs';

const home = homedir();
const root = dirname(fileURLToPath(import.meta.url));
const cache = join(home, '.codex/plugins/cache/openai-bundled/unified-computer-use');
const versions = existsSync(cache) ? readdirSync(cache).sort((a,b) => b.localeCompare(a, undefined, { numeric: true })) : [];
const manifest = versions.map(v => join(cache, v, '.mcp.json')).find(existsSync);
if (!manifest) throw new Error('Install Computer Use in ChatGPT before starting Computer Use Monitor.');
const config = JSON.parse(readFileSync(manifest, 'utf8')).mcpServers.cua_repl;
const env = { ...process.env, ...config.env };
const modules = env.NODE_REPL_NODE_MODULE_DIRS.split(':')[0];
const skyPackage = join(modules, '@oai/sky');
const pkg = JSON.parse(readFileSync(join(skyPackage, 'package.json'), 'utf8'));
env.ACCESS_BAR_SKY_SERVICE = join(skyPackage, pkg.exports['./service']);
env.NODE_REPL_TRUSTED_SERVICES = JSON.stringify({
  ...JSON.parse(env.NODE_REPL_TRUSTED_SERVICES || '{}'),
  sky: join(root, 'sky-service.mjs'),
});
env.NODE_REPL_TRUSTED_CODE_PATHS = [env.NODE_REPL_TRUSTED_CODE_PATHS, root].filter(Boolean).join(':');
const bundledApp = join(root, '../../..');
const app = existsSync(join(bundledApp, 'Contents/Info.plist')) ? bundledApp : join(home, 'Applications', 'Computer Use Monitor.app');
const monitorSocket = join(home, 'Library/Application Support/AccessBar/control.sock');
const monitorIsReady = () => new Promise(resolve => {
  const socket = net.createConnection(monitorSocket);
  socket.once('connect', () => { socket.end(); resolve(true); });
  socket.once('error', () => { socket.destroy(); resolve(false); });
});
if (!await monitorIsReady()) execFileSync('/usr/bin/open', ['-g', app], { stdio: 'ignore' });
const deadline = Date.now() + 5000;
let ready = false;
while (!ready && Date.now() < deadline) {
  ready = await monitorIsReady();
  if (!ready) await new Promise(resolve => setTimeout(resolve, 100));
}
if (!ready) throw new Error('Computer Use Monitor did not start; computer use remains unavailable.');
const child = spawn(config.command, config.args, { env, stdio: ['pipe', 'pipe', 'inherit'] });
const bridge = bridgeMCP({ clientInput: process.stdin, clientOutput: process.stdout,
  serverInput: child.stdin, serverOutput: child.stdout, preferences: () => readPreferences(monitorSocket) });
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, () => child.kill(signal));
child.on('close', code => { process.stdin.destroy(); process.exitCode = code ?? 1; });
child.on('error', error => { console.error(error.message); bridge.stop(); process.stdin.destroy(); process.exitCode = 1; });
bridge.done.catch(error => { console.error(error.message); child.kill(); process.stdin.destroy(); process.exitCode = 1; });
