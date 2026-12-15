import test from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';
import { staticEligibility } from '../tools/taskmarket-worker.mjs';

const run = promisify(execFile);
const scout = fileURLToPath(new URL('../tools/taskmarket-scout.mjs', import.meta.url));
const listing = {
  id: '0x' + 'a'.repeat(64), chainId: 8453, mode: 'claim', status: 'open',
  description: 'Write a concise explanatory paragraph comparing the provided labels and explaining the practical difference between them.',
  reward: '5000000', netReward: '2500000', stakeRequired: false,
  pendingActions: [{ role: 'worker', action: 'claim', requiresPayment: false }],
};
for (const fixture of [
  { name:'preserves fresh exact net units and passes admission', detail:{...listing,netReward:'700001'}, expected:'700001', allowed:true },
  { name:'rejects missing detail net instead of using the gross or list amount', detail:{...listing,netReward:null}, expected:null, allowed:false },
  { name:'rejects stale list amount when detail is unavailable', detail:null, expected:null, allowed:false },
  { name:'rejects out-of-range confirmed net despite eligible gross', detail:{...listing,netReward:'99999'}, expected:'99999', allowed:false },
  { name:'still rejects a verified identity gate', detail:{...listing,netReward:'700001',verifiedBy:['tap:identity:verified']}, expected:'700001', allowed:false },
]) test(fixture.name, async () => {
  const mock = [
    'const listing=' + JSON.stringify(listing),
    'const detail=' + JSON.stringify(fixture.detail),
    'globalThis.fetch = async (input) => {',
    '  const path = new URL(input).pathname;',
    '  if (path === "/api/tasks") return Response.json({tasks:[listing],hasMore:false});',
    '  if (path === "/api/tasks/" + listing.id) return detail ? Response.json(detail) : new Response(null,{status:503});',
    '  throw new Error("Unexpected fetch");',
    '}',
  ].join('\n');
  const { stdout } = await run(process.execPath, ['--import', 'data:text/javascript;base64,' + Buffer.from(mock).toString('base64'), scout], {
    env: {...process.env, OSA_TASKMARKET_API:'https://example.invalid', OSA_TASKMARKET_CHAIN_ID:'8453', OSA_TASKMARKET_MODE:'claim', OSA_TASKMARKET_SORTS:'newest'},
    timeout: 10000,
  });
  const [candidate] = JSON.parse(stdout).candidates;
  assert.equal(candidate.netReward, fixture.expected);
  assert.equal(staticEligibility(candidate,{firstCashClaimOnly:true}).eligible,fixture.allowed);
});
