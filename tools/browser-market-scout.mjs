#!/usr/bin/env node
import { loadRegistry, runAgentBrowser, classifyGate } from './osa-browser-runtime.mjs';

const DEFAULT_SITES = ['algora','superteam','laborx','layer3'];
const MAX_TEXT = 12000;

function clean(text='') {
  return String(text).replace(/[\u0000-\u001f]+/g,' ').replace(/\s+/g,' ').trim();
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
  const opened=await runAgentBrowser(site,'open',[site.startUrl],opts);
  if(!opened.ok) return {site:name,ok:false,reason:'open_failed',stderr:clean(opened.stderr).slice(0,1000)};
  const urlRes=await runAgentBrowser(site,'get',['url'],opts);
  const readRes=await runAgentBrowser(site,'read',[],opts);
  const url=clean(urlRes.stdout);
  const text=String(readRes.stdout||'').slice(0,MAX_TEXT);
  const gate=classifyGate({text});
  return {
    site:name,
    ok:Boolean(urlRes.ok&&readRes.ok),
    url,
    gate,
    public_readable:gate==='none',
    signals:signalLines(text),
    text_chars:text.length,
    errors:[urlRes.stderr,readRes.stderr].filter(Boolean).map(clean).join('\n').slice(0,1500),
  };
}

export async function runScout(opts={}) {
  const registry=await loadRegistry(opts.registryFile);
  const results=[];
  const timeoutMs=Math.max(3000,Math.min(Number((opts.env||process.env).OSA_BROWSER_MARKET_ACTION_TIMEOUT_MS||8000),20000));
  for(const name of siteNames(opts.env||process.env)) {
    try { results.push(await scanSite(name,registry,{...opts,timeoutMs})); }
    catch(err){ results.push({site:name,ok:false,reason:String(err?.message||err).slice(0,500)}); }
  }
  return {
    ok:true,
    external_effect:false,
    mode:'public_read_only',
    sites_scanned:results.length,
    readable_sites:results.filter((x)=>x.public_readable).map((x)=>x.site),
    gated_sites:results.filter((x)=>x.gate&&x.gate!=='none').map((x)=>({site:x.site,gate:x.gate})),
    results,
  };
}

if(import.meta.url===new URL(process.argv[1], 'file://').href){
  runScout().then((r)=>console.log(JSON.stringify(r,null,2))).catch((e)=>{
    console.error(JSON.stringify({ok:false,error:String(e?.message||e)}));
    process.exitCode=1;
  });
}
