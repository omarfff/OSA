import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const WORKER="0xCf69718F06dED1e7fEE613d34c3b495389bDAED6".toLowerCase();
const TASKMARKET="https://api.taskmarket.dev";
const MAINNETS=new Map<number,{network:string,currency:string}>([
  [8453,{network:"base",currency:"usdc"}],
  [4217,{network:"tempo",currency:"ousd"}],
]);
const H={"content-type":"application/json","cache-control":"no-store"};
const json=(x:unknown,s=200)=>new Response(JSON.stringify(x),{status:s,headers:H});

function unwrap(x:any){
  return x?.task || x?.data?.task || x?.data || x || {};
}
class HttpStatusError extends Error{
  status:number; retryAfterMs:number;
  constructor(status:number,url:string,retryAfterMs=0){
    super(`http_${status}:${url}`); this.status=status; this.retryAfterMs=retryAfterMs;
  }
}
async function fetchJson(url:string){
  const r=await fetch(url,{headers:{accept:"application/json","user-agent":"OSA-TaskMarket-Settlement-Watch/3.1"},signal:AbortSignal.timeout(15000)});
  if(!r.ok){
    const retry=Number(r.headers.get("retry-after")||"0");
    throw new HttpStatusError(r.status,url,Number.isFinite(retry)&&retry>0?retry*1000:0);
  }
  return await r.json();
}
async function verifySubmission(taskId:string,submissionId:string){
  const body=await fetchJson(`${TASKMARKET}/api/tasks/${encodeURIComponent(taskId)}/submissions?ids=${encodeURIComponent(submissionId)}`);
  const rows=Array.isArray(body)?body:Array.isArray(body?.data)?body.data:Array.isArray(body?.submissions)?body.submissions:[];
  const row=rows.find((x:any)=>String(x?.id||x?.submissionId||x?.submission_id||"")===submissionId) || null;
  const worker=String(row?.workerAddress||row?.worker||row?.address||"").toLowerCase();
  return {row,owned:!!row && worker===WORKER};
}

