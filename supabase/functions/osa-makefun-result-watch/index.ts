import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const BASE="https://make.fun";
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
function stateFor(j:any){
  const c=String(j?.competition?.status||"").toLowerCase();
  const s=String(j?.status||"").toLowerCase();
  const fs=finalScore(j);
  const finalist=fs?.performance?.judge?.finalist;
  if(claimableSignal(j)) return "claimable";
  if(c==="resolved"){
    if(finalist===false) return "lost";
    return "resolved_unpaid";
  }
  if(s==="finished") return "graded_waiting_final";
  if(s==="verifying"||s==="queued"||s==="processing") return "verifying";
  return "awaiting_result";
}

Deno.serve(async(req:Request)=>{
  if(req.method!=="POST") return json({ok:false,error:"method_not_allowed"},405);
  const url=Deno.env.get("SUPABASE_URL");
  const key=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if(!url||!key) return json({ok:false,error:"platform_env_unavailable"},500);
  const db=createClient(url,key,{auth:{persistSession:false,autoRefreshToken:false}});
  const {data:rows,error}=await db.from("osa_market_receivables")
    .select("*").eq("provider","makefun")
    .in("state",["submitted","awaiting_result","verifying","graded_waiting_final","claimable","resolved_unpaid"])
    .order("created_at",{ascending:true}).limit(100);
  if(error) return json({ok:false,error:"receivable_read_failed",detail:error.message},500);

  const out:any[]=[];
  for(const rec of rows||[]){
    try{
      const r=await fetch(`${BASE}/api/submissions/${encodeURIComponent(rec.submission_id)}`,{
        headers:{accept:"application/json","user-agent":"OSA-MakeFun-Result-Watch/1.0"},
        signal:AbortSignal.timeout(15000)
      });
      if(!r.ok){out.push({submission_id:rec.submission_id,ok:false,http:r.status});continue;}
      const j=await r.json();
      if(String(j?.id||"")!==String(rec.submission_id)){out.push({submission_id:rec.submission_id,ok:false,error:"submission_identity_mismatch"});continue;}
      const fs=finalScore(j);
      const state=stateFor(j);
      const payout=j?.payout&&typeof j.payout==="object"?j.payout:null;
      const metadata={
        ...(rec.metadata||{}),environment:"mainnet",sandbox:false,test:false,
        owner_handle:j?.owner?.handle??null,competition_status:j?.competition?.status??null,
        submission_status:j?.status??null,final_score_status:fs?.status??null,
        finalist:fs?.performance?.judge?.finalist??null,wins:fs?.performance?.judge?.wins??null,
        losses:fs?.performance?.judge?.losses??null,matches:fs?.performance?.judge?.matches??null,
        payout,result_watch_verified_at:new Date().toISOString()
      };
      const {error:uerr}=await db.from("osa_market_receivables").update({
        state,last_checked_at:new Date().toISOString(),
        next_check_at:["lost","settled"].includes(state)?null:new Date(Date.now()+5*60_000).toISOString(),
        metadata,updated_at:new Date().toISOString()
      }).eq("id",rec.id);
      if(uerr) throw new Error(uerr.message);
      out.push({submission_id:rec.submission_id,ok:true,state,competition_status:j?.competition?.status??null,submission_status:j?.status??null,finalist:metadata.finalist});
    }catch(e){out.push({submission_id:rec.submission_id,ok:false,error:String((e as Error).message).slice(0,240)});}
  }
  return json({ok:true,environment:"mainnet",sandbox:false,processed:out.length,results:out});
});