import test from 'node:test';
import assert from 'node:assert/strict';
import net from 'node:net';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { beginAccess, createGuardedService, describe } from './guard.mjs';
import { contextKey } from './mcp-bridge.mjs';

test('overlapping actions retain their own step context and do not record request arguments', async () => {
  const previous = globalThis.nodeRepl;
  const events = [], releases = [];
  const wrapped = createGuardedService(async () => 'ok', async event => {
    events.push(event);
    await new Promise(resolve => releases.push(resolve));
    return () => {};
  });
  try {
    globalThis.nodeRepl = { requestMeta: { [contextKey]: { stepID: 'one', title: 'Read the example', narration: 'Check its heading' } } };
    const first = wrapped({ type: 'execute', method: 'paste', args: [{ app: 'Example', text: 'secret-text' }] });
    globalThis.nodeRepl = { requestMeta: { [contextKey]: { stepID: 'two', title: 'Select a result' } } };
    const second = wrapped({ type: 'execute', method: 'click', args: [{ app: 'Example', x: 10, y: 20 }] });
    releases.reverse().forEach(resolve => resolve());
    await Promise.all([first, second]);
    assert.deepEqual(events.map(event => event.stepID), ['one', 'two']);
    assert.deepEqual(events.map(event => event.stepTitle), ['Read the example', 'Select a result']);
    assert.equal(events[0].narration, 'Check its heading');
    assert.ok(!JSON.stringify(events).includes('secret-text'));
  } finally { globalThis.nodeRepl = previous; }
});

test('only app and action metadata are reported, never input or screen contents', async () => {
  const request = { type:'execute', method:'paste', args:[{ app:'Example App', text:'private input' }] };
  let event, finished;
  const wrapped = createGuardedService(async r => { assert.equal(r,request); return 'private screenshot'; }, async e => { event=e; return ok=>{finished=ok;}; });
  assert.equal(await wrapped(request),'private screenshot');
  assert.equal(event.app,'Example App'); assert.equal(event.action,'Pasting'); assert.equal(finished,true);
  assert.ok(!JSON.stringify(event).includes('private'));
});
test('blocked requests never reach the underlying service', async () => {
  let called=false;
  const wrapped=createGuardedService(async()=>{called=true;},async()=>{throw new Error('Stopped');});
  await assert.rejects(wrapped({type:'execute',method:'click',args:[{app:'Example App'}]}),/Stopped/);
  assert.equal(called,false);
});
test('upstream errors are preserved and access is marked failed', async () => {
  const error=new Error('Permission denied'); let success;
  const wrapped=createGuardedService(async()=>{throw error;},async()=>ok=>{success=ok;});
  await assert.rejects(wrapped({type:'execute',method:'get_app_state',args:[{app:'Example App'}]}),e=>e===error);
  assert.equal(success,false);
});
test('setup is forwarded without reporting access', async () => {
  const wrapped=createGuardedService(async r=>r,async()=>{throw new Error('Unexpected access');});
  assert.deepEqual(await wrapped({type:'setup'}),{type:'setup'});
});
test('inventory is labeled honestly',()=>assert.equal(describe({type:'execute',method:'list_apps',args:[]}).app,'App inventory'));
test('missing companion fails closed',async()=>{
  await assert.rejects(beginAccess({id:'x'},'/tmp/accessbar-does-not-exist.sock'),/unavailable/);
});
test('a wire-level stop response prevents access',async()=>{
  const dir=mkdtempSync(join(tmpdir(),'ab-'));const path=join(dir,'s');
  const server=net.createServer(socket=>socket.once('data',()=>socket.end('{"allowed":false}\n')));
  await new Promise(resolve=>server.listen(path,resolve));
  try {await assert.rejects(beginAccess({id:'x',app:'Example App',action:'Reading'},path),/stopped in Computer Use Monitor/);}
  finally {await new Promise(resolve=>server.close(resolve));rmSync(dir,{recursive:true,force:true});}
});
test('socket handshake survives split responses and sends completion',async()=>{
  const dir=mkdtempSync(join(tmpdir(),'ab-')); const path=join(dir,'s');
  const messages=[]; let complete;
  const done=new Promise(resolve=>{complete=resolve;});
  const server=net.createServer(socket=>{
    let buffer=''; socket.on('data',chunk=>{
      buffer+=chunk;
      for(let n;(n=buffer.indexOf('\n'))>=0;){
        const m=JSON.parse(buffer.slice(0,n));buffer=buffer.slice(n+1);messages.push(m);
        if(m.kind==='begin'){socket.write('{"allow');setImmediate(()=>socket.write('ed":true}\n'));}
        else complete();
      }
    });
  });
  await new Promise(resolve=>server.listen(path,resolve));
  try {const finish=await beginAccess({id:'x',app:'Example App',action:'Reading'},path);finish(true);await done;assert.equal(messages[1].success,true);}
  finally {await new Promise(resolve=>server.close(resolve));rmSync(dir,{recursive:true,force:true});}
});
