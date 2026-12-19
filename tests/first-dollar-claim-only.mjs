import assert from 'node:assert/strict';
import {spawnSync} from 'node:child_process';
import {staticEligibility} from '../tools/taskmarket-worker.mjs';
import {mkdtempSync, mkdirSync, writeFileSync, copyFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {fileURLToPath} from 'node:url';
const dir=mkdtempSync(join(tmpdir(),'osa-first-dollar-test-'));
const wrapper='taskmarket-first-cash-worker.mjs';
mkdirSync(join(dir,'tools'));
copyFileSync(fileURLToPath(new URL('../tools/'+wrapper,import.meta.url)),join(dir,'tools',wrapper));
process.on('exit',()=>rmSync(dir,{recursive:true,force:true}));
writeFileSync(join(dir,'tools',"taskmarket-lifecycle-worker.mjs"),"const c=process.env.CASE;const r={ok:true,settled:[],revision_required:[]};\nif(c.endsWith('Revision')||c==='missingRevisionAction')r.revision_required=[{task_id:'synthetic',action:c==='missingRevisionAction'?null:{action:'submit',requiresPayment:c==='paidRevision'}}];\nif(c==='settled')r.settled=[{settlement_tx:'synthetic'}];console.log(JSON.stringify(r));\n");
writeFileSync(join(dir,'tools',"taskmarket-worker.mjs"),"const e=process.env,c=e.CASE;\nconst result={ok:c!=='429',mode:e.OSA_TASKMARKET_MODE,minimum:e.OSA_TASKMARKET_MIN_REWARD_USD,maximum:e.OSA_TASKMARKET_MAX_REWARD_USD,paid:e.OSA_TASKMARKET_ALLOW_PAID_ENTRY,target:e.OSA_TASKMARKET_TARGET_TASK_ID,strict:e.OSA_TASKMARKET_FIRST_CASH_CLAIM_ONLY,reason:c==='429'?'scout_external_transient':null,business_outcome:c==='empty'?'no_safe_executable_candidate':null,external_effect_uncertain:c==='uncertain',external_effect:['freeRevision','delivered','untracked'].includes(c),canonical_tracking_registered:c==='delivered'};\nconsole.log(JSON.stringify(result));\n");

let n=0;
const good={description:'Write a concise explanatory paragraph that compares three provided labels and clearly describes each difference.',mode:'claim',status:'open',netReward:'100000',zero_spend_entry:true,pendingActions:[{role:'worker',action:'claim',requiresPayment:false}]};
for(const [p,ok] of [[{},true],[{netReward:'10000000'},true],[{mode:'bounty'},false],[{netReward:'99999'},false],[{netReward:'10000001'},false],[{netReward:undefined},false],[{zero_spend_entry:false},false],[{verifiedBy:['tap:identity:verified']},false],[{stakeRequired:true},false],[{pendingActions:[{role:'worker',action:'claim'}]},false],[{pendingActions:[{role:'worker',action:'claim',requiresPayment:false,paymentAmount:'1'}]},false]]){assert.equal(staticEligibility({...good,...p},{firstCashClaimOnly:true}).eligible,ok);n++}
function run(s){
 const out=spawnSync(process.execPath,['tools/taskmarket-first-cash-worker.mjs'],{cwd:dir,encoding:'utf8',env:{...process.env,CASE:s,OSA_TASKMARKET_ALLOW_PAID_ENTRY:'1',OSA_TASKMARKET_TARGET_TASK_ID:'inherited',OSA_TASKMARKET_REVISION_CONTEXT:'inherited'}});
 assert.ok(out.stdout,out.stderr);return JSON.parse(out.stdout);
}
for(const [s,outcome,count] of [['empty','no_safe_zero_cost_task_available',2],['429','market_temporarily_unavailable_retry_next_cycle',2],['paidRevision','revision_needs_verified_free_submit_action',0],['missingRevisionAction','revision_needs_verified_free_submit_action',0],['freeRevision','revision_resubmitted',0],['settled','settlement_executed',0],['uncertain','claim_outcome_uncertain_reconcile_before_new_work',1],['delivered','exclusive_claim_delivered',1],['untracked','claim_delivered_tracking_needs_reconciliation',1]]){
 const r=run(s);assert.equal(r.business_outcome,outcome,s);assert.equal(r.attempts.length,count,s);
 for(const a of r.attempts){assert.equal(a.result.mode,'claim');assert.equal(a.result.minimum,'0.10');assert.equal(a.result.maximum,'10');assert.equal(a.result.paid,'0');assert.equal(a.result.target,'');assert.equal(a.result.strict,'1');}
 if(s==='freeRevision') assert.equal(r.revision_attempt.result.paid,'0');
 n++;
}
console.log(n+' regression scenarios passed; no real wallet, CLI, network, or payment used');
