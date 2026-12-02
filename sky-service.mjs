import { pathToFileURL } from 'node:url';
import { createGuardedService } from './guard.mjs';
import { beginAccess } from './guard.mjs';
import { randomUUID } from 'node:crypto';

const original = process.env.ACCESS_BAR_SKY_SERVICE;
if (!original) throw new Error('Computer Use Monitor: the original computer-use service is not configured.');
const service = await import(pathToFileURL(original).href);
const guarded = createGuardedService(service.handleRpc);
let registration;
export async function handleRpc(request) {
  registration ??= beginAccess({kind:'client', id:randomUUID(), source:process.env.COMPUTER_USE_MONITOR_SOURCE || 'Codex computer use'}, undefined, () => { registration = undefined; })
    .catch(error => { registration = undefined; throw error; });
  await registration;
  return guarded(request);
}
