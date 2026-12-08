#!/usr/bin/env node
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const execFileP = promisify(execFile);
const NETWORKS = String(process.env.OSA_TASKMARKET_LIFECYCLE_NETWORKS || 'base,tempo')
  .split(',').map((x)=>x.trim()).filter(Boolean);
const WORKER = String(process.env.OSA_TASKMARKET_WORKER_ADDRESS || '0xCf69718F06dED1e7fEE613d34c3b495389bDAED6').toLowerCase();
const ALLOW_WRITE = process.env.OSA_AGENT_ALLOW_WRITE === '1';
const INBOX_TIMEOUT_MS = Math.max(5000, Math.min(Number(process.env.OSA_TASKMARKET_INBOX_TIMEOUT_MS || 25000), 45000));

function parseJson(text='') {
  const raw=String(text).trim();
  try { return JSON.parse(raw); } catch {}
  const i=raw.indexOf('{');
  if(i>=0){ try { return JSON.parse(raw.slice(i)); } catch {} }
  return null;
}
function unwrap(x){ return x?.data?.task || x?.task || x?.data || x || null; }
async function tm(network,args,timeout=60000){
  try{
    const {stdout,stderr}=await execFileP('taskmarket',['--network',network,...args],{
      timeout,maxBuffer:4*1024*1024,env:process.env
    });
    return {ok:true,stdout,stderr,parsed:parseJson(stdout)};
  }catch(e){
    return {ok:false,stdout:e?.stdout||'',stderr:e?.stderr||e?.message||String(e),parsed:parseJson(e?.stdout||'')};
  }
}
function allowedNow(a){
  const now=Date.now();
  const after=a?.availableAfter ? Date.parse(a.availableAfter) : null;
  const until=a?.availableUntil ? Date.parse(a.availableUntil) : null;
  if(after && Number.isFinite(after) && now<after) return false;
  if(until && Number.isFinite(until) && now>until) return false;
  const eligible=String(a?.eligibleAddress||'').toLowerCase();
  if(eligible && eligible!==WORKER) return false;
  return true;
}
function taskIdOf(a,item){
  const id=String(a?.taskId || item?.task?.id || '');
  return /^0x[0-9a-fA-F]{64}$/.test(id) ? id : null;
}
function workerAward(task){
  const awards=Array.isArray(task?.awards)?task.awards:[];
  return awards.find((a)=>String(a?.workerAddress||'').toLowerCase()===WORKER)||null;
}

const report={ok:true,external_effect:false,transient_external:false,platform:'TaskMarket',environment:'mainnet',sandbox:false,networks:[],settled:[],started_review:[],revision_required:[],skipped:[]};

for(const network of NETWORKS){
  const inbox=await tm(network,['inbox','--actions-only','--limit','100'],INBOX_TIMEOUT_MS);
  if(!inbox.ok){
    report.transient_external=true;
    report.networks.push({network,ok:false,transient_external:true,error:String(inbox.stderr||inbox.stdout).slice(-700)});
    continue;
  }
  const data=inbox.parsed?.data || inbox.parsed || {};
  const items=Array.isArray(data?.actions?.items)?data.actions.items:[];
  report.networks.push({network,ok:true,action_items:items.length,waiting:Array.isArray(data?.actions?.waiting)?data.actions.waiting.length:0});

  for(const item of items){
    const actions=Array.isArray(item?.actions)?item.actions:[];
    if(String(item?.intent||'')==='revision_requested'){
      const taskId=String(item?.task?.id||'');
      const submitAction=actions.find((a)=>String(a?.action||a?.type||'')==='submit')||null;
      report.revision_required.push({
        network,
        task_id:/^0x[0-9a-fA-F]{64}$/.test(taskId)?taskId:null,
        due_at:item?.dueAt||item?.reminder?.deadline||null,
        reminder:item?.reminder||null,
        action:submitAction?{
          action:submitAction?.action||submitAction?.type||null,
          availableAfter:submitAction?.availableAfter||null,
          availableUntil:submitAction?.availableUntil||null,
          requiresPayment:submitAction?.requiresPayment===true,
          paymentAmount:submitAction?.paymentAmount??null
        }:null,
        revision_context:{
          intent:item?.intent||null,
          dueAt:item?.dueAt||null,
          reminder:item?.reminder||null,
          summary:item?.summary||item?.message||item?.detail||null,
          task:{
            id:item?.task?.id||null,
            referenceCode:item?.task?.referenceCode||null,
            title:item?.task?.title||null,
            description:item?.task?.description||null
          }
        }
      });
      continue;
    }
    for(const a of actions){
      const action=String(a?.action||a?.type||'');
      const taskId=taskIdOf(a,item);
      if(!taskId) continue;
      if(!['settle_lapsed_review','start_review_window'].includes(action)) continue;
      if(a?.requiresPayment===true || !allowedNow(a)){
        report.skipped.push({network,task_id:taskId,action,reason:a?.requiresPayment===true?'paid_action_not_autorun':'not_currently_eligible'});
        continue;
      }

      const live=await tm(network,['task','get',taskId],60000);
      const task=unwrap(live.parsed);
      if(!live.ok || !task){
        report.skipped.push({network,task_id:taskId,action,reason:'pre_action_refresh_failed'}); continue;
      }
      const pending=Array.isArray(task?.pendingActions)?task.pendingActions:[];
      const confirmed=pending.find((x)=>String(x?.action||x?.type||'')===action && taskIdOf(x,{task})===taskId && x?.requiresPayment!==true && allowedNow(x));
      if(!confirmed){
        report.skipped.push({network,task_id:taskId,action,reason:'action_changed_before_execution'}); continue;
      }
      if(!ALLOW_WRITE){
        report.skipped.push({network,task_id:taskId,action,reason:'write_gate_closed'}); continue;
      }

      const cmd=action==='settle_lapsed_review' ? ['task','settle',taskId] : ['task','start-review',taskId];
      const done=await tm(network,cmd,90000);
      if(!done.ok){
        report.ok=false;
        report.skipped.push({network,task_id:taskId,action,reason:'execution_failed',detail:String(done.stderr).slice(-700)});
        continue;
      }
      report.external_effect=true;
      if(action==='start_review_window'){
        report.started_review.push({network,task_id:taskId});
        continue;
      }

      const after=await tm(network,['task','get',taskId],60000);
      const finalTask=unwrap(after.parsed);
      const award=workerAward(finalTask);
      if(!after.ok || String(finalTask?.status||'')!=='completed' || !award?.settlementTxHash){
        report.ok=false;
        report.skipped.push({network,task_id:taskId,action,reason:'settle_not_verified_after_write'});
        continue;
      }
      report.settled.push({
        network,task_id:taskId,
        worker_payment_units:String(award.workerPayment||''),
        settlement_tx:String(award.settlementTxHash||''),
        settled_at:award.settledAt||null,
        submission_id:award.submissionId||null
      });
    }
  }
}

process.stdout.write(JSON.stringify(report,null,2)+'\n');
if(!report.ok) process.exitCode=1;
