import test from 'node:test';
import assert from 'node:assert/strict';
import {findSubmissionId,reportedSubmissionId} from '../tools/taskmarket-worker.mjs';

const owner='0x1111111111111111111111111111111111111111';
const other='0x2222222222222222222222222222222222222222';
const current='submission_current';
const old='submission_older';
const task='0x'+'a'.repeat(64);
const differentTask='0x'+'b'.repeat(64);
const row={id:current,workerAddress:owner,rejectedAt:null};
for (const [name,data,expected] of [
  ['accepts exact task-scoped receipt for this wallet',{data:{submissions:[row]}},current],
  ['accepts explicit task and normalized wallet',{submissions:[{...row,taskId:task,workerAddress:owner.toUpperCase()}]},current],
  ['rejects an exact ID from the wrong wallet',[{...row,workerAddress:other}],null],
  ['rejects a stale submission by the same wallet',[{...row,id:old}],null],
  ['rejects an ID appearing only in nested data',[{...row,id:old,artifact:{submissionId:current}}],null],
  ['rejects a different task',[{...row,taskId:differentTask}],null],
  ['rejects a rejected submission',[{...row,rejectedAt:'2026-01-01'}],null],
  ['rejects duplicate or conflicting records',[row,{...row,workerAddress:other}],null],
  ['rejects a failed listing even with a matching row',{ok:false,data:[row]},null],
]) test(name,()=>assert.equal(findSubmissionId(data,owner,current,task),expected));
test('requires an ID returned from the write',()=>assert.equal(findSubmissionId([row],owner,null,task),null));
test('reads the documented submit response',()=>assert.equal(reportedSubmissionId({data:{submissionId:current}}),current));
test('does not treat the task ID as the submission ID',()=>assert.equal(reportedSubmissionId({data:{id:task}}),null));
test('rejects conflicting submit response IDs',()=>assert.equal(reportedSubmissionId({submissionId:old,data:{submissionId:current}}),null));
