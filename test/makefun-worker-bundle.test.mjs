import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

test('make.fun bundle metadata uses only supported gap types', async () => {
  const src=await readFile(new URL('../tools/makefun-worker.py', import.meta.url),'utf8');
  assert.doesNotMatch(src, /--gap["']?\s*,\s*["']standing-directive=/);
  assert.match(src, /--prompt-origin["']?\s*,\s*["']handed-off["']/);
  assert.match(src, /--prompt-via["']?\s*,\s*["']OSA CEO standing owner revenue directive["']/);
});
