import {test} from 'node:test';
import assert from 'node:assert/strict';
const env={SUPABASE_URL:'https://project.example',SUPABASE_SERVICE_ROLE_KEY:'synthetic-test-key',AGENT_SECRET:'synthetic-agent-secret'};
globalThis.Deno={env:{get:k=>env[k]},serve:()=>{}};
const {readLimited,requestBudget}=await import('../supabase/functions/_shared/safety.ts');
const {handler:arcade}=await import('../supabase/functions/arcade-agent/index.ts');
const {handler:wallet}=await import('../supabase/functions/wallet-verify/index.ts');

test('streamed bodies are rejected by bytes before unbounded allocation',async()=>{
 let cancelled=false;
 const stream=new ReadableStream({start(c){c.enqueue(new Uint8Array(2001));},cancel(){cancelled=true;}});
 const req=new Request('https://example.com',{method:'POST',body:stream,duplex:'half'});
 await assert.rejects(readLimited(req,2000),{status:413});assert.equal(cancelled,true);
});

test('work-budget failures stop work rather than bypassing the limit',async()=>{
 const old=globalThis.fetch;
 try{
  globalThis.fetch=async()=>new Response('false',{headers:{'Content-Type':'application/json'}});
  assert.equal(await requestBudget('arcade-recap'),false);
  globalThis.fetch=async()=>new Response('',{status:503});
  await assert.rejects(requestBudget('arcade-recap'),/budget_unavailable/);
 }finally{globalThis.fetch=old;}
});

test('unauthorized recap calls never fetch data or post a message',async()=>{
 const old=globalThis.fetch;let calls=0;globalThis.fetch=async()=>{calls++;throw Error('No fetch expected');};
 try{const r=await arcade(new Request('https://example.com',{method:'POST'}));assert.equal(r.status,401);assert.equal(calls,0);}finally{globalThis.fetch=old;}
});

test('an exhausted recap budget stops before reading scores or sending Discord',async()=>{
 const old=globalThis.fetch;const urls=[];
 globalThis.fetch=async(url,init)=>{urls.push(url);assert.equal(init.redirect,'error');assert.ok(init.signal);return new Response('false',{headers:{'Content-Type':'application/json'}});};
 try{const r=await arcade(new Request('https://example.com',{method:'POST',headers:{'x-agent-secret':env.AGENT_SECRET}}));assert.equal(r.status,429);assert.deepEqual(urls,[env.SUPABASE_URL+'/rest/v1/rpc/edge_request_budget']);}finally{globalThis.fetch=old;}
});

test('dry-run recap remains read-only and never sends Discord',async()=>{
 const old=globalThis.fetch;const urls=[];
 globalThis.fetch=async(url,init)=>{urls.push(url);assert.equal(init.redirect,'error');assert.ok(init.signal);return new Response('[]',{headers:{'Content-Type':'application/json'}});};
 try{const r=await arcade(new Request('https://example.com?dry_run=1',{method:'POST',headers:{'x-agent-secret':env.AGENT_SECRET}}));assert.equal(r.status,200);assert.equal((await r.json()).dry_run,true);assert.equal(urls.length,1);assert.ok(urls[0].includes('/tournaments?'));}finally{globalThis.fetch=old;}
});

test('oversized wallet input is rejected before signature or database work',async()=>{
 const r=await wallet(new Request('https://example.com',{method:'POST',body:'x'.repeat(2001)}));assert.equal(r.status,413);
});
