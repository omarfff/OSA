import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

test('make.fun local Qwen builder disables thinking so content is not starved', async () => {
  const src=await readFile(new URL('../tools/makefun-worker.py', import.meta.url),'utf8');
  assert.match(src, /["']think["']\s*:\s*False/);
  assert.match(src, /message["']?\)\s*or\s*\{\}\)\.get\(["']content["']\)/);
});
