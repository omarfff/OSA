import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const BASE="https://make.fun";
const EXPECTED_HANDLE="quiet-condor-44-7254";
const PAYOUT_WALLET="66gUHduXQcU8Q1YkdLL4T9QGX31FmptgmXgZCQ5FUHuY";
const H={"content-type":"application/json","cache-control":"no-store"};
const json=(x:unknown,s=200)=>new Response(JSON.stringify(x),{status:s,headers:H});

function finalScore(j:any){
  const xs=Array.isArray(j?.scores)?j.scores:[];
  return xs.find((x:any)=>String(x?.phase||"")==="final")||null;
}
function claimableSignal(j:any){
  const p=j?.payout;
  if(!p||typeof p!=="object") return false;
  const status=String(p?.status||"").toLowerCase();
  return Boolean(p?.claim_id||p?.claimId||p?.id||["claimable","awarded","ready"].includes(status));
}
const TERMINAL_FAILURES=new Set(["failed","rejected","invalid","cancelled","canceled","expired"]);
function stateFor(j:any){
  const c=String(j?.competition?.status||"").toLowerCase();
  const s=String(j?.status||"").toLowerCase();
  const fs=finalScore(j);
  const finalist=fs?.performance?.judge?.finalist;
  if(claimableSignal(j)) return "claimable";
  if(TERMINAL_FAILURES.has(s)) return "submission_failed";
  if(c==="resolved"){
    if(finalist===false) return "lost";
    return "resolved_unpaid";
  }
  if(s==="finished") return "graded_waiting_final";
  if(s==="verifying"||s==="queued"||s==="processing") return "verifying";
  return "awaiting_result";
}

async function fetchSubmission(id:string){
  const r=await fetch(`${BASE}/api/submissions/${encodeURIComponent(id)}`,{
    headers:{accept:"application/json","user-agent":"OSA-MakeFun-Result-Watch/2.0"},
    signal:AbortSignal.timeout(15000)
  });
  if(!r.ok) throw new Error(`submission_http_${r.status}`);
  const j=await r.json();
  if(String(j?.id||"")!==id) throw new Error("submission_identity_mismatch");
  return j;
}
function metadataFor(rec:any,j:any){
  const fs=finalScore(j);
  const payout=j?.payout&&typeof j.payout==="object"?j.payout:null;
  return {
    ...(rec?.metadata||{}),environment:"mainnet",sandbox:false,test:false,
    owner_handle:j?.owner?.handle??null,competition_status:j?.competition?.status??null,
    submission_status:j?.status??null,final_score_status:fs?.status??null,
    finalist:fs?.performance?.judge?.finalist??null,wins:fs?.performance?.judge?.wins??null,
    losses:fs?.performance?.judge?.losses??null,matches:fs?.performance?.judge?.matches??null,
    payout,result_watch_verified_at:new Date().toISOString()
  };
}

Deno.serve(async(req:Request)=>{
  if(req.method!=="POST") return json({ok:false,error:"method_not_allowed"},405);
  const url=Deno.env.get("SUPABASE_URL");
  const key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if(!url||!key) return json({ok:false,error:"platform_env_unavailable"},500);
  const db=createClient(url,key,{auth:{persistSession:false,autoRefreshToken:false}});

  let body:any={}; try{body=await req.json()}catch{}
  const requestedId=String(body?.submission_id||"").trim();
  let registered:any=null;
  if(requestedId){
    if(!/^[0-9a-fA-F-]{36}$/.test(requestedId)) return json({ok:false,error:"invalid_submission_id"},400);
    try{
      const j=await fetchSubmission(requestedId);
      if(String(j?.owner?.handle||"")!==EXPECTED_HANDLE) return json({ok:false,error:"submission_not_owned_by_osa_account"},409);
      const state=stateFor(j);
      const row={
        provider:"makefun",external_task_id:String(j?.competition?.slug||"")||null,
        external_reference:String(j?.competition?.title||"")||null,submission_id:requestedId,
        network:"solana",worker_address:PAYOUT_WALLET,expected_asset:"USDC",state,
        last_checked_at:new Date().toISOString(),
        next_check_at:["lost","settled","submission_failed"].includes(state)?null:new Date(Date.now()+5*60_000).toISOString(),
        metadata:metadataFor(null,j)
      };
      const {data,error}=await db.from("osa_market_receivables").upsert(row,{onConflict:"provider,submission_id"}).select().single();
      if(error) return json({ok:false,error:"registration_failed",detail:error.message},500);
      if(data?.id && row.external_task_id && state!=="submission_failed"){
        await db.from("osa_market_receivables").update({
          state:"superseded",next_check_at:null,updated_at:new Date().toISOString()
        }).eq("provider","makefun")
          .eq("external_task_id",row.external_task_id)
          .neq("id",data.id)
          .in("state",["submitted","awaiting_result","verifying","graded_waiting_final","resolved_unpaid"]);
      }
      registered={submission_id:requestedId,state:data?.state??state};
    }catch(e){return json({ok:false,error:"registration_verification_failed",detail:String((e as Error).message).slice(0,240)},502);}
  }

  const {data:rows,error}=await db.from("osa_market_receivables")
    .select("*").eq("provider","makefun")
    .in("state",["submitted","awaiting_result","verifying","graded_waiting_final","claimable","resolved_unpaid"])
    .order("created_at",{ascending:true}).limit(100);
  if(error) return json({ok:false,error:"receivable_read_failed",detail:error.message},500);

  const out:any[]=[];
  for(const rec of rows||[]){
    try{
      const j=await fetchSubmission(String(rec.submission_id));
      if(String(j?.owner?.handle||"")!==EXPECTED_HANDLE){out.push({submission_id:rec.submission_id,ok:false,error:"owner_mismatch"});continue;}
      const state=stateFor(j);
      const metadata=metadataFor(rec,j);
      const {error:uerr}=await db.from("osa_market_receivables").update({
        state,last_checked_at:new Date().toISOString(),
        next_check_at:["lost","settled","submission_failed"].includes(state)?null:new Date(Date.now()+5*60_000).toISOString(),
        metadata,updated_at:new Date().toISOString()
      }).eq("id",rec.id);
      if(uerr) throw new Error(uerr.message);
      out.push({submission_id:rec.submission_id,ok:true,state,competition_status:j?.competition?.status??null,submission_status:j?.status??null,finalist:metadata.finalist});
    }catch(e){out.push({submission_id:rec.submission_id,ok:false,error:String((e as Error).message).slice(0,240)});}
  }
  return json({ok:true,environment:"mainnet",sandbox:false,registered,processed:out.length,results:out});
});