import test from 'node:test';
import assert from 'node:assert/strict';
import { executionDecision, normalizeAgentArgs, planForGoal, publicUrlArg } from '../tools/agent-fabric.mjs';

const readAgent = { id: 'reader', access: 'read_only', args: 'none', enabled: true };
const writeAgent = { id: 'writer', access: 'write', args: 'passthrough', enabled: true };

test('read-only agents are allowed by default and writes are gated', () => {
  assert.equal(executionDecision(readAgent, {}).allowed, true);
  assert.equal(executionDecision(writeAgent, {}).allowed, false);
  assert.equal(executionDecision(writeAgent, { OSA_AGENT_ALLOW_WRITE: '1' }).allowed, true);
  assert.equal(executionDecision({ id: 'money', access: 'financial' }, { OSA_AGENT_ALLOW_WRITE: '1' }).allowed, false);
});

test('public URL arguments reject local and credential targets', () => {
  assert.match(publicUrlArg('https://example.com/path'), /^https:\/\/example\.com/);
  assert.throws(() => publicUrlArg('http://127.0.0.1:8080'), /private_target_not_allowed/);
  assert.throws(() => publicUrlArg('https://user:pass@example.com'), /credentials_or_fragment_not_allowed/);
});

test('argument policy is enforced', () => {
  assert.deepEqual(normalizeAgentArgs(readAgent, []), []);
  assert.throws(() => normalizeAgentArgs(readAgent, ['extra']), /agent_accepts_no_arguments/);
  assert.deepEqual(normalizeAgentArgs({ args: 'one_public_url' }, ['https://example.com']), ['https://example.com/']);
});

test('revenue goal plans revenue-first agents', () => {
  const agents = [
    { id: 'revenue-scout', args: 'none', enabled: true, access: 'read_only' },
    { id: 'lead-auditor', args: 'one_public_url', enabled: true, access: 'read_only' },
    { id: 'mcp-verifier', args: 'one_public_url', enabled: true, access: 'read_only' },
    { id: 'payment-watch', args: 'none', enabled: true, access: 'read_only' },
  ];
  const ids = planForGoal('نبغا دخل revenue وفلوس', agents).map((x) => x.id);
  assert.deepEqual(ids, ['revenue-scout']);
});


test('first-dollar TaskMarket goal plans scout then gated writer', () => {
  const agents = [
    { id: 'taskmarket-scout', args: 'none', enabled: true, access: 'read_only' },
    { id: 'taskmarket-first-cash', args: 'none', enabled: true, access: 'write' },
    { id: 'taskmarket-lifecycle', args: 'none', enabled: true, access: 'write' },
    { id: 'taskmarket-worker', args: 'none', enabled: true, access: 'write' },
    { id: 'revenue-scout', args: 'none', enabled: true, access: 'read_only' },
  ];
  const plan = planForGoal('first dollar TaskMarket Base USDC zero-spend task', agents);
  assert.deepEqual(plan.map((x) => x.id), ['taskmarket-scout', 'taskmarket-first-cash', 'taskmarket-lifecycle', 'taskmarket-worker']);
  assert.equal(plan[1].access, 'write');
});

test('NEAR revenue goal prefers the specialist path without duplicates', () => {
  const agents = [
    { id: 'near-market-scout', args: 'none', enabled: true, access: 'read_only' },
    { id: 'near-listing-spec', args: 'none', enabled: true, access: 'draft' },
    { id: 'payment-watch', args: 'none', enabled: true, access: 'read_only' },
    { id: 'revenue-scout', args: 'none', enabled: true, access: 'read_only' },
  ];
  const ids = planForGoal('NEAR Agent Market cross-owner paid settlement', agents).map((x) => x.id);
  assert.deepEqual(ids, ['near-market-scout', 'near-listing-spec', 'payment-watch']);
});


