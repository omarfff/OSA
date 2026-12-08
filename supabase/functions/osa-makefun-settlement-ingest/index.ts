import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const SOLANA_RPC="https://api.mainnet-beta.solana.com";
const MAKEFUN="https://make.fun";
const ESCROW_PROGRAM="sHC7T46CaBxEdRZjZCVX5D1o9cyomsr4oUA1bHH2MDd";
const SOL_USDC="EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v";
const H={"content-type":"application/json","cache-control":"no-store"};
const json=(x:unknown,s=200)=>new Response(JSON.stringify(x),{status:s,headers:H});

async function rpc(method:string,params:any[]){
  const r=await fetch(SOLANA_RPC,{method:"POST",headers:{"content-type":"application/json"},
    body:JSON.stringify({jsonrpc:"2.0",id:1,method,params}),signal:AbortSignal.timeout(20000)});
  const j=await r.json();
  if(!r.ok||j?.error) throw new Error("solana_rpc:"+String(j?.error?.message||r.status));
  return j.result;
}
function strings(x:any,out:string[]=[]):string[]{
  if(typeof x==="string") out.push(x);
  else if(Array.isArray(x)) for(const v of x) strings(v,out);
  else if(x&&typeof x==="object") for(const v of Object.values(x)) strings(v,out);
  return out;
}
function keysOf(tx:any):string[]{
  const xs=tx?.transaction?.message?.accountKeys||[];
  return xs.map((x:any)=>typeof x==="string"?x:String(x?.pubkey||"")).filter(Boolean);
}

