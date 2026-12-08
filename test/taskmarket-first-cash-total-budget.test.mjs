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
