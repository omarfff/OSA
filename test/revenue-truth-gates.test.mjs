import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';

async function src(path){ return await readFile(new URL('../'+path, import.meta.url),'utf8'); }

test('make.fun failed submissions are terminal', async()=>{
  const s=await src('supabase/functions/osa-makefun-result-watch/index.ts');
  assert.match(s,/TERMINAL_FAILURES/);
  assert.match(s,/submission_failed/);
  assert.match(s,/state!==["']submission_failed["']/);
});

test('make.fun worker requires external readback verification', async()=>{
  const s=await src('tools/makefun-worker.py');
  assert.match(s,/submission_validation_state/);
  assert.match(s,/external_verified = bool/);
  assert.match(s,/competition_entry_failed_validation/);
});

test('make.fun auto worker does not equate id creation with success', async()=>{
  const s=await src('tools/makefun-auto-worker.mjs');
  assert.match(s,/submission\.external_verified===true/);
  assert.match(s,/competition_entry_verified/);
});

test('TaskMarket watcher backs off after 429', async()=>{
  const s=await src('supabase/functions/osa-taskmarket-settlement-watch/index.ts');
  assert.match(s,/rate_limited_until/);
  assert.match(s,/Math\.max\(e\.retryAfterMs,60\*60_000\)/);
});

test('canonical revenue excludes pending claims', async()=>{
  const s=await src('supabase/functions/osa-canonical-revenue-push/index.ts');
  assert.match(s,/e\.status='fulfilled'/);
  assert.doesNotMatch(s,/e\.status in \('fulfilled','pending_claim'\)/);
});


test('make.fun claim requires explicit tax-status confirmation', async()=>{
  const x=await src('tools/makefun-claim-worker.py');
  assert.match(x,/OSA_MAKEFUN_TAX_STATUS_CONFIRMED/);
  assert.match(x,/tax_status_not_explicitly_confirmed/);
});


test('text-only make.fun worker blocks code contests', async()=>{
  const x=await src('tools/makefun-worker.py');
  assert.match(x,/category.*code/);
  assert.match(x,/fastest solver/);
});

test('make.fun auto-worker keeps a configurable free-entry paid-place floor', async()=>{
  const x=await src('tools/makefun-auto-worker.mjs');
  assert.match(x,/paid_place_coverage/);
  assert.match(x,/OSA_MAKEFUN_MIN_FREE_PAID_COVERAGE/);
  assert.match(x,/0\.0003/);
  assert.doesNotMatch(x,/best_zero_fee_code\|\|/);
});


test('make.fun auto-worker prefilters to executable text lane', async()=>{
  const x=await src('tools/makefun-auto-worker.mjs');
  assert.match(x,/toLowerCase\(\)==='code'/);
  assert.match(x,/c\.prerequisites!=null/);
});


test('TaskMarket literal microtask path bypasses long-form artifact minimum safely', async()=>{
  const x=await src('tools/taskmarket-worker.mjs');
  assert.match(x,/literalTextDeliverable/);
  assert.match(x,/Exact literal text deliverable requested by the task/);
  assert.match(x,/deliver\|deliverable\|provide/);
});

test('targeted free TaskMarket bounty is classified as zero-spend', async()=>{
  const x=await src('tools/taskmarket-worker.mjs');
  assert.match(x,/mode==='bounty' && numberOrZero\(task\?\.submissionCount\)<50/);
  assert.match(x,/\['claim','bounty'\]\.includes\(mode\)/);
});


test('TaskMarket CLI data envelope is unwrapped before live eligibility checks', async()=>{
  const x=await src('tools/taskmarket-worker.mjs');
  assert.match(x,/value\.data\?\.task/);
  assert.match(x,/if \(value\.data && typeof value\.data === 'object'\) return value\.data/);
});


test('TaskMarket rejects unverified GitHub PR prerequisites before artifact work', async()=>{
  const x=await src('tools/taskmarket-worker.mjs');
  assert.match(x,/eligible\|existing\|your own/);
  assert.match(x,/formal\\s\+proof\\s\+credit/);
  assert.match(x,/workparty/);
});


test('make.fun auto-worker inspects full brief for hidden prerequisites', async()=>{
  const x=await src('tools/makefun-auto-worker.mjs');
  assert.match(x,/competitionDetail/);
  assert.match(x,/hiddenPrerequisiteReasons/);
  assert.match(x,/hidden_media_deliverable/);
  assert.match(x,/hidden_onchain_or_account_prerequisite/);
  assert.match(x,/hidden_prerequisite_gate/);
});


test('make.fun text worker records Gemini provider and usage', async()=>{
  const x=await src('tools/makefun-worker.py');
  assert.match(x,/OSA_GEMINI_API_KEY/);
  assert.match(x,/generateContent/);
  assert.match(x,/usageMetadata/);
  assert.match(x,/osa-gemini-builder/);
});

test('make.fun first-cash cron uses Gemini on zero-fee text lane', async()=>{
  const x=await src('supabase/sql/makefun-first-cash-cycle-2026-12-15.sql');
  assert.match(x,/OSA_MAKEFUN_PROVIDER=gemini/);
  assert.match(x,/gemini-3\.5-flash-lite/);
  assert.match(x,/entry_fee_usd_max/);
});


test('make.fun first-cash cron serializes same-bucket retries', async()=>{
  const x=await src('supabase/sql/makefun-first-cash-cycle-2026-12-15.sql');
  assert.match(x,/pg_advisory_xact_lock/);
  assert.match(x,/idempotency_key=idem_key/);
  assert.match(x,/already_ran_this_bucket/);
});


test('make.fun auto-worker scans full zero-fee non-code lane before build cap', async()=>{
  const scout=await src('tools/makefun-scout.mjs');
  const worker=await src('tools/makefun-auto-worker.mjs');
  assert.match(scout,/zero_fee_non_code/);
  assert.match(worker,/scan\?\.zero_fee_non_code/);
  assert.match(worker,/buildAttempts>=MAX/);
});


test('make.fun simple-text gate allows the standard main.py and /output interface', async()=>{
  const x=await src('tools/makefun-worker.py');
  const block=x.slice(x.indexOf('unsupported = ('),x.indexOf('if str(detail.get("category")'));
  assert.doesNotMatch(block,/"main\.py"/);
  assert.doesNotMatch(block,/"\/output\/"/);
  assert.match(block,/"hidden test"/);
  assert.match(block,/"fastest solver"/);
});


test('make.fun first-cash cooldown recognizes verified submissions outside cron-origin tasks', async()=>{
  const x=await src('supabase/sql/makefun-first-cash-cycle-2026-12-15.sql');
  assert.match(x,/competition_entry_submitted/);
  assert.match(x,/external_verified/);
  const cooldown=x.slice(x.indexOf('select q.id into recent_effect'),x.indexOf('if recent_effect is not null'));
  assert.doesNotMatch(cooldown,/requested_by/);
});
