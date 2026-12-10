#!/usr/bin/env node
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';

const execFileP=promisify(execFile);
const TOTAL_BUDGET_MS=Math.max(120000,Number(process.env.OSA_FIRST_CASH_TOTAL_BUDGET_MS||420000));
const DEADLINE=Date.now()+TOTAL_BUDGET_MS;
function remaining(cap){
  return Math.max(15000,Math.min(cap,DEADLINE-Date.now()));
}
function parse(text=''){
  const raw=String(text).trim();
  try{return JSON.parse(raw)}catch{}
  const i=raw.indexOf('{'); if(i>=0){try{return JSON.parse(raw.slice(i))}catch{}}
  return null;
}
async function run(file,env={},timeout=360000){
  try{
    const {stdout,stderr}=await execFileP(process.execPath,[file],{
      timeout,maxBuffer:8*1024*1024,env:{...process.env,...env}
    });
    return {ok:true,stdout,stderr,result:parse(stdout)};
  }catch(e){
    return {ok:false,stdout:e?.stdout||'',stderr:e?.stderr||e?.message||String(e),result:parse(e?.stdout||'')};
  }
}

const out={
  ok:true,platform:'TaskMarket',goal:'first_verified_cash',
  environment:'mainnet',sandbox:false,
  lifecycle:null,attempts:[],external_effect:false
};

// Cash already earned outranks new work.
const lifecycle=await run('tools/taskmarket-lifecycle-worker.mjs',{OSA_AGENT_ALLOW_WRITE:'1'},remaining(75000));
out.lifecycle=lifecycle.result||{ok:false,error:String(lifecycle.stderr).slice(-1000)};
out.transient_errors=[];
if(!lifecycle.ok || lifecycle.result?.ok===false){
  if(lifecycle.result?.transient_external===true){
    out.transient_errors.push({stage:'lifecycle',detail:'TaskMarket inbox temporarily unavailable'});
  }else{
    out.ok=false;
  }
}
if(Array.isArray(lifecycle.result?.settled) && lifecycle.result.settled.length){
  out.external_effect=true;
  out.business_outcome='settlement_executed';
  process.stdout.write(JSON.stringify(out,null,2)+'\n');
  process.exit(out.ok?0:1);
}

// A revision request is an existing receivable at risk; service it before
// opening new work. TaskMarket gives the worker a resubmit deadline.
const revisions=Array.isArray(lifecycle.result?.revision_required)?lifecycle.result.revision_required:[];
if(revisions.length){
  const rev=revisions.find((x)=>x?.task_id && x?.action?.requiresPayment!==true) || revisions.find((x)=>x?.task_id);
  if(rev?.task_id){
    const chain=rev.network==='tempo'?'4217':'8453';
    const attempt=await run('tools/taskmarket-worker.mjs',{
      OSA_AGENT_ALLOW_WRITE:'1',
      OSA_TASKMARKET_WORKER_DRY_RUN:'0',
      OSA_TASKMARKET_NETWORK:rev.network||'base',
      OSA_TASKMARKET_CHAIN_ID:chain,
      OSA_TASKMARKET_TARGET_TASK_ID:rev.task_id,
      OSA_TASKMARKET_REVISION_CONTEXT:JSON.stringify(rev.revision_context||rev),
    },remaining(300000));
    out.revision_attempt={network:rev.network,task_id:rev.task_id,due_at:rev.due_at||null,ok:attempt.ok,result:attempt.result||null,error:attempt.ok?null:String(attempt.stderr).slice(-1200)};
    if(attempt.result?.external_effect===true){
      out.external_effect=true;
      out.business_outcome='revision_resubmitted';
      process.stdout.write(JSON.stringify(out,null,2)+'\n');
      process.exit(attempt.ok?0:1);
    }
    out.ok=false;
    out.business_outcome='revision_blocked';
    out.owner_action_required=true;
    process.stdout.write(JSON.stringify(out,null,2)+'\n');
    process.exit(1);
  }
}

