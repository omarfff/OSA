import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const source = new URL('../tools/taskmarket-worker.mjs', import.meta.url);
const id = '0x' + 'a'.repeat(64);
const wallet = '0x' + 'b'.repeat(40);
const candidate = {
  id, referenceCode: 'TSK-LOCAL-FIXTURE', mode: 'claim', status: 'open',
  description: 'Write a concise summary of the sample paragraph supplied in this fixture.',
  netReward: '1000000', net_reward_usd: 1, zero_spend_entry: true,
  terms: { releaseAllowed: true },
  termsAmounts: { releaseCostNow: '0' },
  pendingActions: [{ role: 'worker', action: 'claim', requiresPayment: false, paymentAmount: '0' }],
};

function workerFixture(prior, { scout = candidate, live = scout, dryRun = true } = {}) {
  const cwd = mkdtempSync(join(tmpdir(), 'taskmarket-preclaim-'));
  try {
    const root = join(cwd, 'tools');
    mkdirSync(root);
    const worker = join(root, 'taskmarket-worker.mjs');
    copyFileSync(source, worker);
    writeFileSync(join(root, 'taskmarket-scout.mjs'),
      "console.log(JSON.stringify({ok:true,candidates:[JSON.parse(process.env.FIXTURE)]}));\n");
    const trace = join(cwd, 'trace');
    writeFileSync(join(cwd, 'taskmarket'), `#!${process.execPath}
const fs = require('node:fs');
const [networkFlag, network, ...args] = process.argv.slice(2);
const task = JSON.parse(process.env.FIXTURE);
fs.appendFileSync(process.env.TRACE, JSON.stringify(args) + '\\n');
if (networkFlag !== '--network' || network !== 'base') process.exit(97);
const key = args.join(' ');
if (key === 'address') console.log(process.env.WALLET);
else if (key === 'task my-submissions') console.log('[]');
else if (key === 'task get ' + task.id) console.log(JSON.stringify({task:JSON.parse(process.env.LIVE_FIXTURE)}));
else if (key === 'task submissions ' + task.id) {
  if (process.env.PRIOR === 'error') process.exit(1);
  console.log(JSON.stringify(process.env.PRIOR === 'duplicate' ? [{wallet:process.env.WALLET}] : []));
} else process.exit(98);
`, { mode: 0o700 });
    const run = spawnSync(process.execPath, [worker], {
      cwd, encoding: 'utf8', timeout: 10000,
      env: { PATH: cwd, TRACE: trace, FIXTURE: JSON.stringify(scout), LIVE_FIXTURE: JSON.stringify(live), WALLET: wallet, PRIOR: prior,
        OSA_TASKMARKET_WORKER_DRY_RUN: dryRun ? '1' : '0', OSA_TASKMARKET_FIRST_CASH_CLAIM_ONLY: '1' },
    });
    assert.ifError(run.error);
    assert.equal(run.status, 0, run.stderr);
    const commands = readFileSync(trace, 'utf8').trim().split('\n').map(line => JSON.parse(line));
    return {result:JSON.parse(run.stdout),commands};
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
}

test('eligible $1 Claim reaches the no-write dry-run result', () => {
  const {result,commands} = workerFixture('none');
  assert.deepEqual(commands,[['address'],['task','my-submissions'],['task','get',id],['task','submissions',id]]);
  assert.equal(result.admission_only,true);
  assert.equal(result.artifact_built,false);
  assert.equal(result.dry_run_only, true);
  assert.equal(result.external_effect, false);
  assert.equal(result.task_id, id);
  assert.equal(result.reward_usd, 1);
});

test('pre-claim duplicate and failed submissions lookup still block writes', () => {
  for (const [prior, reason] of [['duplicate', 'wallet_already_submitted'], ['error', 'submissions_lookup_failed']]) {
    const {result,commands} = workerFixture(prior);
    assert.deepEqual(commands,[['address'],['task','my-submissions'],['task','get',id],['task','submissions',id]]);
    assert.equal(result.external_effect, false);
    assert.equal(result.business_outcome, 'no_safe_executable_candidate');
    assert.ok(result.considered[0].reasons.includes(reason));
  }
});

const withoutTerms = {...candidate};
delete withoutTerms.terms;
const withoutAmounts = {...candidate};
delete withoutAmounts.termsAmounts;
const longDescription = 'Write a concise summary. ' + 'Background context. '.repeat(325) + 'The output must end with CUP-27.';

for (const [name,live,reason] of [
  ['release explicitly disallowed', {...candidate,terms:{releaseAllowed:false}}, 'first_cash_release_not_allowed'],
  ['release terms omitted by fresh read',withoutTerms,'first_cash_release_not_allowed'],
  ['release terms have nonboolean truthy value', {...candidate,terms:{releaseAllowed:'true'}},'first_cash_release_not_allowed'],
  ['fresh release cost is positive', {...candidate,termsAmounts:{releaseCostNow:'1'}},'first_cash_release_cost_unverified_or_nonzero'],
  ['fresh release amounts absent',withoutAmounts,'first_cash_release_cost_unverified_or_nonzero'],
  ['fresh release cost is null', {...candidate,termsAmounts:{releaseCostNow:null}},'first_cash_release_cost_unverified_or_nonzero'],
  ['fresh description exceeds model budget', {...candidate,description:longDescription},'task_description_exceeds_builder_limit'],
]) test('first-cash Claim: ' + name + ' blocks real-mode writes', () => {
  const {result,commands}=workerFixture('none',{live,dryRun:false});
  assert.equal(result.external_effect,false);
  assert.equal(result.business_outcome,'no_safe_executable_candidate');
  assert.ok(result.considered[0].reasons.includes(reason));
  assert.deepEqual(commands,[['address'],['task','my-submissions'],['task','get',id]]);
});

test('already-held Claim remains on the existing submission path without new-claim release admission', () => {
  const held={...withoutTerms, status:'claimed', claimedBy:wallet,
    pendingActions:[{role:'worker',action:'submit',requiresPayment:false,paymentAmount:'0'}]};
  const {result,commands}=workerFixture('none',{scout:held,live:held});
  assert.equal(result.external_effect,false);
  assert.equal(result.admission_only,true);
  assert.deepEqual(commands,[['address'],['task','my-submissions'],['task','get',id],['task','submissions',id]]);
});

test('short exact-text Claim reaches admission-only dry run without writes', () => {
  const exact={...candidate,description:'Deliverable: text file saying "OK".'};
  assert.ok(exact.description.length<40);
  const {result,commands}=workerFixture('none',{scout:exact,live:exact});
  assert.equal(result.admission_only,true);
  assert.equal(result.artifact_built,false);
  assert.equal(result.external_effect,false);
  assert.deepEqual(commands,[['address'],['task','my-submissions'],['task','get',id],['task','submissions',id]]);
});

test('short exact-text exception does not bypass live release or identity verification', () => {
  const exact={...candidate,description:'Deliverable: text file saying "OK".'};
  for (const [live,reason] of [
    [{...exact,termsAmounts:{releaseCostNow:'1'}},'first_cash_release_cost_unverified_or_nonzero'],
    [{...exact,verifiedBy:['tap:identity:verified']},'verification_gate'],
    [{...exact,stakeRequired:true},'stake_required'],
    [{...exact,pendingActions:[{role:'worker',action:'claim',requiresPayment:true,paymentAmount:'1'}]},'worker_action_requires_payment'],
    [{...exact,description:'Deliverable: text file saying OK.'},'description_too_short'],
  ]) {
    const {result,commands}=workerFixture('none',{scout:exact,live,dryRun:false});
    assert.equal(result.external_effect,false);
    assert.ok(result.considered[0].reasons.includes(reason));
    assert.deepEqual(commands,[['address'],['task','my-submissions'],['task','get',id]]);
  }
});
