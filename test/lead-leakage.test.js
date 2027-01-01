import test from 'node:test';
import assert from 'node:assert/strict';
import { analyzeHtml, isPrivateIp, auditUrl } from '../tools/lead-leakage-audit.mjs';

test('scores a weak lead page higher', () => {
  const weak = analyzeHtml('<html><title>Property Co</title><p>Welcome</p></html>', { latencyMs: 3000, status: 200 });
  const strong = analyzeHtml(`<html><title>Property Co</title><a href="tel:+966500000000">Call</a><a href="https://wa.me/966500000000">WhatsApp</a><form></form><a href="https://cal.com/demo">Book</a><p>Contact us</p><script src="https://client.crisp.chat"></script></html>`, { latencyMs: 300, status: 200 });
  assert.ok(weak.opportunityScore > strong.opportunityScore);
  assert.ok(weak.findings.some(x => x.code === 'NO_LEAD_FORM'));
  assert.equal(strong.signals.whatsapp, true);
});

test('caps opportunity score', () => {
  const result = analyzeHtml('<html></html>', { latencyMs: 5000, status: 503 });
  assert.ok(result.opportunityScore <= 100);
});

test('blocks private and documentation IP ranges', () => {
  for (const ip of ['127.0.0.1','10.1.2.3','172.20.1.1','192.168.1.2','169.254.1.1','192.0.2.1','198.51.100.1','203.0.113.1','::1','fc00::1','fe80::1','2001:db8::1','::ffff:127.0.0.1','::ffff:10.0.0.1','::ffff:169.254.169.254']) assert.equal(isPrivateIp(ip), true, ip);
  assert.equal(isPrivateIp('1.1.1.1'), false);
});


test('rejects mapped loopback literal URLs before any request', async () => {
  await assert.rejects(auditUrl('http://[::ffff:127.0.0.1]/'), /private_or_local_target/);
});

import { auditOsaCheckout } from '../tools/lead-leakage-audit.mjs';
const base = 'https://pkctqxeydfuiupadaoov.supabase.co/functions/v1/';
const page = (markup, type = 'text/html; charset=utf-8', status = 200, headers = {}) =>
  ({ status, headers: { 'content-type': type, ...headers }, body: '<html>' + markup + '</html>' });
const option = (overrides = {}) => ({ status: 200, headers: { 'content-type': 'application/json' }, body: JSON.stringify({
  ok: true, product: {sku:'OSA-MCP-RELIABILITY-30D', amount:79, currency:'USD'},
  customer_methods: [{rail:'invoice_request', status:'request_ready', endpoint:base+'osa-pay'}], ...overrides
})});
const good = {
  'procurement-site': page('Start the $79 pilot'), 'osa-pay': page('<form id="invoiceForm"></form>'),
  'osa-pilot-usdc': page('Open compatible wallet'), 'osa-pay/options': option()
};
const runCheckout = async (overrides = {}) => {
  const seen = [];
  const result = await auditOsaCheckout(async u => {
    assert.equal(u.origin, new URL(base).origin);
    assert.equal(u.search, '');
    const key = u.href.slice(base.length); seen.push(key);
    const res = Object.hasOwn(overrides,key) ? overrides[key] : good[key];
    if (res instanceof Error) throw res;
    assert.ok(res, 'unexpected request'); return res;
  });
  assert.deepEqual(seen.sort(),Object.keys(good).sort());
  assert.equal(result.invoiceSubmitted,false); assert.equal(result.paymentVerified,false);
  assert.equal(result.browserVerified,false); return result;
};
test('OSA checkout does not call markup-only result verified browser or paid', async () => {
  const r = await runCheckout();
  assert.equal(r.status,'browser_verification_required');
  assert.equal(r.checks[0].status,'markup_verified_browser_required');
  assert.equal(r.checks[3].status,'invoice_api_options_verified');
});
test('OSA checkout detects raw HTML behind HTTP 200 and healthy invoice JSON', async () => {
  const r = await runCheckout({
    'procurement-site':page('Start the $79 pilot','text/plain'),
    'osa-pay':page('<form id="invoiceForm"></form>','text/plain'),
    'osa-pilot-usdc':page('Open compatible wallet','text/plain')
  });
  assert.equal(r.status,'blocked');
  assert.equal(r.checks.filter(x => x.reason==='not_renderable_html_content_type').length,3);
  assert.equal(r.checks[3].status,'invoice_api_options_verified');
});
test('OSA checkout does not follow an unexpected redirect or accept server error',async()=>{
  const r = await runCheckout({'osa-pay':page('form','text/html',302,{location:'https://outside.invalid'}),'osa-pilot-usdc':page('Open compatible wallet','text/html',503)});
  assert.equal(r.status,'blocked'); assert.equal(r.checks[1].reason,'unexpected_http_status');assert.equal(r.checks[2].reason,'unexpected_http_status');
});
test('OSA checkout rejects download and missing actual form markup',async()=>{
  const r = await runCheckout({'procurement-site':page('Start the $79 pilot','text/html',200,{'content-disposition':' attachment; filename=page.html'}),'osa-pay':page('Sign in')});
  assert.equal(r.checks[0].reason,'response_is_download'); assert.equal(r.checks[1].reason,'required_checkout_markup_missing');
});
test('OSA checkout rejects misleading MIME and invalid option JSON',async()=>{
  const r = await runCheckout({'osa-pay':page('<form id="invoiceForm"></form>','text/plain; comment=text/html'),'osa-pay/options':{status:200,headers:{'content-type':'application/json'},body:'{'}});
  assert.equal(r.checks[1].reason,'not_renderable_html_content_type'); assert.equal(r.checks[3].reason,'invalid_options_json');
});
test('OSA checkout rejects changed price or destination',async()=>{
  const a = await runCheckout({'osa-pay/options':option({product:{sku:'OSA-MCP-RELIABILITY-30D',amount:80,currency:'USD'}})});
  assert.equal(a.checks[3].reason,'checkout_product_mismatch');
  const b = await runCheckout({'osa-pay/options':option({customer_methods:[{rail:'invoice_request',status:'request_ready',endpoint:'https://outside.invalid'}]})});
  assert.equal(b.checks[3].reason,'invoice_request_option_not_verified');
});
test('OSA checkout reports transport uncertainty, not health, if API unreachable',async()=>{
  const r = await runCheckout({'osa-pay/options':new Error('request timeout')});
  assert.equal(r.status,'unverified');assert.equal(r.checks[3].reason,'request_failed');
});
test('OSA checkout rejects duplicate and malformed options',async()=>{
  const malformed = await runCheckout({'osa-pay/options':option({customer_methods:{rail:'invoice_request'}})});
  assert.equal(malformed.checks[3].reason,'invoice_request_option_not_verified');
  const duplicate = await runCheckout({'osa-pay/options':option({customer_methods:Array(2).fill({rail:'invoice_request',status:'request_ready',endpoint:base+'osa-pay'})})});
  assert.equal(duplicate.checks[3].reason,'invoice_request_option_not_verified');
});
