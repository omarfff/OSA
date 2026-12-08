import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

for (const rel of [
  '../supabase/sql/fix-makefun-claim-idempotency-2026-12-08.sql',
  '../supabase/sql/makefun-production-claim-sweep-2026-12-08.sql',
]) {
  test(`make.fun claim sweep is serialized in ${rel}`, async () => {
    const src=await readFile(new URL(rel, import.meta.url),'utf8');
    assert.match(src,/pg_advisory_xact_lock/);
    assert.match(src,/hashtext\(idem_key\)/);
    assert.doesNotMatch(src,/on conflict \(idempotency_key\)/i);
    assert.match(src,/already_in_flight/);
  });
}
