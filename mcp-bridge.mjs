import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import net from 'node:net';

export const contextKey = 'computer-use-monitor';
export const narrationArgument = 'monitor_narration';

export function cleanDescription(value, limit) {
  if (typeof value !== 'string') return undefined;
  const text = Array.from(value.replace(/[\p{Cc}\p{Cf}]/gu, ' ').replace(/\s+/gu, ' ').trim()).slice(0, limit).join('');
  return text || undefined;
}

export function prepareCall(message, additionalNarration, makeID = randomUUID) {
  if (message.method !== 'tools/call' || message.params?.name !== 'js') return message;
  const args = { ...message.params.arguments };
  const narration = additionalNarration ? cleanDescription(args[narrationArgument], 320) : undefined;
  delete args[narrationArgument];
  return { ...message, params: { ...message.params, arguments: args,
    _meta: { ...message.params._meta, [contextKey]: {
      stepID: makeID(), title: cleanDescription(args.title, 80), narration,
    } },
  } };
}

export function describeTools(message, additionalNarration) {
  if (!additionalNarration || !Array.isArray(message.result?.tools)) return message;
  return { ...message, result: { ...message.result, tools: message.result.tools.map(tool => {
    if (tool.name !== 'js') return tool;
    return { ...tool,
      description: `${tool.description ?? ''}\n\nThe user enabled additional activity narration in Computer Use Monitor. For computer-use steps, include a brief monitor_narration explaining the immediate purpose. Use this existing call; never make an extra call just to narrate. Describe intended work, not an unverified outcome. Omit passwords, typed text, and other sensitive details.`,
      inputSchema: { ...tool.inputSchema, properties: { ...tool.inputSchema?.properties,
        [narrationArgument]: { type: 'string', minLength: 1, maxLength: 320,
          description: 'Brief explanation of this computer-use step for the local activity log. Include only when useful; do not repeat the title or include sensitive content.' },
      } },
    };
  }) } };
}

// Read only the setting; the bridge never needs the activity database or its contents.
export function readPreferences(path) {
  return new Promise(resolve => {
    const socket = net.createConnection(path);
    let buffer = '', settled = false;
    const finish = enabled => {
      if (settled) return;
      settled = true;
      socket.destroy();
      resolve(enabled === true);
    };
    socket.setTimeout(1000, () => finish(false));
    socket.on('error', () => finish(false));
    socket.on('close', () => finish(false));
    socket.on('connect', () => socket.write('{"kind":"preferences"}\n'));
    socket.on('data', chunk => {
      buffer += chunk.toString();
      if (buffer.length > 4096) return finish(false);
      const end = buffer.indexOf('\n');
      if (end < 0) return;
      try { finish(JSON.parse(buffer.slice(0, end)).additionalNarration); }
      catch { finish(false); }
    });
  });
}

export function bridgeMCP({ clientInput, clientOutput, serverInput, serverOutput, preferences, pollMilliseconds = 1000 }) {
  const pending = new Map();
  const incoming = createInterface({ input: clientInput, crlfDelay: Infinity });
  const outgoing = createInterface({ input: serverOutput, crlfDelay: Infinity });
  let initialized = false, enabled, polling = false, stopped = false;
  const write = async (stream, line) => {
    if (!stream.write(line + '\n')) await once(stream, 'drain');
  };
  const currentPreferences = async () => {
    try { return (await preferences()) === true; } catch { return false; }
  };
  const clientPump = (async () => {
    for await (const line of incoming) {
      let message;
      try { message = JSON.parse(line); } catch { await write(serverInput, line); continue; }
      if (message.method === 'notifications/initialized') initialized = true;
      if (message.id !== undefined && ['initialize', 'tools/list'].includes(message.method)) pending.set(message.id, message.method);
      if (message.method === 'tools/call' && message.params?.name === 'js') {
        // Context travels with this invocation, never through a process-wide "current title".
        message = prepareCall(message, await currentPreferences());
        await write(serverInput, JSON.stringify(message));
      } else { await write(serverInput, line); }
    }
    serverInput.end();
  })();
  const serverPump = (async () => {
    for await (const line of outgoing) {
      let message;
      try { message = JSON.parse(line); } catch { await write(clientOutput, line); continue; }
      const method = message.method === undefined ? pending.get(message.id) : undefined;
      if (method) pending.delete(message.id);
      if (method === 'initialize' && message.result) {
        enabled = await currentPreferences();
        message.result.capabilities ??= {};
        message.result.capabilities.tools = { ...message.result.capabilities.tools, listChanged: true };
      } else if (method === 'tools/list' && message.result) {
        enabled = await currentPreferences();
        message = describeTools(message, enabled);
      }
      await write(clientOutput, method ? JSON.stringify(message) : line);
    }
    incoming.close();
  })();
  const timer = setInterval(async () => {
    if (!initialized || polling || stopped) return;
    polling = true;
    try {
      const next = await currentPreferences();
      if (stopped) return;
      const changed = enabled !== undefined && next !== enabled;
      enabled = next;
      if (changed) await write(clientOutput, '{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}');
    } catch { /* The stream owner handles a disconnected client. */ }
    finally { polling = false; }
  }, pollMilliseconds);
  timer.unref();
  const stop = () => { stopped = true; clearInterval(timer); incoming.close(); outgoing.close(); };
  const done = Promise.all([clientPump, serverPump]).finally(stop);
  return { done, stop };
}
