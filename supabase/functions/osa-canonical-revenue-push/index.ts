import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import postgres from "npm:postgres@3.4.7";

const SOURCE_PROJECT="pkctqxeydfuiupadaoov";
const INGEST_URL="https://jpnlmpqqtiwisxcsjwbm.supabase.co/functions/v1/osa-revenue-canonical-ingest";
const KEY_NAME="OSA_INTERNAL_SIGN_PRIVATE_KEY_OMAR_OSA";

function b64(bytes:Uint8Array){
  let s=""; for(const b of bytes) s+=String.fromCharCode(b); return btoa(s);
}
function unb64(s:string){
  const cleaned=s.replace(/-----BEGIN [^-]+-----|-----END [^-]+-----|\s+/g,"");
  const bin=atob(cleaned); return Uint8Array.from(bin,c=>c.charCodeAt(0));
}
function json(data:unknown,status=200){
  return new Response(JSON.stringify(data),{status,headers:{"content-type":"application/json","cache-control":"no-store"}});
}

Deno.serve(async(req:Request)=>{
  if(req.method!=="POST") return json({ok:false,error:"method_not_allowed"},405);
  const dbUrl=Deno.env.get("SUPABASE_DB_URL");
  if(!dbUrl) return json({ok:false,error:"database_unavailable"},500);
  const sql=postgres(dbUrl,{prepare:false,max:1});
  try{
    const gate=await sql`
      insert into public.system_runs(name,last_run_at)
      values ('canonical_revenue_push',now())
      on conflict(name) do update set last_run_at=excluded.last_run_at
        where public.system_runs.last_run_at < now()-interval '5 minutes'
      returning last_run_at
    `;
    if(!gate.length) return json({ok:true,pushed:false,reason:"cooldown"});

    const rows=await sql`
      with direct as (
        select distinct o.id,o.amount_usd,o.tx_hash,o.verified_at,e.created_at
        from public.payment_events e
        join public.osa_crypto_orders o on o.tx_hash=e.payment_id and o.status='verified'
        where e.provider='direct_usdc' and e.payment_id is not null
          and coalesce(e.credits_delta,0)>0 and e.status in ('fulfilled','pending_claim')
      ),
      x402 as (
        select id,price_usd,settlement_tx,created_at
        from public.osa_x402_fulfillments
        where environment='mainnet' and settlement_tx is not null
          and coalesce((metadata->>'settlement_success')::boolean,false)=true
      ),
      marketplace as (
        select id,provider,amount_minor,currency,payment_id,fulfilled_at,created_at,
               coalesce(nullif(raw_payload->>'amount_usd','')::numeric,amount_minor::numeric/100.0) amount_usd
        from public.payment_events
        where provider in ('taskmarket','makefun')
          and event_type='payment.succeeded'
          and status='fulfilled'
          and coalesce(nullif(raw_payload->>'amount_usd','')::numeric,amount_minor::numeric/100.0)>0
          and payment_id is not null
          and coalesce((raw_payload->>'settlement_verified')::boolean,false)=true
          and lower(coalesce(raw_payload->>'environment',''))='mainnet'
          and lower(coalesce(raw_payload->>'sandbox','false'))<>'true'
          and lower(coalesce(raw_payload->>'test','false'))<>'true'
      )
      select
        coalesce((select sum(amount_usd) from direct),0)::text verified_direct_usdc,
        (select count(*) from direct)::int verified_direct_count,
        (select max(coalesce(verified_at,created_at)) from direct) verified_direct_latest,
        coalesce((select sum(price_usd) from x402),0)::text verified_x402,
        (select count(*) from x402)::int verified_x402_count,
        (select max(created_at) from x402) verified_x402_latest,
        coalesce((select sum(amount_usd) from marketplace),0)::text verified_marketplace_usd,
        (select count(*) from marketplace)::int verified_marketplace_count,
        (select max(coalesce(fulfilled_at,created_at)) from marketplace) verified_marketplace_latest,
        (
          coalesce((select sum(amount_usd) from direct),0)
          + coalesce((select sum(price_usd) from x402),0)
          + coalesce((select sum(amount_usd) from marketplace),0)
        )::text verified_external_revenue_usd
    `;
    const r=rows[0];
    const payload={
      project_ref:SOURCE_PROJECT,verified_at:new Date().toISOString(),
      verified_direct_usdc:String(r.verified_direct_usdc??"0"),
      verified_direct_count:Number(r.verified_direct_count??0),
      verified_direct_latest:r.verified_direct_latest?new Date(r.verified_direct_latest).toISOString():null,
      verified_x402:String(r.verified_x402??"0"),
      verified_x402_count:Number(r.verified_x402_count??0),
      verified_x402_latest:r.verified_x402_latest?new Date(r.verified_x402_latest).toISOString():null,
      verified_marketplace_usd:String(r.verified_marketplace_usd??"0"),
      verified_marketplace_count:Number(r.verified_marketplace_count??0),
      verified_marketplace_latest:r.verified_marketplace_latest?new Date(r.verified_marketplace_latest).toISOString():null,
      verified_external_revenue_usd:String(r.verified_external_revenue_usd??"0"),
      recognition_rule:"Only externally verified mainnet settled payment in canonical ledgers counts; sandbox, testnet, tests, simulations, pending submissions, bids, page views and unverified transfers are excluded."
    };
    const secrets=await sql`select decrypted_secret from vault.decrypted_secrets where name=${KEY_NAME} limit 1`;
    const privateMaterial=String(secrets?.[0]?.decrypted_secret||"");
    if(!privateMaterial) return json({ok:false,error:"signing_key_unavailable"},500);
    const privateKey=await crypto.subtle.importKey("pkcs8",unb64(privateMaterial),{name:"Ed25519"},false,["sign"]);
    const payloadJson=JSON.stringify(payload);
    const signature=new Uint8Array(await crypto.subtle.sign({name:"Ed25519"},privateKey,new TextEncoder().encode(payloadJson)));
    const resp=await fetch(INGEST_URL,{method:"POST",headers:{"content-type":"application/json"},
      body:JSON.stringify({payload_json:payloadJson,signature_b64:b64(signature)})});
    return json({ok:resp.ok,pushed:resp.ok,ingest_status:resp.status,verified_at:payload.verified_at},resp.ok?200:502);
  }catch(e){
    return json({ok:false,error:"canonical_push_failed",detail:String((e as Error).message).slice(0,180)},500);
  }finally{ await sql.end({timeout:1}).catch(()=>{}); }
});
