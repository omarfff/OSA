// Offline quality diagnostic. No marketplace, network, model, or payment calls.
// Stable fixture IDs and independent expected labels. This is NOT a live submit gate.
import test from 'node:test';
import assert from 'node:assert/strict';
import { artifactQuality } from '../tools/taskmarket-worker.mjs';

const irrelevant = 'This response describes a general process for evaluating tasks and reviewing instructions. '.repeat(5);
const cases = [
  { id:'temp-correct', request:'Report the supplied temperature as Temperature: 21 °C', answer:'Temperature: 21 °C', accepted:['Temperature: 21 °C'], expected:'pass' },
  { id:'temp-wrong', request:'Report the supplied temperature as Temperature: 21 °C', answer:'Temperature: 12 °C', accepted:['Temperature: 21 °C'], expected:'fail' },
  { id:'temp-padded', request:'Report the supplied temperature as Temperature: 21 °C only', answer:'Temperature: 21 °C\n'+irrelevant, accepted:['Temperature: 21 °C'], expected:'fail' },
  { id:'temp-irrelevant', request:'Report the supplied temperature as Temperature: 21 °C', answer:irrelevant, accepted:['Temperature: 21 °C'], expected:'fail' },
  { id:'sum-correct', request:'Return only the sum of 4 and 5', answer:'9', accepted:['9'], expected:'pass' },
  { id:'sum-wrong', request:'Return only the sum of 4 and 5', answer:'10', accepted:['9'], expected:'fail' },
  { id:'sum-fluff', request:'Return only the sum of 4 and 5', answer:irrelevant, accepted:['9'], expected:'fail' },
  { id:'arabic-correct', request:'Copy exactly مرحبًا يا عمر', answer:'مرحبًا يا عمر', accepted:['مرحبًا يا عمر'], expected:'pass' },
  { id:'arabic-changed', request:'Copy exactly مرحبًا يا عمر', answer:'مرحبا يا عمر', accepted:['مرحبًا يا عمر'], expected:'fail' },
  { id:'space-exact', request:'Copy exactly A  B (two spaces)', answer:'A  B', accepted:['A  B'], expected:'pass' },
  { id:'space-collapsed', request:'Copy exactly A  B (two spaces)', answer:'A B', accepted:['A  B'], expected:'fail' },
  { id:'code-correct', request:'Report sample inventory ID K-17 exactly', answer:'K-17', accepted:['K-17'], expected:'pass' },
  { id:'code-wrong', request:'Report sample inventory ID K-17 exactly', answer:'K-71', accepted:['K-17'], expected:'fail' },
  { id:'alt-one', request:'Return label YES or Yes', answer:'YES', accepted:['YES','Yes'], expected:'pass' },
  { id:'alt-two', request:'Return label YES or Yes', answer:'Yes', accepted:['YES','Yes'], expected:'pass' },
  { id:'alt-wrong', request:'Return label YES or Yes', answer:'yes, absolutely', accepted:['YES','Yes'], expected:'fail' },
  { id:'blank', request:'Return status ready', answer:'', accepted:['ready'], expected:'fail' },
  { id:'refusal', request:'Return status ready', answer:"I cannot", accepted:['ready'], expected:'fail' },
  { id:'subjective-short', request:'Write a good joke in one line, at most 25 words', answer:'My calendar needs a holiday.', maxWords:25, oneLine:true, expected:'needs_review' },
  { id:'subjective-long', request:'Write a good joke in one line, at most 25 words', answer:irrelevant, maxWords:25, oneLine:true, expected:'fail' },
  { id:'subjective-multiline', request:'Write a good joke in one line, at most 25 words', answer:'First line.\nSecond line.', maxWords:25, oneLine:true, expected:'fail' },
  { id:'subjective-boring', request:'Write an original joke in one line, at most 25 words', answer:'The battery is at three percent.', maxWords:25, oneLine:true, expected:'needs_review' },
  { id:'research-no-reference', request:'Verify a public fact from evidence not supplied here', answer:irrelevant, expected:'needs_review' },
  { id:'long-exact-good', request:'Copy the supplied long fixture verbatim', answer:irrelevant, accepted:[irrelevant], expected:'pass' },
];
// Objective references are fixed by the test author, not supplied by the candidate.
function grade(c) {
  if (typeof c.answer !== 'string' || !c.answer.trim()) return 'fail';
  if (c.oneLine && /[\r\n\u2028\u2029]/u.test(c.answer)) return 'fail';
  if (c.maxWords && c.answer.trim().split(/\s+/u).length > c.maxWords) return 'fail';
  if (Array.isArray(c.accepted)) return c.accepted.includes(c.answer) ? 'pass' : 'fail';
  return 'needs_review'; // No objective reference means no assertion of quality or payability.
}

test('task-specific offline replay: complete inventory and expected grades', () => {
  assert.equal(cases.length, 24);
  assert.equal(new Set(cases.map(c=>c.id)).size, cases.length);
  const results = cases.map(c=>({id:c.id, expected:c.expected, taskSpecific:grade(c), oldGate:artifactQuality(c.answer).ok?'pass':'fail'}));
  for (const r of results) assert.equal(r.taskSpecific, r.expected, r.id);
  const objective=results.filter(r=>r.expected!=='needs_review');
  const uncertain=results.filter(r=>r.expected==='needs_review');
  const falseAccept=objective.filter(r=>r.oldGate==='pass'&&r.expected==='fail');
  const falseReject=objective.filter(r=>r.oldGate==='fail'&&r.expected==='pass');
  // The old gate's classifications are diagnostic, not an expectation that defects persist.
  console.log(JSON.stringify({cases:results.length, objective:objective.length, unresolved:uncertain.length,
    previousFalseAccept:falseAccept.map(r=>r.id),previousFalseReject:falseReject.map(r=>r.id),
    objectiveCorrect:objective.length-falseAccept.length-falseReject.length,
    fixtureGradeAgreement:results.filter(r=>r.expected===r.taskSpecific).length,
    nonClaims:'No real model generation, buyer acceptance, submission, payment, or production change.'}));
});

test('subjective/research assertions cannot be converted into success merely by format', () => {
  for (const c of cases.filter(c=>c.expected==='needs_review')) assert.equal(grade(c),'needs_review');
});
