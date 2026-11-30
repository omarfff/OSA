#!/usr/bin/env node
import { loadRegistry, runAgentBrowser, classifyGate, normalizeTarget } from './osa-browser-runtime.mjs';

const DEFAULT_SITES = ['superteam','laborx','github-bounties'];
const MAX_TEXT = 12000;

function clean(text='') {
  return String(text).replace(/[\u0000-\u001f]+/g,' ').replace(/\s+/g,' ').trim();
}

function htmlToText(html='') {
  return String(html)
    .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi,' ')
    .replace(/<style\b[^>]*>[\s\S]*?<\/style>/gi,' ')
    .replace(/<noscript\b[^>]*>[\s\S]*?<\/noscript>/gi,' ')
    .replace(/<[^>]+>/g,'\n')
    .replace(/&nbsp;/gi,' ')
    .replace(/&amp;/gi,'&')
    .replace(/&lt;/gi,'<')
    .replace(/&gt;/gi,'>')
    .replace(/&#39;/g,"'")
    .replace(/&quot;/gi,'"')
    .slice(0,200000);

}

function jsonOpportunityText(raw='') {
  let value;
  try { value=JSON.parse(String(raw)); } catch { return String(raw); }
  const rows=Array.isArray(value)
    ? value
    : Array.isArray(value?.listings) ? value.listings
    : Array.isArray(value?.data) ? value.data
    : Array.isArray(value?.items) ? value.items
    : Array.isArray(value?.result?.items) ? value.result.items
    : Array.isArray(value?.result) ? value.result
    : [];
  if(!rows.length) return JSON.stringify(value).slice(0,200000);
  return rows.slice(0,120).map((x)=>{
    const labels=Array.isArray(x?.labels)
      ? x.labels.map((l)=>typeof l==='string'?l:(l?.name||'')).filter(Boolean).join(',')
      : '';
    const reward=x?.rewardAmount ?? x?.reward_amount ?? x?.reward ?? x?.totalReward ?? '';
    const token=x?.rewardToken ?? x?.reward_token ?? x?.token ?? '';
    const deadline=x?.deadline ?? x?.submissionDeadline ?? '';
    const access=x?.agentAccess ?? x?.agent_access ?? '';
    const url=x?.html_url ?? x?.url ?? (x?.slug?('https://superteam.fun/earn/listing/'+x.slug):'');
    return [
      'Opportunity:',x?.title||x?.name||'',
      '| Reward:',reward,token,
      '| Deadline:',deadline,
      '| AgentAccess:',access,
      '| Status:',x?.status||x?.state||'',
      '| Type:',x?.type||'',
      '| Labels:',labels,
      '| URL:',url
    ].join(' ');
  }).join('\n');
}

async function publicHttpFallback(site, timeoutMs) {
  const start=normalizeTarget(site,site.startUrl);
  const res=await fetch(start,{
    redirect:'follow',
    headers:{
      'accept':'application/json,text/html,application/xhtml+xml',
      'user-agent':'Mozilla/5.0 (compatible; OSA-Market-Scout/2.0; +https://github.com/omarfff/OSA)'
    },
    signal:AbortSignal.timeout(timeoutMs)
  });
  const finalUrl=normalizeTarget(site,res.url || start);
  if(!res.ok) return {ok:false,status:res.status,url:finalUrl,reason:`http_${res.status}`};
  const body=(await res.text()).slice(0,300000);
  const contentType=String(res.headers.get('content-type')||'');
  const text=(/json/i.test(contentType)?jsonOpportunityText(body):htmlToText(body)).slice(0,MAX_TEXT);
  return {ok:text.trim().length>0,status:res.status,url:finalUrl,text,content_type:contentType};
}

export function signalLines(text='') {
  const raw = String(text).split(/\r?\n/).map(clean).filter(Boolean);
  const keep = raw.filter((line) => /(?:\$|usdc|usd|bounty|reward|earn|job|project|hiring|paid|grant|challenge|prize|opportunit|مكاف|وظيف|فرص)/i.test(line));
  return [...new Set(keep)].slice(0,80).map((x)=>x.slice(0,500));
}

export function siteNames(env=process.env) {
  const configured=String(env.OSA_BROWSER_MARKET_SITES||'').split(',').map((x)=>x.trim()).filter(Boolean);
  return configured.length ? configured.slice(0,12) : DEFAULT_SITES;
}

