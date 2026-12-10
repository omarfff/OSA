import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..');

function runScout(env){
  return new Promise((resolve,reject)=>{
    const p=spawn(process.execPath,['tools/taskmarket-scout.mjs'],{
      cwd:ROOT,env:{...process.env,...env},stdio:['ignore','pipe','pipe']
    });
    let out='',err='';
    p.stdout.on('data',d=>out+=d);
    p.stderr.on('data',d=>err+=d);
    p.on('error',reject);
    p.on('close',code=>resolve({code,out,err}));
  });
}

test('claim-only scout defines MODE and sends mode=claim to discovery', async () => {
  const seen=[];
  const taskId='0x'+'a'.repeat(64);
  const server=http.createServer((req,res)=>{
    const u=new URL(req.url,'http://127.0.0.1');
    seen.push(u);
    res.setHeader('content-type','application/json');
    if(u.pathname==='/api/tasks'){
      res.end(JSON.stringify({
        tasks:[{
          id:taskId,chainId:8453,referenceCode:'TSK-CLAIMTEST',mode:'claim',
          status:'open',reward:'100000',netReward:'100000',submissionCount:0,
          recentActivityCount:0,stakeRequired:false,stakeBps:0,
          description:'Write a concise three-paragraph product description for a fictional notebook.',
          pendingActions:[{role:'worker',action:'claim',requiresPayment:false,paymentAmount:null}],
          identity:[],verifiedBy:[],submissionWindowOpen:true
        }]
      }));
      return;
    }
    if(u.pathname===`/api/tasks/${taskId}`){
      res.end(JSON.stringify({
        id:taskId,chainId:8453,referenceCode:'TSK-CLAIMTEST',mode:'claim',
        status:'open',reward:'100000',netReward:'100000',submissionCount:0,
        recentActivityCount:0,stakeRequired:false,stakeBps:0,
        description:'Write a concise three-paragraph product description for a fictional notebook.',
        pendingActions:[{role:'worker',action:'claim',requiresPayment:false,paymentAmount:null}],
        identity:[],verifiedBy:[],submissionWindowOpen:true
      }));
      return;
    }
    res.statusCode=404; res.end('{}');
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  try{
    const {port}=server.address();
    const r=await runScout({
      OSA_TASKMARKET_API:`http://127.0.0.1:${port}`,
      OSA_TASKMARKET_MODE:'claim',
      OSA_TASKMARKET_SORTS:'newest,reward_desc',
      OSA_TASKMARKET_LIMIT:'10',
      OSA_TASKMARKET_TIMEOUT_MS:'5000'
    });
    assert.equal(r.code,0,r.err);
    const body=JSON.parse(r.out);
    assert.equal(body.ok,true);
    assert.equal(body.candidates[0].mode,'claim');
    const listRequests=seen.filter(u=>u.pathname==='/api/tasks');
    assert.equal(listRequests.length,2);
    assert.ok(listRequests.every(u=>u.searchParams.get('mode')==='claim'));
  } finally {
    await new Promise(resolve=>server.close(resolve));
  }
});


test('scout follows nextCursor and can surface an ungated later-page task', async () => {
  const seen=[];
  const gated='0x'+'b'.repeat(64);
  const ungated='0x'+'c'.repeat(64);
  const server=http.createServer((req,res)=>{
    const u=new URL(req.url,'http://127.0.0.1');
    seen.push(u);
    res.setHeader('content-type','application/json');
    if(u.pathname==='/api/tasks'){
      const cursor=u.searchParams.get('cursor');
      if(!cursor){
        res.end(JSON.stringify({tasks:[{
          id:gated,chainId:4217,referenceCode:'TSK-GATED',mode:'bounty',status:'open',
          reward:'35000000',netReward:'35000000',submissionCount:1,recentActivityCount:0,
          stakeRequired:false,stakeBps:0,identity:[],verifiedBy:['tap:identity:verified']
        }],hasMore:true,nextCursor:'page-2'}));
      }else{
        res.end(JSON.stringify({tasks:[{
          id:ungated,chainId:4217,referenceCode:'TSK-UNGATED',mode:'bounty',status:'open',
          reward:'1000000',netReward:'1000000',submissionCount:0,recentActivityCount:0,
          stakeRequired:false,stakeBps:0,identity:[],verifiedBy:[]
        }],hasMore:false,nextCursor:null}));
      }
      return;
    }
    if(u.pathname===`/api/tasks/${ungated}`){
      res.end(JSON.stringify({
        id:ungated,chainId:4217,referenceCode:'TSK-UNGATED',mode:'bounty',status:'open',
        reward:'1000000',netReward:'1000000',submissionCount:0,recentActivityCount:0,
        stakeRequired:false,stakeBps:0,identity:[],verifiedBy:[],
        description:'Write a concise product summary from the facts supplied in this task description only.',
        pendingActions:[{role:'worker',action:'submit',requiresPayment:false,paymentAmount:null}],
        submissionWindowOpen:true
      }));
      return;
    }
    if(u.pathname===`/api/tasks/${gated}`){
      res.end(JSON.stringify({
        id:gated,chainId:4217,referenceCode:'TSK-GATED',mode:'bounty',status:'open',
        reward:'35000000',netReward:'35000000',submissionCount:1,recentActivityCount:0,
        stakeRequired:false,stakeBps:0,identity:[],verifiedBy:['tap:identity:verified'],
        description:'Write a concise product summary from the supplied facts.',
        pendingActions:[{role:'worker',action:'submit',requiresPayment:false,paymentAmount:null}],
        submissionWindowOpen:true
      }));
      return;
    }
    res.statusCode=404; res.end('{}');
  });
  await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
  try{
    const {port}=server.address();
    const r=await runScout({
      OSA_TASKMARKET_API:`http://127.0.0.1:${port}`,
      OSA_TASKMARKET_MODE:'bounty',
      OSA_TASKMARKET_NETWORK:'tempo',
      OSA_TASKMARKET_CHAIN_ID:'4217',
      OSA_TASKMARKET_SORTS:'newest',
      OSA_TASKMARKET_LIMIT:'10',
      OSA_TASKMARKET_MAX_PAGES:'3',
      OSA_TASKMARKET_TIMEOUT_MS:'5000'
    });
    assert.equal(r.code,0,r.err);
    const body=JSON.parse(r.out);
    assert.equal(body.ok,true);
    assert.ok(seen.some(u=>u.searchParams.get('cursor')==='page-2'));
    assert.equal(body.candidates[0].id,ungated);
  } finally {
    await new Promise(resolve=>server.close(resolve));
  }
});
