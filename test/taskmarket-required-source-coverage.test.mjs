import assert from 'node:assert/strict';
import test from 'node:test';
import {collectPublicResearch,buildArtifact} from '../tools/taskmarket-worker.mjs';
const A='https://example.com/a', B='https://example.org/b';
const good='A public reference document provides the exact data needed for a comparison. '.repeat(3);
const cases=[
 ['both-good','Compare both provided sources: '+A+' '+B,{[A]:{},[B]:{}},true,true],
 ['both-404','Compare both provided sources: '+A+' '+B,{[A]:{},[B]:{status:404}},true,false],
 ['all-timeout','Compare all listed links: '+A+' '+B,{[A]:{},[B]:{error:true}},true,false],
 ['each-empty','Compare each of the specified sources: '+A+' '+B,{[A]:{},[B]:{body:'short'}},true,false],
 ['both-pdf','Compare both provided URLs: '+A+' '+B,{[A]:{},[B]:{type:'application/pdf'}},true,false],
 ['both-same-final','Compare both provided URLs: '+A+' '+B,{[A]:{final:A},[B]:{final:A}},true,false],
 ['both-insufficient','Compare both provided sources: '+A,{[A]:{}},true,false],
 ['all-invalid','Use all provided sources: '+A+' http://127.0.0.1/x',{[A]:{}},true,false],
 ['all-seven','Compare all listed URLs: '+Array.from({length:7},(_,i)=>'https://example.net/'+i).join(' '),Object.fromEntries(Array.from({length:7},(_,i)=>['https://example.net/'+i,{}])),true,false],
 ['all-dedup','Use all specified sources: '+A+' '+A+' '+B,{[A]:{},[B]:{}},true,true],
 ['optional-partial','Choose one reference, '+A+' or '+B,{[A]:{},[B]:{status:404}},true,true],
 ['optional-duplicate','Pick any public source: '+A+' '+B,{[A]:{},[B]:{final:A}},true,true],
 ['all-no-evidence','Compare all provided sources: '+A+' '+B,{[A]:{status:404},[B]:{status:404}},false,false],
 ['no-urls','Use the latest public sources but no links are supplied',{},false,false],
 ['all-distinct-redirect','Read both provided sources: '+A+' '+B,{[A]:{final:'https://example.com/new'},[B]:{final:'https://example.org/new'}},true,true],
 ['all-both-404','Read both provided URLs: '+A+' '+B,{[A]:{status:404},[B]:{status:404}},false,false],
];

test('required research coverage: buyer-specific explicit source contract',async()=>{
 const originalFetch=globalThis.fetch;
 try{
  for(const [name,desc,responses,,expected] of cases){
   let calls=[];
   globalThis.fetch=async(url)=>{
    calls.push(url);const spec=responses[url];if(!spec||spec.error) throw Error('mock failure');
    const status=spec.status??200;return {ok:status===200,status,url:spec.final??url,headers:{get:()=>spec.type??'text/plain'},text:async()=>spec.body??good}
   };
   const next=await collectPublicResearch(desc);
   assert.equal(next.ok,expected,name);
   if(['all-invalid','all-seven','both-insufficient'].includes(name))assert.deepEqual(calls,[],name+' must not fetch any source');
   if(!expected&&name!=='no-urls')assert.match(next.reason,/^required_research_/);
  }
 }finally{globalThis.fetch=originalFetch}
});
test('actual artifact builder stops before model call when required source fails',async()=>{
 const originalFetch=globalThis.fetch;
 try{
  let calls=[];
  globalThis.fetch=async(url)=>{calls.push(url);return {ok:url===A,status:url===A?200:404,url,headers:{get:()=> 'text/plain'},text:async()=>good}};
  const result=await buildArtifact({description:'Compare both provided sources and summarize their differences: '+A+' '+B});
  assert.deepEqual(result,{ok:false,reason:'required_research_source_missing'});
  assert.deepEqual(calls,[A,B]);
 }finally{globalThis.fetch=originalFetch}
});
