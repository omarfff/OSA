import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const script=new URL('../tools/taskmarket-first-cash-worker.mjs',import.meta.url);
const empty={ok:true,business_outcome:'no_safe_executable_candidate'};
function cycle(lifecycle, base=empty, tempo=empty){
  const cwd=mkdtempSync(join(tmpdir(),'first-cash-fixture-'));
  try{
    mkdirSync(join(cwd,'tools'));
    const stub=`const result=JSON.parse(process.env.FIXTURES)[import.meta.url.includes('lifecycle')?'lifecycle':process.env.OSA_TASKMARKET_NETWORK];
if(result===null) process.exit(1);
console.log(JSON.stringify(result));process.exitCode=result.ok===false?1:0;`;
    for(const name of ['taskmarket-lifecycle-worker','taskmarket-worker'])
      writeFileSync(join(cwd,'tools',name+'.mjs'),stub);
    const run=spawnSync(process.execPath,[decodeURIComponent(script.pathname)],{cwd,encoding:'utf8',env:{FIXTURES:JSON.stringify({lifecycle,base,tempo})},timeout:15000});
    return {value:JSON.parse(run.stdout),status:run.status};
  }finally{rmSync(cwd,{recursive:true,force:true});}
}
test('healthy empty result requires both successful market checks',()=>{
 const r=cycle({ok:true});assert.equal(r.status,0);assert.equal(r.value.attempts.length,2);assert.equal(r.value.business_outcome,'no_safe_zero_cost_task_available');
});
test('hard lifecycle failure does not open new work',()=>{
 const r=cycle(null);assert.equal(r.status,1);assert.equal(r.value.attempts.length,0);assert.equal(r.value.business_outcome,'lifecycle_check_failed');
});
test('transient lifecycle failure does not open new work',()=>{
 const r=cycle({ok:false,transient_external:true});assert.equal(r.status,0);assert.equal(r.value.attempts.length,0);assert.equal(r.value.business_outcome,'market_temporarily_unavailable_retry_next_cycle');
});
test('hard and transient market failures are not an empty market',()=>{
 assert.equal(cycle({ok:true},{ok:false,reason:'taskmarket_wallet_unavailable'}).value.business_outcome,'claim_scan_failed');
 assert.equal(cycle({ok:true},{ok:false,reason:'scout_external_transient'}).value.business_outcome,'market_temporarily_unavailable_retry_next_cycle');
});
for(const reason of ['claim_build_failed_and_release_failed','claim_dry_run_failed_and_release_failed','claim_submit_failed_and_release_failed','pre_submit_refresh_failed_and_release_failed','pre_submit_gate_changed_and_release_failed']){
 test(reason+' stops before switching networks and preserves task identity',()=>{
  const r=cycle({ok:true},{ok:false,reason,task_id:'TSK-FIXTURE',external_effect_uncertain:true});
  assert.equal(r.status,1);assert.equal(r.value.attempts.length,1);assert.deepEqual(r.value.active_task,{network:'base',task_id:'TSK-FIXTURE'});
  assert.equal(r.value.business_outcome,'claim_outcome_uncertain_reconcile_before_new_work');
 });
}
test('unknown child result stops instead of attempting another claim',()=>{
 const r=cycle({ok:true},null);assert.equal(r.status,1);assert.equal(r.value.attempts.length,1);assert.equal(r.value.business_outcome,'claim_outcome_uncertain_reconcile_before_new_work');
});
test('reported settlement and tracked delivery retain their distinct outcomes',()=>{
 assert.equal(cycle({ok:true,settled:[{task_id:'TSK-FIXTURE'}]}).value.business_outcome,'settlement_executed');
 const r=cycle({ok:true},{ok:true,external_effect:true,canonical_tracking_registered:true,task_id:'TSK-FIXTURE'});
 assert.equal(r.value.business_outcome,'exclusive_claim_delivered');assert.equal(r.value.attempts.length,1);
});
