#!/usr/bin/env node
import { loadRegistry, runAgentBrowser, classifyGate, normalizeTarget } from './osa-browser-runtime.mjs';

const DEFAULT_SITES = ['superteam','laborx','github-bounties'];
const MAX_TEXT = 12000;
const MAX_STRUCTURED_OPPORTUNITIES = 30;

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

function jsonRows(value) {
  return Array.isArray(value)
    ? value
    : Array.isArray(value?.listings) ? value.listings
    : Array.isArray(value?.data) ? value.data
    : Array.isArray(value?.items) ? value.items
    : Array.isArray(value?.result?.items) ? value.result.items
    : Array.isArray(value?.result) ? value.result
    : [];
}

function numericReward(value, text='') {
  const direct = typeof value === 'object' && value ? (value.amount ?? value.value) : value;
  const n = Number(String(direct ?? '').replace(/,/g,''));
  if (Number.isFinite(n) && n > 0) return n;
  const m=String(text||'').match(/(?:\$|USD\s*)(\d[\d,]*(?:\.\d+)?)/i);
  if(!m) return null;
  const parsed=Number(m[1].replace(/,/g,''));
  return Number.isFinite(parsed) && parsed>0 ? parsed : null;
}

function labelNames(value) {
  return Array.isArray(value)
    ? value.map((x)=>typeof x==='string'?x:(x?.name||'')).filter(Boolean)
    : [];
}

function githubRepoFromApi(url='') {
  const m=String(url).match(/api\.github\.com\/repos\/([^/]+\/[^/]+)/i);
  return m ? m[1] : null;
}

function scoreOpportunity(o) {
  let score=0;
  if(o.status==='open') score+=10;
  if(Number(o.reward_amount)>0) score+=35;
  if(/bounty|reward|paid/i.test(o.title||'')) score+=5;

  if(['AGENT_ALLOWED','AGENT_ONLY'].includes(o.agent_access)) score+=35;
  if(o.agent_access==='HUMAN_ONLY') score-=60;

  if(o.source==='github-bounties' && Number(o.reward_amount)>0) score+=10;

  const competition=Number(o.competition_count);
  if(Number.isFinite(competition)) {
    if(competition===0) score+=15;
    else if(competition<=5) score+=10;
    else if(competition<=15) score+=3;
    else if(competition>100) score-=30;
    else if(competition>50) score-=20;
  }
  return Math.max(0,Math.min(100,score));
}

export function jsonOpportunities(raw='', source='unknown') {
  let value;
  try { value=JSON.parse(String(raw)); } catch { return []; }
  const rows=jsonRows(value);
  const out=[];

  for(const x of rows.slice(0,150)) {
    if(!x || typeof x!=='object') continue;
    const title=clean(x.title||x.name,400);
    const body=clean(x.body||x.description,1500);
    const labels=labelNames(x.labels);
    const status=clean(x.status||x.state,40).toLowerCase();
    const access=clean(x.agentAccess||x.agent_access,40).toUpperCase() || null;
    const reward=numericReward(
      x.rewardAmount ?? x.reward_amount ?? x.reward ?? x.totalReward,
      `${title} ${body}`
    );
    const token=clean(x.rewardToken||x.reward_token||x.token,40)
      || (/(?:\$\s*\d|USD\s*\d)/i.test(`${title} ${body}`) ? 'USD' : null);
    const slug=clean(x.slug,220);
    const url=clean(
      x.html_url || x.url ||
      (source==='superteam' && slug ? `https://superteam.fun/earn/listing/${slug}` : ''),
      1000
    ) || null;
    const externalKey=clean(x.id||x.node_id||url||slug,500);
    if(!externalKey || !title) continue;

    const competitionRaw = x?._count?.Submissions ?? x?._count?.submissions ?? x?.submissionCount ?? x?.comments;
    const competition = Number.isFinite(Number(competitionRaw)) ? Number(competitionRaw) : null;
    const repo = clean(x.repository_url ? githubRepoFromApi(x.repository_url) : x.repository,300) || null;

    const o={
      source,
      external_key:externalKey,
      title,
      url,
      reward_amount:reward,
      reward_currency:token,
      deadline:x.deadline||x.submissionDeadline||x.submission_deadline||null,
      agent_access:access,
      status:status || 'unknown',
      type:clean(x.type||x.listingType,60)||null,
      competition_count:competition,
      repository:repo,
      labels,
      executable_hint:
        (source==='superteam' && ['AGENT_ALLOWED','AGENT_ONLY'].includes(access))
        || (source==='github-bounties' && Number(reward)>0 && (competition===null || competition<=15)),
    };
    o.score=scoreOpportunity(o);
    out.push(o);
  }

  return out;
}