Deno.serve(async(req:Request)=>{
  if(req.method!=="POST") return json({ok:false,error:"method_not_allowed"},405);
  const url=Deno.env.get("SUPABASE_URL");
  const service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if(!url||!service) return json({ok:false,error:"platform_env_unavailable"},500);
  const db=createClient(url,service,{auth:{persistSession:false,autoRefreshToken:false}});

  let body:any={};
  try{body=await req.json()}catch{}
  if(body?.task_id || body?.submission_id){
    const taskId=String(body?.task_id||"").trim();
    const submissionId=String(body?.submission_id||"").trim();
    if(!/^0x[0-9a-fA-F]{64}$/.test(taskId) || !/^[0-9a-fA-F-]{36}$/.test(submissionId)){
      return json({ok:false,error:"invalid_identifiers"},400);
    }
    try{
      const task=unwrap(await fetchJson(`${TASKMARKET}/api/tasks/${encodeURIComponent(taskId)}`));
      const chainId=Number(task?.chainId);
      const mainnet=MAINNETS.get(chainId);
      if(!mainnet) return json({ok:false,error:"non_mainnet_or_unsupported_chain",chain_id:chainId},409);
      const sub=await verifySubmission(taskId,submissionId);
      if(!sub.owned) return json({ok:false,error:"submission_not_owned_by_osa_worker"},409);
      const {error}=await db.from("osa_market_receivables").upsert({
        provider:"taskmarket",
        external_task_id:taskId,
        external_reference:String(task?.referenceCode||body?.task_reference||"")||null,
        submission_id:submissionId,
        network:mainnet.network,
        worker_address:WORKER,
        expected_asset:mainnet.currency.toUpperCase(),
        state:"awaiting_award",
        last_checked_at:new Date().toISOString(),
        next_check_at:new Date(Date.now()+15*60_000).toISOString(),
        metadata:{source:"verified_taskmarket_submission",chain_id:chainId,environment:"mainnet",sandbox:false,test:false}
      },{onConflict:"provider,submission_id"});
      if(error) return json({ok:false,error:"receivable_upsert_failed",detail:error.message},500);
    }catch(e){
      return json({ok:false,error:"submission_registration_failed",detail:String((e as Error).message).slice(0,200)},502);
    }
  }

  const {data:rows,error:readErr}=await db.from("osa_market_receivables")
    .select("*")
    .eq("provider","taskmarket")
    .in("state",["submitted","awaiting_award","awarded","settlement_pending"])
    .lte("next_check_at",new Date().toISOString())
    .order("created_at",{ascending:true})
    .limit(8);
  if(readErr) return json({ok:false,error:"receivable_read_failed",detail:readErr.message},500);

  const results:any[]=[];
  for(const rec of rows||[]){
    try{
      const task=unwrap(await fetchJson(`${TASKMARKET}/api/tasks/${encodeURIComponent(rec.external_task_id)}`));
      const chainId=Number(task?.chainId);
      const mainnet=MAINNETS.get(chainId);
      if(!mainnet){
        await db.from("osa_market_receivables").update({
          state:"blocked_non_mainnet",last_checked_at:new Date().toISOString(),next_check_at:null,
          metadata:{...(rec.metadata||{}),chain_id:chainId,environment:"non_mainnet_or_unsupported",sandbox:true,last_error:null,rate_limited:false,rate_limited_until:null}
        }).eq("id",rec.id);
        results.push({submission_id:rec.submission_id,state:"blocked_non_mainnet",chain_id:chainId});
        continue;
      }

      const awards=Array.isArray(task?.awards)?task.awards:[];
      const award=awards.find((a:any)=>{
        const wa=String(a?.workerAddress||"").toLowerCase();
        const sid=String(a?.submissionId||"");
        return wa===WORKER && (!sid || sid===rec.submission_id);
      }) || null;
      if(!award){
        const taskStatus=String(task?.status||"").toLowerCase();
        const terminalNoAward=["closed","resolved","completed","cancelled","canceled","expired"].includes(taskStatus);
        const nextState=terminalNoAward?"closed_no_award":"awaiting_award";
        await db.from("osa_market_receivables").update({
          state:nextState,last_checked_at:new Date().toISOString(),
          next_check_at:terminalNoAward?null:new Date(Date.now()+15*60_000).toISOString(),
          metadata:{...(rec.metadata||{}),chain_id:chainId,task_status:task?.status??null,phase:task?.phase??null,award_count:awards.length,environment:"mainnet",sandbox:false,test:false,last_error:null,rate_limited:false,rate_limited_until:null}
        }).eq("id",rec.id);
        results.push({submission_id:rec.submission_id,state:nextState,task_status:task?.status??null});
        continue;
      }

      const tx=String(award?.settlementTxHash||"").trim();
      const settledAt=String(award?.settledAt||"").trim();
      const unitsText=String(award?.workerPayment||"").trim();
      if(!/^0x[0-9a-fA-F]{64}$/.test(tx) || !settledAt || !/^\d+$/.test(unitsText)){
        await db.from("osa_market_receivables").update({
          state:"awarded",last_checked_at:new Date().toISOString(),
          next_check_at:new Date(Date.now()+2*60_000).toISOString(),
          metadata:{...(rec.metadata||{}),chain_id:chainId,award_rank:award?.rank??null,environment:"mainnet",sandbox:false,test:false,last_error:null,rate_limited:false,rate_limited_until:null}
        }).eq("id",rec.id);
        results.push({submission_id:rec.submission_id,state:"awarded_waiting_settlement"});
        continue;
      }

      const units=BigInt(unitsText);
      if(units<=0n) throw new Error("non_positive_worker_payment");
      const amountUsd=Number(units)/1_000_000;
      const amountMinor=Number(units/10_000n);
      if(!Number.isSafeInteger(amountMinor) || amountMinor<=0) throw new Error("invalid_amount_minor");
      const eventId=`taskmarket:${chainId}:${tx.toLowerCase()}:${WORKER}`;
      const eventRow={
        provider:"taskmarket",
        event_id:eventId,
        event_type:"payment.succeeded",
        payment_id:tx.toLowerCase(),
        buyer_email:null,
        provider_product_id:String(rec.external_task_id),
        provider_plan_id:null,
        sku:"taskmarket-worker-award",
        quantity:1,
        amount_minor:amountMinor,
        currency:mainnet.currency,
        credits_delta:0,
        status:"fulfilled",
        api_client_id:null,
        raw_payload:{
          source:"taskmarket_api_awards",
          settlement_verified:true,
          environment:"mainnet",
          sandbox:false,
          test:false,
          chain_id:chainId,
          chain_name:mainnet.network,
          task_id:rec.external_task_id,
          task_reference:rec.external_reference,
          submission_id:rec.submission_id,
          worker_address:WORKER,
          worker_payment_units:unitsText,
          token_decimals:6,
          amount_usd:amountUsd,
          settlement_tx_hash:tx.toLowerCase(),
          settled_at:settledAt,
          award_rank:award?.rank??null
        },
        occurred_at:settledAt,
        fulfilled_at:settledAt
      };
      const {error:writeErr}=await db.from("payment_events").upsert(eventRow,{onConflict:"provider,event_id",ignoreDuplicates:true});
      if(writeErr) throw new Error("ledger_write_failed:"+writeErr.message);
      await db.from("osa_market_receivables").update({
        state:"settled",award_amount_usd:amountUsd,settlement_tx:tx.toLowerCase(),settled_at:settledAt,
        last_checked_at:new Date().toISOString(),next_check_at:null,
        metadata:{...(rec.metadata||{}),chain_id:chainId,environment:"mainnet",sandbox:false,test:false,settlement_verified:true,award_rank:award?.rank??null,last_error:null,rate_limited:false,rate_limited_until:null}
      }).eq("id",rec.id);
      results.push({submission_id:rec.submission_id,state:"settled",amount_usd:amountUsd,currency:mainnet.currency,settlement_tx:tx.toLowerCase()});
    }catch(e){
      const now=new Date().toISOString();
      if(e instanceof HttpStatusError && e.status===429){
        const backoffMs=Math.max(e.retryAfterMs,60*60_000);
        const until=new Date(Date.now()+backoffMs).toISOString();
        await db.from("osa_market_receivables").update({next_check_at:until})
          .eq("provider","taskmarket").in("state",["submitted","awaiting_award","awarded","settlement_pending"]);
        await db.from("osa_market_receivables").update({
          last_checked_at:now,next_check_at:until,
          metadata:{...(rec.metadata||{}),last_error:String(e.message).slice(0,240),rate_limited:true,
            rate_limit_count:Number(rec?.metadata?.rate_limit_count||0)+1,rate_limited_until:until}
        }).eq("id",rec.id);
        results.push({submission_id:rec.submission_id,state:"rate_limited",retry_at:until});
        break;
      }
      await db.from("osa_market_receivables").update({
        last_checked_at:now,next_check_at:new Date(Date.now()+30*60_000).toISOString(),
        metadata:{...(rec.metadata||{}),last_error:String((e as Error).message).slice(0,240)}
      }).eq("id",rec.id);
      results.push({submission_id:rec.submission_id,state:"error",error:String((e as Error).message).slice(0,180)});
    }
  }
  return json({ok:true,environment:"mainnet",sandbox:false,processed:results.length,results});
});
