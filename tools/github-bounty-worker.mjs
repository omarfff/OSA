#!/usr/bin/env node
import { execFile as execFileCb } from 'node:child_process';
import { promisify } from 'node:util';

const execFile = promisify(execFileCb);
const PY = process.env.OSA_BOUNTY_PYTHON || '/opt/osa-bounty-hunter/.venv/bin/python';
const APP = process.env.OSA_BOUNTY_APP || '/opt/osa-bounty-hunter/bounty_hunter.py';

async function bountyEnv() {
  const env={...process.env,FINANCIAL_BROADCAST_ENABLED:'false'};
  if (env.GITHUB_TOKEN || env.GH_CLI_BRIDGE_ENABLED != null) return env;
  const gh=env.GH_BINARY || '/usr/bin/gh';
  try {
    await execFile(gh,['auth','status'],{timeout:15000,maxBuffer:256*1024,env:{...process.env}});
    env.GH_CLI_BRIDGE_ENABLED='1';
  } catch {}
  return env;
}

const RUN_ENV=await bountyEnv();

async function run(args, timeout=240000) {
  try {
    const {stdout='',stderr=''}=await execFile(PY,[APP,...args],{
      timeout,maxBuffer:4*1024*1024,env:RUN_ENV
    });
    return {ok:true,code:0,stdout:String(stdout).trim(),stderr:String(stderr).trim()};
  } catch (err) {
    return {
      ok:false,code:Number.isInteger(err?.code)?err.code:1,
      stdout:String(err?.stdout||'').trim(),
      stderr:String(err?.stderr||err?.message||'').trim()
    };
  }
}

function parse(raw){
  try { return JSON.parse(String(raw||'').trim()); } catch { return null; }
}
function byKey(rows=[]){
  return new Map(rows.map(x=>[String(x?.key||x?.comment_url||x?.prepared_at||''),x]));
}

const beforeRun=await run(['summary'],60000);
const before=parse(beforeRun.stdout)||{};
const cycle=await run(['once'],240000);
const afterRun=await run(['summary'],60000);
const after=parse(afterRun.stdout)||{};

const beforeAttempts=byKey(before.recent_attempts||[]);
const newAttempts=(after.recent_attempts||[]).filter(x=>!beforeAttempts.has(String(x?.key||x?.comment_url||'')));
const beforePrep=byKey(before.recent_preparations||[]);
const newPreparations=(after.recent_preparations||[]).filter(x=>!beforePrep.has(String(x?.key||x?.prepared_at||'')));

const result={
  ok: cycle.ok && afterRun.ok && after?.ok===true,
  platform:'GitHub/Algora',
  external_effect:newAttempts.length>0,
  external_verified:newAttempts.length>0,
  effect_type:newAttempts.length?'bounty_attempt_claim_posted':null,
  attempt:newAttempts[0]||null,
  new_attempts:newAttempts,
  new_preparations:newPreparations,
  authenticated_write_available:after?.authenticated_write_available===true,
  auto_attempt:after?.auto_attempt===true,
  business_outcome:newAttempts.length
    ? 'external_bounty_attempt_created'
    : (newPreparations.length
        ? 'tested_bounty_prepared_no_external_claim'
        : (after?.authenticated_write_available===true
            ? 'no_new_tested_eligible_bounty'
            : 'github_write_auth_unavailable_or_no_tested_candidate')),
  financial_broadcast:false
};
process.stdout.write(JSON.stringify(result,null,2)+'\n');
if(!result.ok) process.exitCode=1;
