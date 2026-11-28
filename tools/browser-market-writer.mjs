#!/usr/bin/env node
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  classifyGate,
  loadRegistry,
  normalizeTarget,
  runAgentBrowser,
  siteStatus,
} from './osa-browser-runtime.mjs';

const MAX_ACTIONS = 8;
const MAX_JOB_BYTES = 8192;
const SAFE_WRITE_COMMANDS = new Set(['fill','type','select','click','press']);
const PAYMENT_OR_SIGNATURE_GATE = /(?:checkout|payment method|pay now|connect wallet|wallet connection|deposit|stake|submission fee|entry fee|gas fee|sign (?:this )?message|signature request)/i;

function clean(value, max=12000) {
  return String(value ?? '').replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f]+/g,' ').trim().slice(0,max);
}

export function parseJob(raw) {
  const text=String(raw ?? '');
  if(!text || Buffer.byteLength(text,'utf8')>MAX_JOB_BYTES) throw new Error('browser_writer_job_size_invalid');
  let job;
  try { job=JSON.parse(text); } catch { throw new Error('browser_writer_job_invalid_json'); }
  if(!job || typeof job!=='object' || Array.isArray(job)) throw new Error('browser_writer_job_object_required');
  if(!/^[a-z0-9-]+$/.test(String(job.site||''))) throw new Error('browser_writer_site_invalid');
  if(!Array.isArray(job.actions) || job.actions.length<1 || job.actions.length>MAX_ACTIONS) throw new Error('browser_writer_actions_invalid');
  return job;
}

export function writePolicyDecision(site,job) {
  const policy=site?.submissionPolicy || {};
  if(policy.configured!==true) return {allowed:false,reason:'submission_policy_not_configured'};
  if(site?.authEvidence?.configured!==true) return {allowed:false,reason:'site_auth_evidence_not_configured'};
  const actions=policy.actions;
  const order=policy.order;
  if(!actions || typeof actions!=='object' || Array.isArray(actions) || !Array.isArray(order) || !order.length) {
    return {allowed:false,reason:'submission_policy_incomplete'};
  }
  const ids=job.actions.map((x)=>String(x?.id||''));
  if(ids.some((id)=>!/^[a-z0-9_-]+$/.test(id))) return {allowed:false,reason:'job_action_id_invalid'};
  if(ids.length!==order.length || ids.some((id,i)=>id!==String(order[i]))) return {allowed:false,reason:'job_action_order_not_exact'};

  for(const step of job.actions) {
    const spec=actions[step.id];
    if(!spec || typeof spec!=='object') return {allowed:false,reason:`action_not_registered:${step.id}`};
    const command=String(spec.command||'').toLowerCase();
    if(!SAFE_WRITE_COMMANDS.has(command)) return {allowed:false,reason:`action_command_not_safe:${step.id}`};
    if(!spec.selector || typeof spec.selector!=='string' || spec.selector.length>500) return {allowed:false,reason:`action_selector_invalid:${step.id}`};
    if(spec.irreversible===true && policy.allowIrreversible!==true) return {allowed:false,reason:`irreversible_action_not_authorized:${step.id}`};

    const acceptsValue=['fill','type','select','press'].includes(command);
    if(acceptsValue) {
      if(typeof step.value!=='string') return {allowed:false,reason:`action_value_required:${step.id}`};
      const max=Math.max(1,Math.min(Number(spec.maxLength||4000),12000));
      if(step.value.length>max || step.value.includes('\u0000')) return {allowed:false,reason:`action_value_invalid:${step.id}`};
    } else if(Object.prototype.hasOwnProperty.call(step,'value')) {
      return {allowed:false,reason:`action_value_forbidden:${step.id}`};
    }
  }

  const post=policy.postCondition || {};
  if(!post.urlIncludes?.length && !post.requiredText?.length && !post.absentText?.length) {
    return {allowed:false,reason:'submission_postcondition_missing'};
  }
  return {allowed:true,reason:'registered_submission_policy'};
}

export function pageRiskDecision(text='',status=null) {
  const gate=classifyGate({text,status});
  if(gate!=='none') return {allowed:false,reason:gate};
  if(PAYMENT_OR_SIGNATURE_GATE.test(String(text))) return {allowed:false,reason:'payment_or_signature_gate'};
  return {allowed:true,reason:'page_safe_for_registered_action'};
}

export function verifyRule(rule,evidence={}) {
  const url=String(evidence.url||'');
  const text=String(evidence.text||'');
  const risk=pageRiskDecision(text,evidence.status);
  if(!risk.allowed) return {verified:false,reason:risk.reason};
  if(rule.urlIncludes?.length && !rule.urlIncludes.some((x)=>url.includes(String(x)))) return {verified:false,reason:'url_postcondition_failed'};
  if(rule.requiredText?.some((x)=>!text.includes(String(x)))) return {verified:false,reason:'required_text_missing'};
  if(rule.absentText?.some((x)=>text.includes(String(x)))) return {verified:false,reason:'forbidden_text_present'};
  return {verified:true,reason:'postcondition_verified'};
}

