import { test } from 'node:test';
import assert from 'node:assert/strict';
import { RewardedAd, isAllowedURL, detectPlatform } from './liberty-rewarded.js';

const memoryStorage = () => { const m = new Map(); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, v) }; };
const adBody = (over = {}) => ({
  source: 'server',
  ad: {
    id: 'imp_1', format: 'video', media_url: 'https://cdn.example.test/v.mp4', duration_seconds: 30, min_view_seconds: 45,
    headline: 'Pirates!', cta: 'Play', click_url: 'https://n.test/api/v1/rewarded/i/t/click',
    start_url: 'https://n.test/api/v1/rewarded/i/t/start', complete_url: 'https://n.test/api/v1/rewarded/i/t/complete',
    reward: { type: 'coins', amount: 50 }, expires_at: '2099-01-01T00:00:00Z', ...over,
  },
});
const reply = (status, body) => new Response(body == null ? null : JSON.stringify(body), { status });

test('isAllowedURL', () => {
  assert.ok(isAllowedURL('https://a.com'));
  assert.ok(isAllowedURL('http://localhost:8000/x'));
  assert.ok(isAllowedURL('http://adnetwork.test'));
  assert.ok(!isAllowedURL('http://a.com'));
  assert.ok(!isAllowedURL('javascript:alert(1)'));
});

test('detectPlatform', () => {
  assert.equal(detectPlatform({ Capacitor: { getPlatform: () => 'ios' }, navigator: { userAgent: 'Mozilla (Macintosh)' } }), 'catalyst');
  assert.equal(detectPlatform({ Capacitor: { getPlatform: () => 'ios' }, navigator: { userAgent: 'iPhone' } }), 'ios');
  assert.equal(detectPlatform({ chrome: { webview: {} }, navigator: {} }), 'windows');
  assert.equal(detectPlatform({ navigator: {} }), 'web');
});

test('load sends protocol params and clamps min view', async () => {
  const calls = [];
  const ad = new RewardedAd({
    serverURL: 'https://ads.test/', unitID: 'rz_abc', userID: 'p7', storage: memoryStorage(),
    fetch: async (url, init) => { calls.push({ url, init }); return reply(200, adBody()); },
  });
  await ad.load();
  assert.ok(ad.isReady);
  assert.equal(ad.ad.min_view_seconds, 30);
  const u = new URL(calls[0].url);
  assert.equal(u.pathname, '/api/v1/rewarded/rz_abc/ad');
  assert.equal(u.searchParams.get('user_id'), 'p7');
  assert.match(u.searchParams.get('device_id'), /^[0-9a-f-]{36}$/);
  assert.equal(calls[0].init.credentials, 'omit');
});

test('no fill, unknown unit, insecure media', async () => {
  for (const [res, code] of [[reply(204), 'no_fill'], [reply(404), 'unknown_unit'], [reply(200, adBody({ media_url: 'http://evil.com/x.mp4' })), 'invalid_response']]) {
    const ad = new RewardedAd({ serverURL: 'https://ads.test', unitID: 'u', storage: memoryStorage(), fetch: async () => res });
    await assert.rejects(ad.load(), (e) => e.code === code);
    assert.equal(ad.state, 'idle');
  }
});

test('complete grants and refuses', async () => {
  let next;
  const ad = new RewardedAd({ serverURL: 'https://ads.test', unitID: 'u', storage: memoryStorage(), fetch: async () => next });
  next = reply(200, adBody());
  await ad.load();
  next = reply(200, { rewarded: true, reward: { type: 'coins', amount: 50 }, transaction_id: 'txn_1', receipt: 'a.b' });
  assert.deepEqual(await ad._complete(30), { rewarded: true, reward: { type: 'coins', amount: 50, transactionID: 'txn_1', receipt: 'a.b' } });
  next = reply(409, { rewarded: false, reason: 'too_soon' });
  assert.deepEqual(await ad._complete(1), { rewarded: false, reason: 'too_soon' });
});

test('show before load throws not_ready', async () => {
  const ad = new RewardedAd({ serverURL: 'https://ads.test', unitID: 'u', storage: memoryStorage(), fetch: async () => reply(204) });
  await assert.rejects(ad.show(), (e) => e.code === 'not_ready');
});
