import test from 'node:test';
import assert from 'node:assert/strict';
import {mkdtemp, rm, writeFile, readFile} from 'node:fs/promises';
import {join} from 'node:path';
import {spawnSync} from 'node:child_process';
import {tmpdir} from 'node:os';
import {buildArtifact, staticEligibility} from '../tools/taskmarket-worker.mjs';

const prefix='Deliverable: a text file saying ';
for(const [name,quoted,expected] of [
 ['decimal', '"Temperature: 21.5 °C".','Temperature: 21.5 °C'],
 ['trailing period','"Ready."','Ready.'],
 ['internal periods','"Done. Thanks."','Done. Thanks.'],
 ['apostrophe',`"It's done."`,"It's done."],
 ['paired single quotes',"'Ready.'",'Ready.'],
 ['curly quotes','“تم. شكرًا!”','تم. شكرًا!'],
 ['exact padding','“  Green  ”.','  Green  '],
]){
 test('exact text preserves '+name,async()=>{
  const result=await buildArtifact({description:prefix+quoted});
  assert.equal(result.ok,true); assert.equal(result.provider,'deterministic');
  assert.deepEqual(Buffer.from(result.artifact),Buffer.from(expected));
  const dir=await mkdtemp(join(tmpdir(),'osa-literal-test-'));
  try {
   const file=join(dir,'result.txt');
   await writeFile(file,result.artifact,{encoding:'utf8',mode:0o600});
   assert.deepEqual(await readFile(file),Buffer.from(expected));
  } finally {await rm(dir,{recursive:true,force:true});}
 });
}

for(const [name,quoted] of [
 ['unquoted','Done.'],
 ['mismatched','“Done"'],
 ['unterminated','"Temperature: 21.5 °C'],
 ['extra text','"Done." Also include the results.'],
 ['second line','"First\\nSecond"'.replace('\\n','\n')],
 ['blank','"   "'],
 ['oversized','"'+('x'.repeat(201))+'"'],
 ['private data request','"password"'],
]){
 test('invalid literal contract fails closed: '+name,async()=>{
  assert.deepEqual(await buildArtifact({description:prefix+quoted}),{ok:false,reason:'unsupported_exact_text_contract'});
 });
}

test('model brief exceeding full input budget fails before any model invocation',async()=>{
 const description='Write a concise summary. '+ 'Context. '.repeat(720)+'End the answer with CUP-27.';
 assert.ok(description.length>6000);
 assert.deepEqual(await buildArtifact({description}),{ok:false,reason:'task_description_exceeds_builder_limit'});
});

const shortClaim = {
  mode:'claim',status:'open',netReward:'1000000',zero_spend_entry:true,
  pendingActions:[{role:'worker',action:'claim',requiresPayment:false,paymentAmount:'0'}],
};
test('short exact literal admission and deterministic builder agree on exact bytes', async () => {
  for (const [description,expected] of [
    ['Deliverable: text file saying "OK".','OK'],
    ['Deliverable: text file saying “تم”','تم'],
    ['Deliverable: text file saying “ A ”',' A '],
    ["Deliverable: text file containing 'Y'",'Y'],
  ]) {
    assert.ok(description.length<40,description);
    assert.deepEqual(staticEligibility({...shortClaim,description},{firstCashClaimOnly:true}),{eligible:true,reasons:[],research_required:false});
    const built=await buildArtifact({...shortClaim,description});
    assert.equal(built.ok,true);
    assert.deepEqual(Buffer.from(built.artifact),Buffer.from(expected));
    assert.equal(built.provider,'deterministic');
  }
});

test('short malformed or underspecified tasks remain ineligible', () => {
  for (const description of [
    'Deliverable: text file saying OK.',
    'Deliverable: text file saying " ".',
    'Deliverable: text file saying "x',
    'Write a summary.',
    'Deliverable: text file saying "run"',
    'Deliverable: text file saying "x"\nY',
  ]) {
    assert.ok(description.length<40,description);
    const gate=staticEligibility({...shortClaim,description},{firstCashClaimOnly:true});
    assert.equal(gate.eligible,false,description);
    assert.ok(gate.reasons.includes('description_too_short'));
  }
});

test('short exact-text exception is not applied to a revision request', () => {
  const workerUrl=new URL('../tools/taskmarket-worker.mjs',import.meta.url).href;
  const program='import {staticEligibility} from '+JSON.stringify(workerUrl)+';console.log(JSON.stringify(staticEligibility('+JSON.stringify({...shortClaim,description:'Deliverable: text file saying "OK".'})+',{firstCashClaimOnly:true})));';
  const result=spawnSync(process.execPath,['--input-type=module','-e',program],{
    encoding:'utf8',timeout:5000,env:{OSA_TASKMARKET_REVISION_CONTEXT:'Synthetic revision feedback'},
  });
  assert.ifError(result.error);
  assert.equal(result.status,0,result.stderr);
  assert.ok(JSON.parse(result.stdout).reasons.includes('description_too_short'));
});
