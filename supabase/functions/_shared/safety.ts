// Application work limits do not cap invocations accepted by the hosting layer.
export async function readLimited(req: Request, maximum: number): Promise<string> {
 if(Number(req.headers.get('content-length')||0)>maximum)throw Object.assign(new Error('too_big'),{status:413});
 const reader=req.body?.getReader();if(!reader)return '';
 let size=0;const chunks:Uint8Array[]=[];
 while(true){const {done,value}=await reader.read();if(done)break;size+=value.byteLength;
  if(size>maximum){await reader.cancel();throw Object.assign(new Error('too_big'),{status:413});}chunks.push(value);}
 const bytes=new Uint8Array(size);let offset=0;for(const c of chunks){bytes.set(c,offset);offset+=c.byteLength;}
 return new TextDecoder().decode(bytes);
}

export async function requestBudget(name: string): Promise<boolean> {
 const base=Deno.env.get('SUPABASE_URL');
 let key=Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
 if(!key){try{key=JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS')||'{}').default;}catch{}}
 if(!base||!key)throw Error('budget_unavailable');
 const headers:Record<string,string>={apikey:key,'Content-Type':'application/json'};
 if(key.startsWith('eyJ'))headers.Authorization='Bearer '+key;
 const r=await fetch(base+'/rest/v1/rpc/edge_request_budget',{method:'POST',headers,body:JSON.stringify({p_name:name}),redirect:'error',signal:AbortSignal.timeout(10000)});
 if(!r.ok)throw Error('budget_unavailable');
 return await r.json()===true;
}
