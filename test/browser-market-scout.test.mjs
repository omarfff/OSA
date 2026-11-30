import test from 'node:test';
import assert from 'node:assert/strict';
import { signalLines, siteNames, jsonOpportunities } from '../tools/browser-market-scout.mjs';

test('browser market scout extracts only opportunity-like lines', () => {
  const rows=signalLines('Welcome\nBounty $250 for parser fix\nAbout us\nEarn 100 USDC on this task');
  assert.deepEqual(rows,['Bounty $250 for parser fix','Earn 100 USDC on this task']);
});

test('browser market scout uses bounded configured site list', () => {
  assert.deepEqual(siteNames({OSA_BROWSER_MARKET_SITES:'algora,superteam'}),['algora','superteam']);
  assert.ok(siteNames({}).includes('laborx'));
  assert.equal(siteNames({OSA_BROWSER_MARKET_SITES:Array.from({length:20},(_,i)=>'x'+i).join(',')}).length,12);
});


test('browser market scout normalizes structured marketplace opportunities', () => {
  const raw=JSON.stringify({
    items:[
      {id:'a1',title:'Bounty $50 parser fix',html_url:'https://github.com/acme/repo/issues/1',state:'open',comments:2,repository_url:'https://api.github.com/repos/acme/repo'},
      {id:'a2',title:'Human-only design bounty',slug:'design-bounty',status:'OPEN',rewardAmount:1000,rewardToken:'USDC',agentAccess:'HUMAN_ONLY',_count:{Submissions:4}}
    ]
  });
  const github=jsonOpportunities(raw,'github-bounties');
  assert.equal(github[0].reward_amount,50);
  assert.equal(github[0].reward_currency,'USD');
  assert.equal(github[0].repository,'acme/repo');
  assert.equal(github[0].executable_hint,true);
  const superteam=jsonOpportunities(raw,'superteam');
  assert.equal(superteam[1].agent_access,'HUMAN_ONLY');
  assert.equal(superteam[1].executable_hint,false);
  assert.ok(superteam[1].score < github[0].score);
});
