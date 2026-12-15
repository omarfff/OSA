import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

test('first-cash total cycle remains below outer VPS timeout', async () => {
  const src=await readFile(new URL('../tools/taskmarket-first-cash-worker.mjs', import.meta.url),'utf8');
  assert.match(src,/OSA_FIRST_CASH_TOTAL_BUDGET_MS\|\|420000/);
  assert.match(src,/remaining\(75000\)/);
  assert.match(src,/remaining\(300000\)/);
  assert.match(src,/cycle_time_budget_exhausted/);
});


test('first-cash claims only, keeps the time budget, and never falls back to a contest', async () => {
  const src=await readFile(new URL('../tools/taskmarket-first-cash-worker.mjs', import.meta.url),'utf8');
  assert.match(src,/OSA_TASKMARKET_MODE:'claim'/);
  assert.match(src,/OSA_TASKMARKET_ALLOW_PAID_ENTRY:'0'/);
  assert.doesNotMatch(src,/OSA_TASKMARKET_MODE:'bounty'/);
  assert.match(src,/no_safe_zero_cost_task_available/);
  await import('../tests/first-dollar-claim-only.mjs');
});
