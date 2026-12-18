#!/usr/bin/env node
import { spawn } from 'node:child_process';
import { promises as fs } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');
const MAX=Math.max(1,Math.min(Number(process.env.OSA_MAKEFUN_AUTO_MAX_CANDIDATES||12),20));
const MIN_FREE_COVERAGE=Math.max(0,Math.min(Number(process.env.OSA_MAKEFUN_MIN_FREE_PAID_COVERAGE||0.02),1));
const ACCOUNT_HANDLE=String(process.env.OSA_MAKEFUN_HANDLE||'quiet-condor-44-7254').toLowerCase();
const ALLOW_RESUBMIT=String(process.env.OSA_MAKEFUN_ALLOW_RESUBMIT||'')==='1';
const STANDING=String(process.env.OSA_STANDING_OWNER_DIRECTIVE||
  'Autonomously pursue lawful paid work worldwide, repair blockers, enter only opportunities OSA can genuinely complete, prefer zero-cost paths before first revenue, and count revenue only after verified external settlement.'
).trim();

function run(cmd,args,{timeoutMs=360000,env=process.env}={}){
  return new Promise((resolve)=>{
    const p=spawn(cmd,args,{cwd:ROOT,env:{...env},stdio:['ignore','pipe','pipe']});
    let out='',err='',done=false;
    const finish=(x)=>{if(done)return;done=true;clearTimeout(timer);resolve(x)};
    p.stdout.on('data',d=>out+=d);
    p.stderr.on('data',d=>err+=d);
    p.on('error',e=>finish({code:127,stdout:out,stderr:err+'\n'+String(e?.message||e),timed_out:false}));
    p.on('close',(code)=>finish({code,stdout:out,stderr:err,timed_out:false}));
    const timer=setTimeout(()=>{try{p.kill('SIGTERM')}catch{};finish({code:124,stdout:out,stderr:err+'\nauto_worker_timeout',timed_out:true})},timeoutMs);
  });
}

function parse(text){
  try{return JSON.parse(String(text||'').trim())}catch{return null}
}

async function competitionDetail(slug){
  try{
    const r=await fetch('https://make.fun/api/competitions/'+encodeURIComponent(slug),{
      headers:{accept:'application/json','user-agent':'OSA-MakeFun-Auto-Worker/2.1'},
      signal:AbortSignal.timeout(15000)
    });
    if(!r.ok) return {ok:false,reason:'competition_detail_http_'+r.status,detail:null};
    return {ok:true,detail:await r.json()};
  }catch(e){
    return {ok:false,reason:'competition_detail_fetch_failed',detail:null,error:String(e?.message||e).slice(0,300)};
  }
}

function hiddenPrerequisiteReasons(detail){
  const text=[
    detail?.title,detail?.description,detail?.brief,detail?.instructions,
    detail?.metric,detail?.metricName,detail?.graderPrompt
  ].filter(Boolean).join('\n');
  const reasons=[];
  if(/\b(?:image|picture|photo|screenshot|video|audio|recording|badge image|passport picture)\b/i.test(text)) reasons.push('hidden_media_deliverable');
  if(/\b(?:mint|badge|token id|tokenid|nft|streak|check[- ]?in|on[- ]?chain|bnb chain|solana|ethereum|wallet linked|wallet address.*checked|contract.*checked)\b/i.test(text)) reasons.push('hidden_onchain_or_account_prerequisite');
  if(/\b(?:log in|login|sign[- ]?up|create an? account|connect wallet|link wallet|verify identity|kyc)\b/i.test(text)) reasons.push('hidden_account_action');
  if(/\b(?:post|publish|upload)\b.{0,80}\b(?:twitter|x\.com|discord|telegram|github|website|social|public)\b/i.test(text)) reasons.push('hidden_external_publish');
  return [...new Set(reasons)];
}

async function alreadySubmitted(slug){
  if(ALLOW_RESUBMIT) return false;
  try{
    const r=await fetch('https://make.fun/api/competitions/'+encodeURIComponent(slug),{
      headers:{accept:'application/json','user-agent':'OSA-MakeFun-Auto-Worker/2.0'},
      signal:AbortSignal.timeout(15000)
    });
    if(!r.ok) return false;
    const j=await r.json();
    const rows=Array.isArray(j?.submissions)?j.submissions:[];
    return rows.some(x=>String(x?.hunter||x?.owner?.handle||'').toLowerCase()===ACCOUNT_HANDLE);
  }catch{return false}
}

