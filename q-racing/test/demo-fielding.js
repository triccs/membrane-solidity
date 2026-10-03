#!/usr/bin/env node
'use strict';
/* DEMO FIELDING + NN BREEDING SMOKE — node side (no browser).
 *
 * Loads the demo bundle in a vm context and drives the two audit fixes'
 * mirrors through the RPC surface ui/campaign.js and ui/app.js use:
 *   - WagerEscrow brackets field only the caller's OWN car (the FieldGate
 *     mirror): a Genesis founder line, an unhealthy own pet and an empty slot
 *     are refused; the demo wallet enters with its own W1 bud ref; a dev-helper
 *     bot onboards exactly like ui/campaign.js botBudRef (faucet, approvals,
 *     mintStarter, budFromPet via sendFrom) and enters with ITS bud ref.
 *   - Breeding.breed with two NN Genesis starters makes an NN foal; a tabular x
 *     NN pair is refused KindMismatch with no fee.
 *
 * USAGE (from q-racing/): node test/demo-fielding.js   (exit 0 iff all ok)
 */
const fs = require('fs'), vm = require('vm');
const Q = require('path').join(__dirname, '..', 'demo') + '/';
const store = new Map();
const ctx = {
  console, setTimeout, clearTimeout, BigInt, Uint8Array, Buffer, TextEncoder, TextDecoder, Math, JSON, Date,
  localStorage: { getItem: (k) => store.has(k) ? store.get(k) : null, setItem: (k, v) => store.set(k, String(v)), removeItem: (k) => store.delete(k) },
  location: { reload() {}, search: '', hash: '' },
  crypto: require('crypto').webcrypto,
};
ctx.window = ctx; ctx.globalThis = ctx;
vm.createContext(ctx);
const src = ['engine.js', 'rivals.js', 'net-local.js', 'campaign-data.js', 'net-campaign.js'].map(f => fs.readFileSync(Q + f, 'utf8')).join('\n;\n')
  + '\n;globalThis.__RPC = RPC; globalThis.__EXT = DEMO_EXT; globalThis.__CD = CAMPAIGN_DATA;';