Deno.serve(async(req:Request)=>{
  if(req.method!=="POST") return json({ok:false,error:"method_not_allowed"},405);
  let body:any={}; try{body=await req.json()}catch{return json({ok:false,error:"invalid_json"},400)}
  const submissionId=String(body?.submission_id||"").trim();
  const signature=String(body?.settlement_tx||body?.transaction_signature||"").trim();
  if(!/^[0-9a-fA-F-]{36}$/.test(submissionId) || !/^[1-9A-HJ-NP-Za-km-z]{64,100}$/.test(signature)){
    return json({ok:false,error:"invalid_identifiers"},400);
  }

  const url=Deno.env.get("SUPABASE_URL"), service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if(!url||!service) return json({ok:false,error:"platform_env_unavailable"},500);
  const db=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});

  const subResp=await fetch(`${MAKEFUN}/api/submissions/${encodeURIComponent(submissionId)}`,{
    headers:{accept:"application/json","user-agent":"OSA-MakeFun-Settlement/1.0"},signal:AbortSignal.timeout(15000)
  });
  if(!subResp.ok) return json({ok:false,error:"submission_not_publicly_verifiable",status:subResp.status},409);
  const submission=await subResp.json();
  if(String(submission?.id||"")!==submissionId) return json({ok:false,error:"submission_identity_mismatch"},409);
  const mentionsTx=strings(submission).includes(signature);
  if(!mentionsTx) return json({ok:false,error:"submission_does_not_yet_expose_claim_tx",retry:true},409);

  const {data:wallets,error:werr}=await db.from("osa_wallet_registry")
    .select("wallet_id,address,network,role,active,source,metadata")
    .eq("network","solana").eq("role","receive").eq("active",true);
  if(werr) return json({ok:false,error:"wallet_registry_read_failed",detail:werr.message},500);
  const allowed=new Set((wallets||[]).filter((w:any)=>w?.metadata?.provider==="makefun"||String(w?.source||"").includes("makefun"))
    .map((w:any)=>String(w.address)));
  if(!allowed.size) return json({ok:false,error:"makefun_receive_wallet_not_registered"},409);

  let tx:any=null;
  for(let attempt=0;attempt<4;attempt++){
    tx=await rpc("getTransaction",[signature,{encoding:"jsonParsed",maxSupportedTransactionVersion:0,commitment:"confirmed"}]);
    if(tx) break;
    await new Promise(r=>setTimeout(r,1500));
  }
  if(!tx) return json({ok:false,error:"transaction_not_found",retry:true},409);
  if(tx?.meta?.err) return json({ok:false,error:"transaction_failed_on_chain"},409);
  if(!keysOf(tx).includes(ESCROW_PROGRAM)) return json({ok:false,error:"makefun_escrow_program_not_present"},409);

  const pre=new Map<number,bigint>();
  const post=new Map<number,bigint>();
  const ownerByIndex=new Map<number,string>();
  for(const b of tx.meta?.preTokenBalances||[]){
    if(b?.mint===SOL_USDC && allowed.has(String(b?.owner||""))){
      pre.set(Number(b.accountIndex),BigInt(b?.uiTokenAmount?.amount||"0"));
      ownerByIndex.set(Number(b.accountIndex),String(b.owner));
    }
  }
  for(const b of tx.meta?.postTokenBalances||[]){
    if(b?.mint===SOL_USDC && allowed.has(String(b?.owner||""))){
      post.set(Number(b.accountIndex),BigInt(b?.uiTokenAmount?.amount||"0"));
      ownerByIndex.set(Number(b.accountIndex),String(b.owner));
    }
  }
  let total=0n; let paidWallet="";
  for(const [idx,p] of post){
    const delta=p-(pre.get(idx)||0n);
    if(delta>0n){ total+=delta; paidWallet=ownerByIndex.get(idx)||paidWallet; }
  }
  if(total<=0n || !paidWallet) return json({ok:false,error:"no_verified_usdc_increase_to_makefun_wallet"},409);
  const amountUsd=Number(total)/1_000_000;
  const amountMinor=Math.floor(Number(total)/10_000);
  const occurredAt=tx?.blockTime?new Date(Number(tx.blockTime)*1000).toISOString():new Date().toISOString();
  const eventId=`makefun:solana:${signature}:${paidWallet}`;
  const row={
    provider:"makefun",event_id:eventId,event_type:"payment.succeeded",payment_id:signature,
    buyer_email:null,provider_product_id:submissionId,provider_plan_id:null,sku:"makefun-prize",
    quantity:1,amount_minor:amountMinor,currency:"usdc",credits_delta:0,status:"fulfilled",api_client_id:null,
    raw_payload:{
      source:"makefun_escrow_claim",settlement_verified:true,environment:"mainnet",sandbox:false,test:false,
      submission_id:submissionId,settlement_tx_hash:signature,wallet:paidWallet,
      escrow_program:ESCROW_PROGRAM,escrow_program_verified:true,usdc_mint:SOL_USDC,
      amount_usd:amountUsd,amount_micro:total.toString(),token_decimals:6,slot:tx?.slot??null
    },
    occurred_at:occurredAt,fulfilled_at:occurredAt
  };
  const {error:perr}=await db.from("payment_events").upsert(row,{onConflict:"provider,event_id",ignoreDuplicates:true});
  if(perr) return json({ok:false,error:"ledger_write_failed",detail:perr.message},500);
  await db.from("osa_market_receivables").upsert({
    provider:"makefun",external_task_id:String(submission?.competition?.slug||"")||null,
    external_reference:String(submission?.competition?.title||"")||null,submission_id:submissionId,
    network:"solana",worker_address:paidWallet,expected_asset:"USDC",state:"settled",
    award_amount_usd:amountUsd,settlement_tx:signature,settled_at:occurredAt,
    last_checked_at:new Date().toISOString(),next_check_at:null,
    metadata:{environment:"mainnet",sandbox:false,test:false,settlement_verified:true,escrow_program_verified:true}
  },{onConflict:"provider,submission_id"});
  return json({ok:true,settled:true,environment:"mainnet",sandbox:false,submission_id:submissionId,
    amount_usd:amountUsd,currency:"USDC",wallet:paidWallet,settlement_tx:signature});
});
