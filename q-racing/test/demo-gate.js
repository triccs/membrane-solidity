#!/usr/bin/env node
'use strict';
/* DEMO SMOKE — the probe gate armed IN the registration call (owner ruling
 * 2026-10-04 (c), research/inverted-ghost.md §13), through the demo mirror
 * (demo/net-campaign.js) and the RPC surface ui/campaign.js uses:
 * registerEntryWorld without a gate -> BadCurriculum; with one -> armed at
 * once (curriculumOf); a refused gate unwinds the entry; registerWorldFull:
 * families without a gate refused, opted out = ungated, opted in = armed.
 *
 * USAGE (from q-racing/): node test/demo-gate.js   (exit 0 iff all ok)
 */
const fs = require('fs'), vm = require('vm'), path = require('path');
const Q = path.join(__dirname, '..', 'demo') + '/';
const store = new Map();
const ctx = { console, setTimeout, clearTimeout, BigInt, Uint8Array, Buffer, TextEncoder, TextDecoder, Math, JSON, Date,
  localStorage: { getItem: (k) => store.has(k) ? store.get(k) : null, setItem: (k, v) => store.set(k, String(v)), removeItem: (k) => store.delete(k) },
  location: { reload() {}, search: '', hash: '' }, crypto: require('crypto').webcrypto };
ctx.window = ctx; ctx.globalThis = ctx; vm.createContext(ctx);
const src = ['engine.js', 'rivals.js', 'net-local.js', 'campaign-data.js', 'net-campaign.js'].map(f => fs.readFileSync(Q + f, 'utf8')).join('\n;\n')
  + '\n;globalThis.__RPC = RPC; globalThis.__EXT = DEMO_EXT;';
vm.runInContext(src, ctx, { filename: 'demo-bundle.js' });
const RPC = ctx.__RPC;
const ok = (c, m) => { if (!c) { console.log('FAIL', m); process.exitCode = 1; } else console.log('ok  ', m); };
const X = { full: 'ae49802d', open: '68d626ac', entry: '2b7b11d7', cur: '4d7606a2' };
const MODE0 = [0, 0, 0, false, 0, 0, 0, false, 0, 0, false, '0x', false, 0, false, 0];
function track(fx, fy) { // 7x7: walls around, road inside, start (1,1), finish (fx,fy)
  const t = []; for (let y = 0; y < 7; y++) for (let x = 0; x < 7; x++) {
    const edge = x === 0 || y === 0 || x === 6 || y === 6;
    t.push(edge ? 1 : (x === 1 && y === 1) ? 0x18 : (x === fx && y === fy) ? 0x14 : 0x10);
  } return t;
}
(async () => {
  await RPC.init();
  const A = RPC.addr, x = ctx.__EXT._;
  const ws = x.B.workshop();
  const add = (fx, fy) => { ws.push({ author: 'you', createdAt: 1, w: 7, h: 7, tiles: track(fx, fy), name: 'T' + ws.length }); return 800 + ws.length - 1; };
  const trial = add(5, 5), r1 = add(5, 1), r2 = add(1, 5), r3 = add(3, 5);
  const err = async (fn) => { try { await fn(); return null; } catch (e) { return String(e.message || e); } };
  await RPC.send(A.worldRegistry, X.open, [], [trial, 400, 100, 60, 'boss', MODE0, null]);
  const G = [1, 0, 0, 0, 50000, 0], G0 = [0, 0, 0, 0, 0, 0];
  let e = await err(() => RPC.send(A.worldRegistry, X.entry, [], [1, [r1], 'ungated', [0], G0]));
  ok(/BadCurriculum/.test(e || ''), 'entry without a gate: BadCurriculum (ungated entries impossible)');
  await RPC.send(A.worldRegistry, X.entry, [], [1, [r1], 'gated', [0], G]);
  let c = await RPC.call(A.communityCampaign, X.cur, ['uint32'], [2], []);
  ok(Number(c[0][0]) === 1 && Number(c[2]) === 1, 'entry armed IN the registration call (probeRaces 1, SELF rung)');
  e = await err(() => RPC.send(A.worldRegistry, X.entry, [], [1, [r2], 'badgate', [0], [1, 0, 0, 0, 5, 0]]));
  ok(/BadGate/.test(e || ''), 'a refused gate unwinds the entry (BadGate)');
  e = await err(() => RPC.send(A.worldRegistry, X.full, [], [[r2], trial, 400, 100, 60, 'fams-no-gate', MODE0, null, [0], G0]));
  ok(/BadCurriculum|TrialInRungs|NotPublisher/.test(e || ''), 'plain world: families without a gate refused (' + e + ')');
  await RPC.send(A.worldRegistry, X.full, [], [[r2], trial, 400, 100, 60, 'plain-ungated', MODE0, null, [], G0]);
  await RPC.send(A.worldRegistry, X.full, [], [[r3], trial, 400, 100, 60, 'plain-gated', MODE0, null, [0], G]);
  c = await RPC.call(A.communityCampaign, X.cur, ['uint32'], [3], []);
  ok(Number(c[0][0]) === 0, 'plain world opted out: ungated');
  c = await RPC.call(A.communityCampaign, X.cur, ['uint32'], [4], []);
  ok(Number(c[0][0]) === 1, 'plain world opted in: armed at registration');
})().catch(e => { console.log('ERROR', e && e.stack || e); process.exitCode = 1; });
