import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

test('make.fun worker requires the official check before submit-ready build', async () => {
  const src=await readFile(new URL('../tools/makefun-worker.py', import.meta.url),'utf8');
  assert.match(src, /["']check["']/);
  assert.match(src, /--transcripts/);
  assert.match(src, /makefun_official_check_failed/);
  assert.match(src, /official_check_passed["']?\s*:\s*True/);
});
