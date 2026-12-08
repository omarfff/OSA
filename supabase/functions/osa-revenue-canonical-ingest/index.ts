import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const PUBLIC_KEY_B64="MCowBQYDK2VwAyEAQ42pDcDYUx68SLrvLpRzsom+2ky9QesgkzW8EZrlZaY=";
const SOURCE_PROJECT="pkctqxeydfuiupadaoov";

function b64(s:string){
  const bin=atob(s.replace(/\s+/g,""));
  return Uint8Array.from(bin,c=>c.charCodeAt(0));
}
function json(data:unknown,status=200){
  return new Response(JSON.stringify(data),{status,headers:{"content-type":"application/json","cache-control":"no-store"}});
}

Deno.serve(async(req:Request)=>{
  if(req.method!=="POST") return json({ok:false,error:"method_not_allowed"},405);
  let body:any;
  try{body=await req.json()}catch{return json({ok:false,error:"invalid_json"},400)}
  const payloadJson=String(body?.payload_json||"");
  const signatureB64=String(body?.signature_b64||"");
  if(!payloadJson||!signatureB64||payloadJson.length>12000) return json({ok:false,error:"invalid_envelope"},400);

  let payload:any;
  try{payload=JSON.parse(payloadJson)}catch{return json({ok:false,error:"invalid_payload"},400)}
  if(payload?.project_ref!==SOURCE_PROJECT) return json({ok:false,error:"invalid_source"},400);
  const ts=Date.parse(String(payload?.verified_at||""));
  if(!Number.isFinite(ts)||Math.abs(Date.now()-ts)>30*60*1000) return json({ok:false,error:"stale_payload"},400);

  let verified=false;
  try{
    const key=await crypto.subtle.importKey("spki",b64(PUBLIC_KEY_B64),{name:"Ed25519"},false,["verify"]);
    verified=await crypto.subtle.verify({name:"Ed25519"},key,b64(signatureB64),new TextEncoder().encode(payloadJson));
  }catch{}
  if(!verified) return json({ok:false,error:"signature_invalid"},401);

  const url=Deno.env.get("SUPABASE_URL");
  const serviceKey=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if(!url||!serviceKey) return json({ok:false,error:"platform_env_unavailable"},500);
  const sb=createClient(url,serviceKey,{auth:{persistSession:false,autoRefreshToken:false}});
  const {data,error}=await sb.rpc("osa_record_canonical_revenue_snapshot",{p_payload:payload});
  if(error) return json({ok:false,error:"snapshot_record_failed",detail:String(error.message||error.code||"rpc_error").slice(0,180)},500);
  return json({ok:true,verified_at:payload.verified_at,snapshot_key:data?.snapshot_key||null});
});