test('worldwide bounty goal includes public browser scout', () => {
  const agents = [
    { id: 'browser-market-scout', args: 'none', enabled: true, access: 'read_only' },
    { id: 'superteam-builder', args: 'passthrough', enabled: false, access: 'draft' },
    { id: 'superteam-submitter', args: 'passthrough', enabled: false, access: 'write' },
  ];
  const ids = planForGoal('worldwide paid bounty marketplace', agents).map((x) => x.id);
  assert.ok(ids.includes('browser-market-scout'));
});


test('explicit marketplace submit goal surfaces gated browser writer', () => {
  const agents = [
    { id: 'browser-market-scout', args: 'none', enabled: true, access: 'read_only' },
    { id: 'browser-market-writer', args: 'passthrough', enabled: true, access: 'write' },
  ];
  const plan = planForGoal('submit application to marketplace bounty', agents);
  assert.deepEqual(plan.map((x) => x.id), ['browser-market-scout', 'browser-market-writer']);
  assert.equal(plan[1].requires_args, true);
  assert.equal(plan[1].access, 'write');
});


test('global paid-market goal includes make.fun and GitHub bounty fallback lanes', () => {
  const agents = [
    { id: 'taskmarket-scout', args: 'none', enabled: true, access: 'read_only' },
    { id: 'taskmarket-first-cash', args: 'none', enabled: true, access: 'write' },
    { id: 'taskmarket-lifecycle', args: 'none', enabled: true, access: 'write' },
    { id: 'makefun-scout', args: 'none', enabled: true, access: 'read_only' },
    { id: 'makefun-auto-worker', args: 'none', enabled: true, access: 'write' },
    { id: 'taskmarket-worker', args: 'none', enabled: true, access: 'write' },
    { id: 'superteam-revenue-worker', args: 'none', enabled: true, access: 'write' },
    { id: 'github-bounty-worker', args: 'none', enabled: true, access: 'write' },
  ];
  const ids = planForGoal('advance best revenue path to first dollar worldwide paid bounty', agents).map((x) => x.id);
  assert.deepEqual(ids, [
    'taskmarket-scout',
    'taskmarket-first-cash',
    'taskmarket-lifecycle',
    'makefun-scout',
    'makefun-auto-worker',
    'taskmarket-worker',
    'superteam-revenue-worker',
    'github-bounty-worker',
  ]);
});


test('specific market goals stay on their own execution lane', () => {
  const agents = [
    { id: 'taskmarket-scout', args: 'none', enabled: true, access: 'read_only' },
    { id: 'taskmarket-first-cash', args: 'none', enabled: true, access: 'write' },
    { id: 'taskmarket-lifecycle', args: 'none', enabled: true, access: 'write' },
    { id: 'taskmarket-worker', args: 'none', enabled: true, access: 'write' },
    { id: 'makefun-scout', args: 'none', enabled: true, access: 'read_only' },
    { id: 'makefun-auto-worker', args: 'none', enabled: true, access: 'write' },
    { id: 'github-bounty-worker', args: 'none', enabled: true, access: 'write' },
    { id: 'superteam-revenue-worker', args: 'none', enabled: true, access: 'write' },
  ];
  assert.deepEqual(
    planForGoal('Submit one executable TaskMarket bounty', agents).map((x) => x.id),
    ['taskmarket-scout', 'taskmarket-first-cash', 'taskmarket-lifecycle', 'taskmarket-worker']
  );
  assert.deepEqual(
    planForGoal('Enter one executable make.fun cash bounty', agents).map((x) => x.id),
    ['makefun-scout', 'makefun-auto-worker']
  );
  assert.deepEqual(
    planForGoal('Attempt one tested GitHub/Algora bounty', agents).map((x) => x.id),
    ['github-bounty-worker']
  );
  assert.deepEqual(
    planForGoal('Submit one Superteam bounty', agents).map((x) => x.id),
    ['superteam-revenue-worker']
  );
});
