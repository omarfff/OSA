import test from 'node:test';
import assert from 'node:assert/strict';
import {mkdtemp, rm, writeFile, readFile} from 'node:fs/promises';
import {join} from 'node:path';
import {tmpdir} from 'node:os';
import {buildArtifact} from '../tools/taskmarket-worker.mjs';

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
