import test from 'node:test';
import assert from 'node:assert/strict';
import {
  pageRiskDecision,
  parseJob,
  verifyRule,
  writePolicyDecision,
} from '../tools/browser-market-writer.mjs';

function configuredSite(overrides={}) {
  return {
    domains:['example.com'],
    profile:'x',
    session:'x',
    startUrl:'https://example.com/work',
    authEvidence:{configured:true,requiredText:['Signed in']},
    submissionPolicy:{
      configured:true,
      targetUrl:'https://example.com/apply',
      allowIrreversible:true,
      order:['title','body','submit'],
      actions:{
        title:{command:'fill',selector:'#title',maxLength:100},
        body:{command:'fill',selector:'#body',maxLength:4000},
        submit:{command:'click',selector:'#submit',irreversible:true},
      },
      postCondition:{requiredText:['Submission received']},
    },
    ...overrides,
  };
}

function job() {
  return {
    site:'example',
    actions:[
      {id:'title',value:'Parser fix'},
      {id:'body',value:'Tested patch attached.'},
      {id:'submit'},
    ],
  };
}

test('writer job must be bounded JSON', () => {
  assert.equal(parseJob(JSON.stringify(job())).site,'example');
  assert.throws(()=>parseJob('not-json'),/invalid_json/);
  assert.throws(()=>parseJob(JSON.stringify({site:'x',actions:[]})),/actions_invalid/);
});

test('writer refuses any site without explicit submission policy and auth evidence', () => {
  assert.equal(writePolicyDecision({...configuredSite(),submissionPolicy:{configured:false}},job()).reason,'submission_policy_not_configured');
  assert.equal(writePolicyDecision({...configuredSite(),authEvidence:{configured:false}},job()).reason,'site_auth_evidence_not_configured');
});

test('writer uses exact registry action order and never accepts arbitrary selectors', () => {
  assert.deepEqual(writePolicyDecision(configuredSite(),job()),{allowed:true,reason:'registered_submission_policy'});
  const wrong=job();
  wrong.actions[0]={id:'body',value:'x'};
  assert.equal(writePolicyDecision(configuredSite(),wrong).reason,'job_action_order_not_exact');
  const extra=job();
  extra.actions[2]={id:'submit',value:'javascript:alert(1)'};
  assert.equal(writePolicyDecision(configuredSite(),extra).reason,'action_value_forbidden:submit');
});

test('writer blocks payment, signatures and binding/security gates', () => {
  assert.equal(pageRiskDecision('Pay now to submit').reason,'payment_or_signature_gate');
  assert.equal(pageRiskDecision('Please sign this message').reason,'payment_or_signature_gate');
  assert.equal(pageRiskDecision('Accept the terms to continue').reason,'binding_gate');
  assert.equal(pageRiskDecision('Verification code required').reason,'verification_gate');
});

test('writer requires verified postcondition after write', () => {
  assert.deepEqual(
    verifyRule({requiredText:['Submission received']},{url:'https://example.com/done',text:'Submission received'}),
    {verified:true,reason:'postcondition_verified'}
  );
  assert.equal(
    verifyRule({requiredText:['Submission received']},{url:'https://example.com/done',text:'Still editing'}).reason,
    'required_text_missing'
  );
});
