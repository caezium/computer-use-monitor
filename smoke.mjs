import { spawn } from 'node:child_process';
import { homedir } from 'node:os';
import { join } from 'node:path';
import net from 'node:net';
import assert from 'node:assert/strict';
const app = process.argv[2] || join(homedir(), 'Applications/Computer Use Monitor.app');
const child = spawn('/Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node', [join(app, 'Contents/Resources/runtime/launch-cua.mjs')], {stdio:['pipe','pipe','pipe']});
let buffer='', serial=0;
const pending=new Map();
child.stdout.on('data',chunk=>{
  buffer+=chunk;
  for(let n;(n=buffer.indexOf('\n'))>=0;){
    const line=buffer.slice(0,n);buffer=buffer.slice(n+1);
    try {const m=JSON.parse(line);const p=pending.get(m.id);if(p){pending.delete(m.id);m.error?p.reject(m.error):p.resolve(m.result);}}
    catch{}
  }
});
child.stderr.on('data',chunk=>process.stderr.write(chunk));
const call=(method,params)=>new Promise((resolve,reject)=>{
  const id=++serial;pending.set(id,{resolve,reject});child.stdin.write(JSON.stringify({jsonrpc:'2.0',id,method,params})+'\n');
});
const timer=setTimeout(()=>{console.error('MCP smoke test timed out');child.kill();process.exit(1);},25000);
try {
  const init=await call('initialize',{protocolVersion:'2024-11-05',capabilities:{},clientInfo:{name:'accessbar-smoke',version:'1'}});
  child.stdin.write(JSON.stringify({jsonrpc:'2.0',method:'notifications/initialized'})+'\n');
  const list=await call('tools/list',{});
  console.log('Tools:',list.tools.map(t=>t.name).join(', '));
  const tool=list.tools.find(t=>t.name==='js');
  if(!tool) throw new Error('No js tool');
  const code='nodeRepl.write({ ready: typeof cua.getApp === "function", monitorTitle: nodeRepl.requestMeta?.["computer-use-monitor"]?.title });';
  const result=await call('tools/call',{name:'js',arguments:{code,title:'Check Computer Use Monitor runtime'}});
  for(const c of result.content??[]) if(c.type==='text') {
    console.log(c.text.slice(-200));
  }
  assert.ok(result.content.some(c => c.type === 'text' && c.text.includes("monitorTitle: 'Check Computer Use Monitor runtime'")), 'The launcher must preserve the tool title in runtime metadata');
  const status=await new Promise((resolve,reject)=>{
    const socket=net.createConnection(join(homedir(),'Library/Application Support/AccessBar/control.sock'));
    let buffer='';socket.on('error',reject);socket.once('connect',()=>socket.write('{"kind":"status"}\n'));
    socket.on('data',chunk=>{buffer+=chunk;if(buffer.includes('\n')){socket.end();resolve(JSON.parse(buffer.split('\n')[0]));}});
  });
  assert.ok(status.monitoredSessions>0,'The instrumented runtime must register with Computer Use Monitor');
  console.log('Instrumented runtime registered with Computer Use Monitor.');
  if(result.isError) process.exitCode=1;
} finally { clearTimeout(timer);child.stdin.end();child.kill(); }
