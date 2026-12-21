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
  pendingActions: [{ role: 'worker', action: 'claim', requiresPayment: false, paymentAmount: '0' }],
};

function dryRun(prior) {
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
else if (key === 'task get ' + task.id) console.log(JSON.stringify({task}));
else if (key === 'task submissions ' + task.id) {
  if (process.env.PRIOR === 'error') process.exit(1);
  console.log(JSON.stringify(process.env.PRIOR === 'duplicate' ? [{wallet:process.env.WALLET}] : []));
} else process.exit(98);
`, { mode: 0o700 });
    const run = spawnSync(process.execPath, [worker], {
      cwd, encoding: 'utf8', timeout: 10000,
      env: { PATH: cwd, TRACE: trace, FIXTURE: JSON.stringify(candidate), WALLET: wallet, PRIOR: prior,
        OSA_TASKMARKET_WORKER_DRY_RUN: '1', OSA_TASKMARKET_FIRST_CASH_CLAIM_ONLY: '1' },
    });
    assert.ifError(run.error);
    assert.equal(run.status, 0, run.stderr);
    assert.deepEqual(readFileSync(trace, 'utf8').trim().split('\n').map(line => JSON.parse(line)), [
      ['address'], ['task', 'my-submissions'], ['task', 'get', id], ['task', 'submissions', id],
    ]);
    return JSON.parse(run.stdout);
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
}

test('eligible $1 Claim reaches the no-write dry-run result', () => {
  const result = dryRun('none');
  assert.equal(result.dry_run_only, true);
  assert.equal(result.external_effect, false);
  assert.equal(result.task_id, id);
  assert.equal(result.reward_usd, 1);
});

test('pre-claim duplicate and failed submissions lookup still block writes', () => {
  for (const [prior, reason] of [['duplicate', 'wallet_already_submitted'], ['error', 'submissions_lookup_failed']]) {
    const result = dryRun(prior);
    assert.equal(result.external_effect, false);
    assert.equal(result.business_outcome, 'no_safe_executable_candidate');
    assert.ok(result.considered[0].reasons.includes(reason));
  }
});