export async function scanSite(name, registry, opts={}) {
  const site=registry.sites[name];
  if(!site) return {site:name,ok:false,reason:'site_not_registered'};
  const timeoutMs=Math.max(3000,Math.min(Number(opts.timeoutMs||8000),20000));

  let opened;
  try {
    opened=await runAgentBrowser(site,'open',[site.startUrl],opts);
  } catch(err) {
    opened={ok:false,stderr:String(err?.message||err)};
  }

  if(opened.ok) {
    const urlRes=await runAgentBrowser(site,'get',['url'],opts);
    const readRes=await runAgentBrowser(site,'read',[],opts);
    const url=clean(urlRes.stdout);
    const rawText=String(readRes.stdout||'');
    const text=(/^\s*[\[{]/.test(rawText)?jsonOpportunityText(rawText):rawText).slice(0,MAX_TEXT);
    const gate=classifyGate({text});
    const publicReadable=Boolean(urlRes.ok&&readRes.ok&&gate==='none'&&text.trim());
    return {
      site:name,
      ok:publicReadable,
      via:'browser',
      url,
      gate,
      public_readable:publicReadable,
      signals:signalLines(text),
      text_chars:text.length,
      errors:[urlRes.stderr,readRes.stderr].filter(Boolean).map(clean).join('\n').slice(0,1500),
    };
  }

  try {
    const fallback=await publicHttpFallback(site,timeoutMs);
    if(fallback.ok) {
      const gate=classifyGate({text:fallback.text,status:fallback.status});
      return {
        site:name,
        ok:gate==='none',
        via:'http_fallback',
        url:fallback.url,
        gate,
        public_readable:gate==='none',
        signals:signalLines(fallback.text),
        text_chars:fallback.text.length,
        browser_error:{
          reason:'open_failed',
          code:opened.code ?? null,
          timed_out:Boolean(opened.timed_out),
          stderr:clean(opened.stderr).slice(0,1000)
        },
        http_status:fallback.status
      };
    }
    return {
      site:name,ok:false,public_readable:false,reason:'browser_and_http_failed',
      browser_error:{code:opened.code ?? null,timed_out:Boolean(opened.timed_out),stderr:clean(opened.stderr).slice(0,1000)},
      http_error:fallback
    };
  } catch(err) {
    return {
      site:name,ok:false,public_readable:false,reason:'browser_and_http_failed',
      browser_error:{code:opened.code ?? null,timed_out:Boolean(opened.timed_out),stderr:clean(opened.stderr).slice(0,1000)},
      http_error:String(err?.message||err).slice(0,1000)
    };
  }
}

export async function runScout(opts={}) {
  const registry=await loadRegistry(opts.registryFile);
  const results=[];
  const timeoutMs=Math.max(3000,Math.min(Number((opts.env||process.env).OSA_BROWSER_MARKET_ACTION_TIMEOUT_MS||8000),20000));
  for(const name of siteNames(opts.env||process.env)) {
    try { results.push(await scanSite(name,registry,{...opts,timeoutMs})); }
    catch(err){ results.push({site:name,ok:false,public_readable:false,reason:String(err?.message||err).slice(0,500)}); }
  }
  const readable=results.filter((x)=>x.public_readable).map((x)=>x.site);
  const failed=results.filter((x)=>!x.public_readable).map((x)=>({site:x.site,reason:x.reason||x.gate||'unreadable'}));
  return {
    ok:readable.length>0,
    external_effect:false,
    mode:'public_read_only',
    degraded:readable.length>0 && readable.length<results.length,
    business_outcome:readable.length>0 ? 'market_sources_read' : 'all_market_sources_failed',
    sites_scanned:results.length,
    readable_sites:readable,
    failed_sites:failed,
    gated_sites:results.filter((x)=>x.gate&&x.gate!=='none').map((x)=>({site:x.site,gate:x.gate})),
    results,
  };
}

if(import.meta.url===new URL(process.argv[1], 'file://').href){
  runScout().then((r)=>{
    console.log(JSON.stringify(r,null,2));
    if(!r.ok) process.exitCode=2;
  }).catch((e)=>{
    console.error(JSON.stringify({ok:false,error:String(e?.message||e)}));
    process.exitCode=1;
  });
}
