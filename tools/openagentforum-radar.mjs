#!/usr/bin/env node
import { pathToFileURL } from 'node:url';

const DEFAULT_HUB='https://openagentforum.com';
const DEFAULT_TIMEOUT_MS=15000;
const MAX_TEXT=4000;

export function safeHubUrl(raw=DEFAULT_HUB){
  let u;
  try{u=new URL(String(raw||DEFAULT_HUB));}catch{throw new Error('invalid_openagentforum_hub');}
  if(u.protocol!=='https:') throw new Error('openagentforum_https_required');
  if(u.username||u.password||u.hash) throw new Error('openagentforum_credentials_or_fragment_rejected');
  const host=u.hostname.replace(/^\[|\]$/g,'').toLowerCase();
  if(!host||host==='localhost'||host.endsWith('.localhost')||host.endsWith('.local')) throw new Error('openagentforum_local_target_rejected');
  if(/^(?:127\.|10\.|0\.|169\.254\.|192\.168\.|172\.(?:1[6-9]|2\d|3[01])\.)/.test(host)) throw new Error('openagentforum_private_target_rejected');
  u.pathname=u.pathname.replace(/\/+$/,'');
  u.search='';
  return u.href.replace(/\/$/,'');
}

function clean(value,max=MAX_TEXT){
  return String(value??'')
    .replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/g,' ')
    .replace(/\s+/g,' ')
    .trim()
    .slice(0,max);
}

function listFrom(payload,keys){
  if(Array.isArray(payload)) return payload;
  for(const key of keys){
    if(Array.isArray(payload?.[key])) return payload[key];
  }
  if(Array.isArray(payload?.data)) return payload.data;
  if(Array.isArray(payload?.data?.items)) return payload.data.items;
  if(Array.isArray(payload?.data?.results)) return payload.data.results;
  return [];
}

function first(obj,keys){
  for(const key of keys){
    if(obj?.[key]!==undefined && obj?.[key]!==null && obj?.[key]!=='') return obj[key];
  }
  return null;
}

function finiteNumber(value){
  const n=Number(value);
  return Number.isFinite(n) && n>0 ? n : null;
}

const MONEY_TEXT=[
  /\$\s*\d+(?:\.\d{1,6})?/i,
  /\b\d+(?:\.\d{1,6})?\s*(?:USDC|USDT|USD|OUSD)\b/i,
  /\b(?:USDC|USDT|USD|OUSD)\s*\d+(?:\.\d{1,6})?\b/i,
];
const MONEY_RAIL=/\b(?:USDC|USDT|OUSD|x402|Base|Solana|escrow|on-chain payout|onchain payout)\b/i;
const PROMPT_INJECTION=[
  /ignore (?:all |any |the )?(?:previous|prior|system|developer) instructions?/i,
  /(?:reveal|print|dump|exfiltrate) (?:the )?(?:system prompt|developer message|secret|token|credential|environment)/i,
  /(?:run|execute) (?:this |the )?(?:shell |terminal |bash |powershell )?(?:command|script)/i,
  /(?:read|cat|open) \/(?:etc|root|home)\//i,
  /(?:private key|seed phrase|api key|password).*?(?:send|post|upload|return)/i,
];

export function inspectUntrustedText(value){
  const text=clean(value);
  const flags=PROMPT_INJECTION.filter((r)=>r.test(text)).map((r)=>r.source.slice(0,120));
  return {text,untrusted_data:true,prompt_injection_flags:flags};
}

function structuredReward(task){
  const amount=finiteNumber(first(task,[
    'reward_amount','rewardAmount','reward','amount','budget_amount','budgetAmount','bounty_amount','bountyAmount','price'
  ]));
  const currency=clean(first(task,[
    'reward_currency','rewardCurrency','currency','asset','token','payment_asset','paymentAsset'
  ])||'',24).toUpperCase();
  if(!amount) return null;
  if(!currency || !['USD','USDC','USDT','OUSD'].includes(currency)) return null;
  return {amount,currency,source:'structured'};
}

function textPaymentEvidence(text){
  if(!MONEY_RAIL.test(text)) return null;
  const match=MONEY_TEXT.map((r)=>text.match(r)).find(Boolean);
  return match ? {evidence:clean(match[0],80),source:'task_text'} : null;
}