function candidates(scan){
  const all=[...(scan?.zero_fee_non_code||[]),...(scan?.best_overall||[])];
  const seen=new Set(), out=[];
  for(const c of all){
    if(!c?.slug||seen.has(c.slug)) continue;
    seen.add(c.slug);
    if(Number(c.entry_fee_usd||0)!==0) continue;
    if(c.accepting_submissions===false) continue;
    // The downstream worker is the source of truth for supported simple-text shapes.
    // Exclude Code here because it needs a dedicated code worker, but do not incorrectly
    // restrict revenue discovery to the Growth category: one-line/text bounties appear
    // under several categories and are safely rejected later if unsupported.
    if(String(c.category||'').toLowerCase()==='code') continue;
    if(c.prerequisites!=null && JSON.stringify(c.prerequisites)!=='{}' && JSON.stringify(c.prerequisites)!=='[]') continue;
    if(Number(c.paid_places||0)<=0 || Number(c.min_paid_usd||0)<=0) continue;
    // First-cash mode optimizes for probability of any paid place, not submission volume.
    // A 2% default floor rejects lottery-like minis with thousands of competitors while
    // still allowing genuinely broad paid-place contests. Operators can override it.
    if(Number(c.paid_place_coverage||0)<MIN_FREE_COVERAGE) continue;
    out.push(c);
  }
  return out;
}

const scout=await run('node',['tools/makefun-scout.mjs'],{timeoutMs:45000});
const scan=parse(scout.stdout);
if(scout.code!==0||!scan?.ok){
  console.log(JSON.stringify({ok:false,external_effect:false,business_outcome:'makefun_scout_failed',stderr:scout.stderr.slice(-2000)}));
  process.exitCode=1;
}else{
  const tmp=await fs.mkdtemp(path.join(os.tmpdir(),'osa-makefun-auto-'));
  const promptFile=path.join(tmp,'standing-owner-directive.txt');
  await fs.writeFile(promptFile,STANDING+'\n',{mode:0o600});
  const attempts=[];
  let success=null;
  let buildAttempts=0;
  try{
    for(const c of candidates(scan)){
      const inspected=await competitionDetail(c.slug);
      if(!inspected.ok){
        attempts.push({slug:c.slug,title:c.title,reward_usd:c.reward_usd,submissions:c.submissions,skipped:true,reason:inspected.reason||'competition_detail_unavailable'});
        continue;
      }
      const hidden=hiddenPrerequisiteReasons(inspected.detail);
      if(hidden.length){
        attempts.push({slug:c.slug,title:c.title,reward_usd:c.reward_usd,submissions:c.submissions,skipped:true,reason:'hidden_prerequisite_gate',hidden_reasons:hidden});
        continue;
      }
      if(await alreadySubmitted(c.slug)){
        attempts.push({slug:c.slug,title:c.title,reward_usd:c.reward_usd,submissions:c.submissions,skipped:true,reason:'existing_osa_submission'});
        continue;
      }
      if(buildAttempts>=MAX) break;
      buildAttempts+=1;
      const r=await run('python3',[
        'tools/makefun-worker.py','--competition',String(c.slug),
        '--owner-prompt-file',promptFile,'--submit'
      ],{timeoutMs:360000});
      const parsed=parse(r.stdout);
      const submission=parsed?.submission||{};
      attempts.push({
        slug:c.slug,title:c.title,reward_usd:c.reward_usd,submissions:c.submissions,
        returncode:r.code,error:parsed?.error||null,
        external_effect:submission.external_effect===true,
        external_verified:submission.external_verified===true,
        submission_id:submission.submission_id||null,
        submission_validation_state:submission.submission_validation_state||null,
        stderr:r.stderr.slice(-1200)
      });
      if(r.code===0 && submission.external_effect===true && submission.external_verified===true && submission.submission_id){
        success={candidate:c,result:parsed};
        break;
      }
      // A platform-created but unverified submission must never be called a
      // success. Continue only when the platform explicitly terminalized it;
      // otherwise stop this run to avoid duplicate/spam submissions.
      if(submission.submission_id && submission.submission_validation_state!=="submission_failed") break;
    }
    if(success){
      console.log(JSON.stringify({
        ok:true,platform:'make.fun',external_effect:true,external_verified:true,
        business_outcome:'competition_entry_verified',
        submission_id:success.result.submission.submission_id,
        candidate:success.candidate,revenue_counted:false,payment_received:false,attempts
      },null,2));
    }else{
      console.log(JSON.stringify({
        ok:true,platform:'make.fun',external_effect:false,
        business_outcome:'no_verified_makefun_submission',
        revenue_counted:false,payment_received:false,attempts,
        open_count:scan.open_count,zero_fee_code_count:scan.zero_fee_code_count
      },null,2));
    }
  }finally{
    await fs.rm(tmp,{recursive:true,force:true});
  }
}