vm.runInContext(src, ctx, { filename: 'demo-bundle.js' });
const RPC = ctx.__RPC;
const sel = {
  mintStarter: 'cef3368d', budFromPet: 'd382f0c3', approve: '095ea7b3', mint: '40c10f19', budInfo: 'ee987db1',
  create: 'f7097742', enter: '086fce8c', entrant: 'fb5ae96a', transfer: 'a9059cbb', budCarId: '40d95903',
  breed: 'd9ecad7b',
};
const CONTENT = (track) => [BigInt(track), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, false, false, false, 0];
const ok = (c, m) => { if (!c) { console.log('FAIL', m); process.exitCode = 1; } else console.log('ok  ', m); };
const budRef = (src, w, slot) => (BigInt(src) << 248n) | (BigInt(w) << 8n) | BigInt(slot);
async function threw(f) { try { await f(); return ''; } catch (e) { return String(e.message || e); } }
(async () => {
  await RPC.init();
  const A = RPC.addr, me = RPC.from;
  const x = ctx.__EXT._;
  const W1 = 1;
  await RPC.send(A.usdc, sel.approve, ['address', 'uint256'], [A.genesis, 10n ** 12n]);
  await RPC.send(A.usdc, sel.approve, ['address', 'uint256'], [A.worldCampaign, 10n ** 12n]);
  await RPC.send(A.genesis, sel.mintStarter, ['uint8'], [0]);
  const pet = x.B.activeToken();
  await RPC.send(A.worldCampaign, sel.budFromPet, ['uint32', 'uint8', 'uint256', 'uint32'], [W1, 0, pet, 7]);
  RPC._demo.grant(500);
  const CD = ctx.__CD;
  const track = CD.worlds[0].trial;
  // a bracket: 2 seats, 10 BYTES, 7-day refund window, 25 bps tip
  await RPC.send(A.wagerEscrow, sel.create, ['tuple(uint256,uint32,uint16,uint8,int16,int16,int16,int16,uint8,uint8,uint8,uint8,bool,bool,bool,uint8)', 'uint256', 'uint8', 'uint64', 'uint16'],
    [CONTENT(track), 10, 2, 7 * 86400, 25]);
  const tid = 0;
  const enter = (ref) => RPC.send(A.wagerEscrow, sel.enter, ['uint256', 'uint256', 'bytes32'], [tid, ref, '0x' + '11'.repeat(32)]);
  ok(/NotYours/.test(await threw(() => enter(0x57A00001n))), 'a Genesis founder line is refused (NotYours)');
  ok(/NotRaceReady/.test(await threw(() => enter(BigInt(pet)))), 'my own UNRATED starter pet is refused (NotRaceReady)');
  ok(/NoBud/.test(await threw(() => enter(budRef(1, W1, 5)))), 'an empty slot is refused (NoBud)');
  const myBud = BigInt((await RPC.call(A.worldCampaign, sel.budCarId, ['address', 'uint32', 'uint8'], [me, W1, 0], ['uint256']))[0]);
  ok(/BadRef/.test(await threw(() => enter(myBud))), 'a raw bud carId is refused (BadRef)');
  await enter(budRef(1, W1, 0));
  let e = await RPC.call(A.wagerEscrow, sel.entrant, ['uint256', 'uint256'], [tid, 0], ['address', 'uint256', 'uint256']);
  ok(BigInt(e[1]) === myBud, 'my W1 bud ref resolved to MY bud');
  // a dev-helper bot onboards like ui/campaign.js botBudRef, then enters
  const bot = (await RPC.rpc('eth_accounts', []))[1];
  await RPC.send(A.token, sel.transfer, ['address', 'uint256'], [bot, 10]);
  await RPC.sendFrom(bot, A.usdc, sel.mint, ['address', 'uint256'], [bot, '4000000']);
  await RPC.sendFrom(bot, A.usdc, sel.approve, ['address', 'uint256'], [A.genesis, '3000000']);
  await RPC.sendFrom(bot, A.usdc, sel.approve, ['address', 'uint256'], [A.worldCampaign, '1000000']);
  const rec = await RPC.sendFrom(bot, A.genesis, sel.mintStarter, ['uint8'], [1]);
  const lg = rec.logs.find(l => l.topics[0] === '0x521400fce44e0fe74750afca4ab39da234f69b04e068aa6468d5905939509b20');
  ok(!!lg, 'the bot minted its own starter (StarterMinted)');
  const botPet = BigInt(lg.topics[2]);
  ok(/NoBud/.test(await threw(() => RPC.sendFrom(bot, A.wagerEscrow, sel.enter, ['uint256', 'uint256', 'bytes32'], [tid, budRef(1, W1, 0).toString(), '0x' + '22'.repeat(32)]))),
    'before budding, the bot\'s W1 slot is empty (NoBud)');
  await RPC.sendFrom(bot, A.worldCampaign, sel.budFromPet, ['uint32', 'uint8', 'uint256', 'uint32'], [W1, 0, botPet.toString(), 9]);
  const bi = await RPC.call(A.worldCampaign, sel.budInfo, ['address', 'uint32', 'uint8'], [bot, W1, 0], ['bool', 'bool', 'uint32', 'uint32', 'uint256']);
  ok(bi[0] === true, 'the bot owns a W1 bud');
  await RPC.sendFrom(bot, A.wagerEscrow, sel.enter, ['uint256', 'uint256', 'bytes32'], [tid, budRef(1, W1, 0).toString(), '0x' + '33'.repeat(32)]);
  e = await RPC.call(A.wagerEscrow, sel.entrant, ['uint256', 'uint256'], [tid, 1], ['address', 'uint256', 'uint256']);
  const botBud = BigInt((await RPC.call(A.worldCampaign, sel.budCarId, ['address', 'uint32', 'uint8'], [bot, W1, 0], ['uint256']))[0]);
  ok(String(e[0]).toLowerCase() === String(bot).toLowerCase() && BigInt(e[1]) === botBud, "the bot's ref resolved to ITS bud");
  ok(x.B.CHAIN.getNNBrain(botBud).kind === 2, "the bot's bud is an NN bud of a Genesis line");

  // ---- NN breeding (Breeding.breed mirror)
  const breedSel = sel.breed;
  await RPC.send(A.genesis, sel.mintStarter, ['uint8'], [0]);
  const s1 = x.B.activeToken();
  await RPC.send(A.genesis, sel.mintStarter, ['uint8'], [0]);
  const s2 = x.B.activeToken();
  await RPC.send(A.usdc, sel.approve, ['address', 'uint256'], [A.breeding, 10n ** 12n]);
  await RPC.send(A.breeding, breedSel, ['uint256', 'uint256'], [s1, s2]);
  const foal = x.B.activeToken();
  ok(foal !== s2 && x.B.CHAIN.getNNBrain(BigInt(foal)).kind === 2, 'two NN starters breed an NN (kind 2) foal');
  const stud = x.B.CHAIN.getNNBrain(BigInt(s1)).words, child = x.B.CHAIN.getNNBrain(BigInt(foal)).words;
  ok(child.length === stud.length && child.some((w, i) => w !== stud[i]), 'the foal is a crossover, not a copy');
  ok(x.B.S.graduated === false, 'the foal is not born graduated (only starters are)');
  // a tabular hatchling x an NN starter: KindMismatch, before any fee
  await RPC.send(A.usdc, sel.approve, ['address', 'uint256'], [A.game, 10n ** 12n]);
  await RPC.send(A.game, 'd3816bac', ['string'], ['tab']);
  const tab = x.B.activeToken();
  await RPC.send(A.genesis, sel.mintStarter, ['uint8'], [1]);
  const nn = x.B.activeToken();
  const u0 = x.E.usdc;
  ok(/KindMismatch/.test(await threw(() => RPC.send(A.breeding, breedSel, ['uint256', 'uint256'], [nn, tab]))), 'tabular x NN: KindMismatch');
  ok(x.E.usdc === u0, 'no breed fee taken on a mismatch');
  console.log('done');
})().catch(err => { console.log('ERROR', err && err.stack || err); process.exitCode = 1; });