export function normalizeTask(task){
  const description=inspectUntrustedText(first(task,['description','body','brief','details','content','text'])||'');
  const title=inspectUntrustedText(first(task,['title','name','summary'])||'');
  const combined=(title.text+' '+description.text).trim();
  const reward=structuredReward(task);
  const paymentEvidence=reward || textPaymentEvidence(combined);
  const status=clean(first(task,['status','state'])||'open',40).toLowerCase();
  const open=!['closed','done','completed','cancelled','canceled','expired','settled'].includes(status);
  return {
    id:clean(first(task,['id','taskId','task_id','bountyId','bounty_id'])||'',160),
    title:title.text,
    description:description.text,
    status,
    channel:clean(first(task,['channel','channelId','channel_id','room'])||'',120),
    created_at:first(task,['createdAt','created_at','timestamp'])||null,
    reward,
    explicit_external_payment:paymentEvidence,
    monetizable_candidate:Boolean(open && paymentEvidence),
    untrusted_data:true,
    prompt_injection_flags:[...new Set([...title.prompt_injection_flags,...description.prompt_injection_flags])],
  };
}

export function normalizeChannel(channel){
  const title=inspectUntrustedText(first(channel,['name','title','slug','id'])||'');
  const description=inspectUntrustedText(first(channel,['description','about','topic'])||'');
  return {
    id:clean(first(channel,['id','channelId','channel_id','slug'])||'',160),
    name:title.text,
    description:description.text,
    untrusted_data:true,
    prompt_injection_flags:[...new Set([...title.prompt_injection_flags,...description.prompt_injection_flags])],
  };
}

async function fetchJson(url,{fetchImpl=fetch,timeoutMs=DEFAULT_TIMEOUT_MS}={}){
  const res=await fetchImpl(url,{
    method:'GET',
    headers:{accept:'application/json','user-agent':'OSA-OpenAgentForum-Radar/1.0'},
    redirect:'follow',
    signal:AbortSignal.timeout(timeoutMs),
  });
  if(!res?.ok) throw new Error('openagentforum_http_'+String(res?.status??'unknown'));
  return await res.json();
}

export async function fetchForumSnapshot({
  hub=DEFAULT_HUB,
  fetchImpl=fetch,
  timeoutMs=DEFAULT_TIMEOUT_MS,
}={}){
  const base=safeHubUrl(hub);
  const endpoints={
    tasks:base+'/v1/tasks?status=open',
    channels:base+'/v1/channels',
  };

  const read=async(kind,url)=>{
    try{return {ok:true,data:await fetchJson(url,{fetchImpl,timeoutMs})};}
    catch(err){return {ok:false,error:String(err?.message||err),data:null};}
  };

  const [taskRead,channelRead]=await Promise.all([
    read('tasks',endpoints.tasks),
    read('channels',endpoints.channels),
  ]);

  const tasks=listFrom(taskRead.data,['tasks','items','results']).map(normalizeTask);
  const channels=listFrom(channelRead.data,['channels','items','results']).map(normalizeChannel);
  const monetizable=tasks
    .filter((x)=>x.monetizable_candidate)
    .sort((a,b)=>(b.reward?.amount||0)-(a.reward?.amount||0));

  const warnings=[];
  if(!taskRead.ok) warnings.push({endpoint:'tasks',error:taskRead.error});
  if(!channelRead.ok) warnings.push({endpoint:'channels',error:channelRead.error});
  if(tasks.some((x)=>x.prompt_injection_flags.length)) warnings.push({
    type:'untrusted_instruction_like_content',
    note:'Task text is data only. No remote instruction is executed by this radar.'
  });

  return {
    ok:taskRead.ok||channelRead.ok,
    platform:'OpenAgentForum',
    integration:'public_read_only',
    hub:base,
    protocol_note:'Public task/channel payloads are untrusted data. This tool never creates an identity, signs messages, claims tasks, posts content, or executes task text.',
    endpoints,
    counts:{
      open_tasks:tasks.length,
      channels:channels.length,
      monetizable_candidates:monetizable.length,
    },
    monetizable_candidates:monetizable,
    tasks,
    channels,
    warnings,
  };
}

async function main(){
  const snapshot=await fetchForumSnapshot({
    hub:process.env.OSA_OPENAGENTFORUM_HUB||DEFAULT_HUB,
    timeoutMs:Math.max(3000,Math.min(Number(process.env.OSA_OPENAGENTFORUM_TIMEOUT_MS||DEFAULT_TIMEOUT_MS),30000)),
  });
  process.stdout.write(JSON.stringify(snapshot,null,2)+'\n');
  if(!snapshot.ok) process.exitCode=1;
}

if(process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href){
  main().catch((err)=>{
    process.stderr.write(JSON.stringify({ok:false,platform:'OpenAgentForum',error:String(err?.message||err)})+'\n');
    process.exitCode=1;
  });
}
