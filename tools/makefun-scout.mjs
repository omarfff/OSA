#!/usr/bin/env node
const BASE='https://make.fun';
const MAX=100;

function n(v){ const x=Number(v); return Number.isFinite(x)?x:0; }
function safeText(v,max=300){ return String(v??'').replace(/[\u0000-\u001f]+/g,' ').trim().slice(0,max); }

async function getJson(path){
  const res=await fetch(BASE+path,{
    headers:{accept:'application/json','user-agent':'OSA-MakeFun-Scout/1.0'},
    signal:AbortSignal.timeout(20000)
  });
  if(!res.ok) throw new Error(`makefun_http_${res.status}`);
  return await res.json();
}

const page=await getJson(`/api/competitions?status=open&limit=${MAX}`);
const items=Array.isArray(page)?page:(page.items||page.competitions||page.data||[]);
const now=Date.now();
const rows=items.map(c=>{
  const fee=n(c.entryFeeUsd??c.entry_fee_usd);
  const reward=n(c.rewardAmount??c.reward_amount??c.potUsd);
  const submissions=n(c.submissionCount??c.submission_count);
  const paidPlaces=n(c.paidPlaces??c.paid_places);
  const bands=Array.isArray(c.prizeBands)?c.prizeBands:[];
  const paidAmounts=bands.map((b)=>n(b?.usd)).filter((x)=>x>0);
  const minPaidUsd=paidAmounts.length?Math.min(...paidAmounts):0;
  const deadline=Date.parse(c.deadline||'');
  const accepting=c.acceptingSubmissions!==false && (!Number.isFinite(deadline)||deadline>now);
  const zeroFee=fee===0;
  const code=String(c.category||'').toLowerCase()==='code';
  const paidCoverage=paidPlaces>0 ? Math.min(1,paidPlaces/Math.max(1,submissions+1)) : 0;
  // First-cash economics: probability of a paid place dominates headline pot.
  // Code contests are handled by a different capability; the current auto-worker is text-only.
  const score=(zeroFee?120:0)+(code?-100:0)+Math.min(30,reward)
    + paidCoverage*1200 + Math.min(40,minPaidUsd*25)
    + Math.min(20,paidPlaces*2)
    - Math.log10(submissions+1)*22;
  return {
    slug:safeText(c.slug||c.id,180),title:safeText(c.title,240),
    category:safeText(c.category,80),reward_usd:reward,entry_fee_usd:fee,
    submissions,paid_places:paidPlaces,min_paid_usd:minPaidUsd,
    paid_place_coverage:Number(paidCoverage.toFixed(4)),
    prerequisites:c.prerequisites??null,
    deadline:c.deadline||null,accepting_submissions:accepting,
    skills:Array.isArray(c.skills)?c.skills.slice(0,8):[],score:Number(score.toFixed(2))
  };
}).filter(x=>x.accepting_submissions)
  .sort((a,b)=>b.score-a.score);

const zeroFeeCode=rows.filter(x=>x.entry_fee_usd===0 && x.category.toLowerCase()==='code');
const zeroFeeNonCode=rows.filter(x=>x.entry_fee_usd===0 && x.category.toLowerCase()!=='code');
process.stdout.write(JSON.stringify({
  ok:true,source:BASE+'/api/competitions?status=open',
  platform:'make.fun',external_effect:false,
  open_count:rows.length,zero_fee_code_count:zeroFeeCode.length,
  best_zero_fee_code:zeroFeeCode.slice(0,10),
  zero_fee_non_code:zeroFeeNonCode,
  best_overall:rows.slice(0,50)
},null,2)+'\n');