function jsonOpportunityText(raw='', source='unknown') {
  const opportunities=jsonOpportunities(raw,source);
  if(opportunities.length) {
    return opportunities.slice(0,120).map((x)=>[
      'Opportunity:',x.title,
      '| Reward:',x.reward_amount ?? '',x.reward_currency ?? '',
      '| Deadline:',x.deadline ?? '',
      '| AgentAccess:',x.agent_access ?? '',
      '| Status:',x.status ?? '',
      '| Competition:',x.competition_count ?? '',
      '| Score:',x.score,
      '| URL:',x.url ?? ''
    ].join(' ')).join('\n');
  }
  try { return JSON.stringify(JSON.parse(String(raw))).slice(0,200000); }
  catch { return String(raw); }
}

async function publicHttpFallback(name, site, timeoutMs) {
  const start=normalizeTarget(site,site.startUrl);
  const res=await fetch(start,{
    redirect:'follow',
    headers:{
      'accept':'application/json,text/html,application/xhtml+xml',
      'user-agent':'Mozilla/5.0 (compatible; OSA-Market-Scout/3.0; +https://github.com/omarfff/OSA)'
    },
    signal:AbortSignal.timeout(timeoutMs)
  });
  const finalUrl=normalizeTarget(site,res.url || start);
  if(!res.ok) return {ok:false,status:res.status,url:finalUrl,reason:`http_${res.status}`,opportunities:[]};
  const body=(await res.text()).slice(0,300000);
  const contentType=String(res.headers.get('content-type')||'');
  const isJson=/json/i.test(contentType)||/^\s*[\[{]/.test(body);
  const opportunities=isJson?jsonOpportunities(body,name):[];
  const text=(isJson?jsonOpportunityText(body,name):htmlToText(body)).slice(0,MAX_TEXT);
  return {ok:text.trim().length>0,status:res.status,url:finalUrl,text,content_type:contentType,opportunities};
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
  if(!site) return {site:name,ok:false,reason:'site_not_registered',opportunities:[]};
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
    const isJson=/^\s*[\[{]/.test(rawText);
    const opportunities=isJson?jsonOpportunities(rawText,name):[];
    const text=(isJson?jsonOpportunityText(rawText,name):rawText).slice(0,MAX_TEXT);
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
      opportunities,
      text_chars:text.length,
      errors:[urlRes.stderr,readRes.stderr].filter(Boolean).map(clean).join('\n').slice(0,1500),
    };
  }

  try {
    const fallback=await publicHttpFallback(name,site,timeoutMs);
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
        opportunities:fallback.opportunities||[],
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
      site:name,ok:false,public_readable:false,reason:'browser_and_http_failed',opportunities:[],
      browser_error:{code:opened.code ?? null,timed_out:Boolean(opened.timed_out),stderr:clean(opened.stderr).slice(0,1000)},
      http_error:fallback
    };
  } catch(err) {
    return {
      site:name,ok:false,public_readable:false,reason:'browser_and_http_failed',opportunities:[],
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
    catch(err){ results.push({site:name,ok:false,public_readable:false,reason:String(err?.message||err).slice(0,500),opportunities:[]}); }
  }
  const readable=results.filter((x)=>x.public_readable).map((x)=>x.site);
  const failed=results.filter((x)=>!x.public_readable).map((x)=>({site:x.site,reason:x.reason||x.gate||'unreadable'}));
  const topOpportunities=results
    .flatMap((x)=>Array.isArray(x.opportunities)?x.opportunities:[])
    .filter((x)=>x.score>=20 && x.status!=='closed')
    .sort((a,b)=>(b.executable_hint-a.executable_hint)||(b.score-a.score)||((b.reward_amount||0)-(a.reward_amount||0)))
    .slice(0,MAX_STRUCTURED_OPPORTUNITIES);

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
    structured_opportunity_count:topOpportunities.length,
    top_opportunities:topOpportunities,
    results,
  };
}

if(import.meta.url===new URL(process.argv[1], 'file://').href){
  runScout().then((r)=>{
    console.log(JSON.stringify(r,null,2));
    const marker=Buffer.from(JSON.stringify(r.top_opportunities||[]),'utf8').toString('base64');
    console.log(`OSA_MARKET_SIGNALS_B64=${marker}`);
    if(!r.ok) process.exitCode=2;
  }).catch((e)=>{
    console.error(JSON.stringify({ok:false,error:String(e?.message||e)}));
    process.exitCode=1;
  });
}
