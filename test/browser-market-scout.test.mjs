import test from 'node:test';
import assert from 'node:assert/strict';
import { signalLines, siteNames } from '../tools/browser-market-scout.mjs';

test('browser market scout extracts only opportunity-like lines', () => {
  const rows=signalLines('Welcome\nBounty $250 for parser fix\nAbout us\nEarn 100 USDC on this task');
  assert.deepEqual(rows,['Bounty $250 for parser fix','Earn 100 USDC on this task']);
});

test('browser market scout uses bounded configured site list', () => {
  assert.deepEqual(siteNames({OSA_BROWSER_MARKET_SITES:'algora,superteam'}),['algora','superteam']);
  assert.ok(siteNames({}).includes('laborx'));
  assert.equal(siteNames({OSA_BROWSER_MARKET_SITES:Array.from({length:20},(_,i)=>'x'+i).join(',')}).length,12);
});
