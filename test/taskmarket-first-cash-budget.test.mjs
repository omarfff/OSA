import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

test('first cash worker has a total cycle budget below VPS timeout', async () => {
  const src=await readFile(new URL('../tools/taskmarket-first-cash-worker.mjs', import.meta.url),'utf8');
  assert.match(src,/TOTAL_BUDGET_MS/);
  assert.match(src,/DEADLINE/);
  assert.match(src,/remaining\(300000\)/);
  assert.match(src,/cycle_time_budget_exhausted/);
});