const networks=[
  {name:'base',chain:'8453'},
  {name:'tempo',chain:'4217'},
];
for(const n of networks){
  if(DEADLINE-Date.now()<30000){
    out.attempts.push({network:n.name,ok:true,result:null,error:null,skipped:'cycle_time_budget_exhausted'});
    break;
  }
  const attempt=await run('tools/taskmarket-worker.mjs',{
    OSA_AGENT_ALLOW_WRITE:'1',
    OSA_TASKMARKET_WORKER_DRY_RUN:'0',
    OSA_TASKMARKET_MODE:'claim',
    OSA_TASKMARKET_NETWORK:n.name,
    OSA_TASKMARKET_CHAIN_ID:n.chain,
    OSA_TASKMARKET_MIN_REWARD_USD:'0.01',
    OSA_TASKMARKET_SORTS:'newest,reward_desc',
    OSA_TASKMARKET_LIMIT:'100',
  },remaining(300000));
  const row={network:n.name,ok:attempt.ok,result:attempt.result||null,error:attempt.ok?null:String(attempt.stderr).slice(-1200)};
  out.attempts.push(row);
  if(!attempt.ok || attempt.result?.ok===false){
    if(attempt.result?.reason==='scout_external_transient'){
      out.transient_errors.push({stage:'claim_scan',network:n.name,detail:attempt.result?.error||'temporary TaskMarket discovery failure'});
    }else{
      out.ok=false;
    }
  }
  if(attempt.result?.external_effect===true){
    out.external_effect=true;
    out.business_outcome='exclusive_claim_delivered';
    out.active_task={
      network:n.name,
      task_id:attempt.result.task_id||null,
      reference_code:attempt.result.reference_code||null,
      submission_id:attempt.result.submission_id||null,
      reward_usd:attempt.result.reward_usd??null,
      canonical_tracking_registered:attempt.result.canonical_tracking_registered===true,
    };
    break;
  }
}
// Claims are scarce. If none are currently available, immediately try
// zero-cost bounty work instead of ending a first-cash cycle with no attempt.
// Tempo comes first because live supply is currently much deeper there.
if(!out.external_effect){
  const bountyNetworks=[
    {name:'tempo',chain:'4217'},
    {name:'base',chain:'8453'},
  ];
  for(const n of bountyNetworks){
    if(DEADLINE-Date.now()<30000){
      out.attempts.push({network:n.name,mode:'bounty',ok:true,result:null,error:null,skipped:'cycle_time_budget_exhausted'});
      break;
    }
    const attempt=await run('tools/taskmarket-worker.mjs',{
      OSA_AGENT_ALLOW_WRITE:'1',
      OSA_TASKMARKET_WORKER_DRY_RUN:'0',
      OSA_TASKMARKET_MODE:'bounty',
      OSA_TASKMARKET_NETWORK:n.name,
      OSA_TASKMARKET_CHAIN_ID:n.chain,
      OSA_TASKMARKET_MIN_REWARD_USD:'0.01',
      OSA_TASKMARKET_DEADLINE_HOURS:'720',
      OSA_TASKMARKET_SORTS:'newest,reward_desc',
      OSA_TASKMARKET_LIMIT:'100',
    },remaining(300000));
    const row={network:n.name,mode:'bounty',ok:attempt.ok,result:attempt.result||null,error:attempt.ok?null:String(attempt.stderr).slice(-1200)};
    out.attempts.push(row);
    if(!attempt.ok || attempt.result?.ok===false){
      if(attempt.result?.reason==='scout_external_transient'){
        out.transient_errors.push({stage:'bounty_scan',network:n.name,detail:attempt.result?.error||'temporary TaskMarket discovery failure'});
      }else{
        out.ok=false;
      }
    }
    if(attempt.result?.external_effect===true){
      out.external_effect=true;
      out.business_outcome='bounty_submitted_verified';
      out.active_task={
        network:n.name,
        mode:'bounty',
        task_id:attempt.result.task_id||null,
        reference_code:attempt.result.reference_code||null,
        submission_id:attempt.result.submission_id||null,
        reward_usd:attempt.result.reward_usd??null,
        canonical_tracking_registered:attempt.result.canonical_tracking_registered===true,
      };
      break;
    }
  }
}
if(!out.external_effect){
  out.business_outcome=out.transient_errors.length ? 'market_temporarily_unavailable_retry_next_cycle' : 'no_safe_zero_cost_task_available';
}
process.stdout.write(JSON.stringify(out,null,2)+'\n');
if(!out.ok) process.exitCode=1;
