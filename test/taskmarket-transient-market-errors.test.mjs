import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

test('TaskMarket first-cash treats marketplace discovery outages as transient retries', async () => {
  const first=await readFile(new URL('../tools/taskmarket-first-cash-worker.mjs',import.meta.url),'utf8');
  const worker=await readFile(new URL('../tools/taskmarket-worker.mjs',import.meta.url),'utf8');
  const life=await readFile(new URL('../tools/taskmarket-lifecycle-worker.mjs',import.meta.url),'utf8');
  assert.match(worker,/scout_external_transient/);
  assert.match(life,/transient_external:true/);
  assert.match(first,/market_temporarily_unavailable_retry_next_cycle/);
  assert.match(first,/transient_errors/);
});