async function readEvidence(site,opts={}) {
  const u=await runAgentBrowser(site,'get',['url'],opts);
  const r=await runAgentBrowser(site,'read',[],opts);
  return {
    ok:u.ok&&r.ok,
    url:clean(u.stdout,3000),
    text:String(r.stdout||'').slice(0,30000),
    errors:[u.stderr,r.stderr].filter(Boolean).map((x)=>clean(x,1000)).join('\n'),
  };
}

export async function runWriter(rawJob,{registryFile,env=process.env,timeoutMs}={}) {
  const job=parseJob(rawJob);
  const registry=await loadRegistry(registryFile);
  const site=registry.sites[job.site];
  if(!site) return {ok:false,external_effect:false,reason:'site_not_registered',site:job.site};

  const policyDecision=writePolicyDecision(site,job);
  if(!policyDecision.allowed) return {ok:true,external_effect:false,business_outcome:policyDecision.reason,site:job.site};

  const policy=site.submissionPolicy;
  const opts={env,timeoutMs:timeoutMs||Math.max(3000,Math.min(Number(env.OSA_BROWSER_WRITE_ACTION_TIMEOUT_MS||10000),20000))};
  const target=policy.targetUrl ? normalizeTarget(site,policy.targetUrl) : site.startUrl;
  const opened=await runAgentBrowser(site,'open',[target],opts);
  if(!opened.ok) return {ok:false,external_effect:false,reason:'writer_open_failed',site:job.site};

  const auth=await siteStatus(site,opts);
  if(!auth.ok || auth.auth?.verified!==true || auth.gate!=='none') {
    return {ok:true,external_effect:false,business_outcome:auth.auth?.reason||auth.gate||'auth_not_verified',site:job.site};
  }

  const before=await readEvidence(site,opts);
  if(!before.ok) return {ok:false,external_effect:false,reason:'writer_preflight_read_failed',site:job.site};
  const preRisk=pageRiskDecision(before.text);
  if(!preRisk.allowed) return {ok:true,external_effect:false,business_outcome:preRisk.reason,site:job.site};

  const executed=[];
  let irreversibleExecuted=false;
  for(const step of job.actions) {
    const spec=policy.actions[step.id];
    const beforeStep=await readEvidence(site,opts);
    if(!beforeStep.ok) return {ok:false,external_effect:irreversibleExecuted,external_effect_uncertain:irreversibleExecuted,reason:'writer_step_preflight_failed',site:job.site,executed};
    const risk=pageRiskDecision(beforeStep.text);
    if(!risk.allowed) return {ok:true,external_effect:irreversibleExecuted,external_effect_uncertain:irreversibleExecuted,business_outcome:risk.reason,site:job.site,executed};

    const args=[spec.selector];
    if(['fill','type','select','press'].includes(spec.command)) args.push(step.value);
    const out=await runAgentBrowser(site,spec.command,args,opts);
    if(!out.ok) {
      return {ok:false,external_effect:irreversibleExecuted,external_effect_uncertain:irreversibleExecuted,reason:`writer_action_failed:${step.id}`,site:job.site,executed};
    }
    executed.push(step.id);
    if(spec.irreversible===true) irreversibleExecuted=true;
  }

  const after=await readEvidence(site,opts);
  if(!after.ok) return {ok:false,external_effect:irreversibleExecuted,external_effect_uncertain:irreversibleExecuted,reason:'writer_postcondition_read_failed',site:job.site,executed};
  const verified=verifyRule(policy.postCondition,after);
  if(!verified.verified) {
    return {ok:false,external_effect:irreversibleExecuted,external_effect_uncertain:irreversibleExecuted,reason:verified.reason,site:job.site,executed};
  }

  return {
    ok:true,
    external_effect:irreversibleExecuted,
    external_verified:irreversibleExecuted,
    platform:job.site,
    action_ids:executed,
    postcondition:verified.reason,
    payment_authorized:false,
    identity_action_authorized:false,
    terms_acceptance_authorized:false,
  };
}

async function main() {
  const raw=process.argv[2]||'';
  const result=await runWriter(raw);
  process.stdout.write(JSON.stringify(result,null,2)+'\n');
  if(!result.ok) process.exitCode=1;
}

if(process.argv[1]&&path.resolve(process.argv[1])===fileURLToPath(import.meta.url)){
  main().catch((err)=>{
    process.stderr.write(JSON.stringify({ok:false,external_effect:false,error:clean(err?.message||err,1000)})+'\n');
    process.exitCode=1;
  });
}
