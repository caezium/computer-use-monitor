import net from 'node:net';
import { randomUUID } from 'node:crypto';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { contextKey, cleanDescription } from './mcp-bridge.mjs';

export const socketPath = join(homedir(), 'Library', 'Application Support', 'AccessBar', 'control.sock');

export function describe(request) {
  const arg = request.args?.[0];
  const app = typeof arg?.app === 'string' ? arg.app : 'App inventory';
  const method = request.method || request.type;
  const actions = {
    get_app_state: 'Reading', get_window_state: 'Reading', get_screenshot: 'Capturing screenshot',
    list_apps: 'Listing apps', click: 'Clicking',
    drag: 'Dragging', paste: 'Pasting', press_key: 'Pressing keys', scroll: 'Scrolling',
    select_text: 'Selecting text', set_value: 'Editing', type_text: 'Typing',
    perform_secondary_action: 'Interacting', start_audio_recording: 'Recording audio',
    stop_audio_recording: 'Stopping recording',
  };
  return { app, action: actions[method] || 'Interacting', method };
}

export async function beginAccess(event, path = socketPath, onClose = () => {}) {
  const runtime = globalThis.nodeRepl;
  const native = runtime?.nativePipe?.createConnection;
  let socket;
  try {
    if (native) socket = await native(path);
    else socket = await new Promise((resolve, reject) => {
      const connection = net.createConnection(path);
      connection.once('connect', () => { connection.removeListener('error', reject); resolve(connection); });
      connection.once('error', reject);
    });
  } catch (error) {
    throw new Error('Computer Use Monitor is unavailable. Open Computer Use Monitor before using desktop apps.', { cause: error });
  }
  return new Promise((resolve, reject) => {
    let buffer = '', settled = false;
    const timer = setTimeout(() => fail(), 3000);
    const fail = error => {
      if (!settled) { settled = true; reject(new Error('Computer Use Monitor is unavailable. Open Computer Use Monitor before using desktop apps.' + (error?.code ? ` (${error.code})` : ''), { cause: error })); }
      clearTimeout(timer);
      socket.end();
    };
    socket.on('error', fail);
    socket.on('data', chunk => {
      buffer += Buffer.from(chunk).toString();
      if (buffer.length > 65536) return fail();
      const newline = buffer.indexOf('\n');
      if (newline < 0 || settled) return;
      let response;
      try { response = JSON.parse(buffer.slice(0, newline)); } catch { return fail(); }
      settled = true;
      clearTimeout(timer);
      if (!response.allowed) {
        socket.end();
        reject(new Error('App access is stopped in Computer Use Monitor. Only the user can resume it from the menu bar or activity window.'));
        return;
      }
      resolve(success => {
        try { socket.write(Buffer.from(JSON.stringify({ kind: 'end', id: event.id, success }) + '\n')); socket.end(); } catch {}
      });
    });
    socket.on('close', () => { onClose(); if (!settled) fail(); });
    try { socket.write(Buffer.from(JSON.stringify({ kind: 'begin', ...event }) + '\n')); } catch (error) { fail(error); }
  });
}

export function createGuardedService(invoke, begin = beginAccess) {
  return async request => {
    if (request.type === 'setup') return invoke(request);
    let metadata = globalThis.nodeRepl?.requestMeta?.['x-codex-turn-metadata'];
    if (typeof metadata === 'string') { try { metadata = JSON.parse(metadata); } catch { metadata = undefined; } }
    const context = globalThis.nodeRepl?.requestMeta?.[contextKey];
    const finish = await begin({
      id: randomUUID(), ...describe(request), source: process.env.COMPUTER_USE_MONITOR_SOURCE || 'Codex computer use',
      thread: metadata?.thread_id || metadata?.threadId || metadata?.session_id || '',
      turn: metadata?.turn_id || '',
      stepID: cleanDescription(context?.stepID, 128),
      stepTitle: cleanDescription(context?.title, 80),
      narration: cleanDescription(context?.narration, 320),
    });
    try {
      const result = await invoke(request);
      finish(true);
      return result;
    } catch (error) {
      finish(false);
      throw error;
    }
  };
}
