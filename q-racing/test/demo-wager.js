#!/usr/bin/env node
'use strict';
/* DEMO GHOST-WAGER SMOKE — node side (no browser).
 *
 * Loads the demo bundle (demo/engine.js, rivals.js, net-local.js,
 * campaign-data.js, net-campaign.js) in a vm context with a stub
 * localStorage and drives the WorldLoops daily ghost-wager mirror through the
 * same RPC surface ui/campaign.js uses (owner rulings 2026-10-03 + 2026-10-04,
 * research/wager-house-edge.md): max stake = the daily reward, burn at
 * commit, target = commit block + 1, SeedNotReady, settle on a track DRAWN AT
 * SETTLE (not today's maze, the same draw ENGINE.worldMaze.draw gives for the
 * settle key), one try per world per day, stake > reward refused, an aged-out
 * target FORFEITS (no re-arm), a max-stake win pays 2 x stake = 2 x the daily
 * reward, and the retired trial-track wager is gone from the surface.
 *
 * USAGE (from q-racing/): node test/demo-wager.js   (exit 0 iff all ok)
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
  + '\n;globalThis.__RPC = RPC; globalThis.__EXT = DEMO_EXT;';
vm.runInContext(src, ctx, { filename: 'demo-bundle.js' });
const RPC = ctx.__RPC;
const sel = { mintStarter: 'cef3368d', budFromPet: 'd382f0c3', commit: '26b622d1', settle: 'b5e0b97b', challenge: '6fc6c04d', settleT: '04f90786',
  wagers: '8115d867', wagered: 'a3734eca', maxStake: '2a91fa93', budCarId: '40d95903', rollDaily: 'd6e17588', dailyOf: 'ee4804c4', getTrack: '629058ca' };
const T = { settledD: '0x852829569f67ef99048a733339c9ae5a8f6d3b44b52884c658d3489dac4800be' };
// dailyWagers: pending, worldId, day, targetBlock, maxTicks, family, stake, ghostId, frozenId
const WT = ['bool', 'uint32', 'uint32', 'uint64', 'uint16', 'uint8', 'uint256', 'uint256', 'uint256'];
const ok = (c, m) => { if (!c) { console.log('FAIL', m); process.exitCode = 1; } else console.log('ok  ', m); };
async function mine(n) { for (let i = 0; i < n; i++) await RPC.rpc('evm_mine', []); }
async function bn() { return parseInt(await RPC.rpc('eth_blockNumber', []), 16); }
(async () => {
  await RPC.init();
  const A = RPC.addr, me = RPC.from;
  const x = ctx.__EXT._;
  // a Genesis starter -> a bud in W1 slot 0
  await RPC.send(A.usdc, '095ea7b3', ['address', 'uint256'], [A.genesis, 10n ** 12n]);
  await RPC.send(A.usdc, '095ea7b3', ['address', 'uint256'], [A.worldCampaign, 10n ** 12n]);
  let r = await RPC.send(A.genesis, sel.mintStarter, ['uint8'], [0]);
  const pet = x.B.activeToken();
  r = await RPC.send(A.worldCampaign, sel.budFromPet, ['uint32', 'uint8', 'uint256', 'uint32'], [1, 0, pet, 7]);
  RPC._demo.grant(2000);
  const bal = () => x.B.bytes;
  const max = (await RPC.call(A.worldLoops, sel.maxStake, ['uint32'], [1], ['uint256']))[0];
  ok(Number(max) === 40, 'max stake = the daily reward (40)');
  // today's public maze (the solo daily's)
  await RPC.send(A.worldLoops, sel.rollDaily, ['uint32'], [1]);
  const day = (await RPC.call(A.worldLoops, 'b74e452b', [], [], ['uint32']))[0];
  const today = await RPC.call(A.worldDailyMaze, sel.dailyOf, ['address', 'uint32', 'uint32'], [A.worldLoops, 1, day], ['bool', 'bool', 'uint256']);
  ok(today[1] === true, "today's maze rolled");
  // ---- daily wager: commit, mine, settle
  let b0 = bal();
  const blk0 = await bn();
  await RPC.send(A.worldLoops, sel.commit, ['uint32', 'uint8', 'uint256'], [1, 0, 25]);
  ok(bal() === b0 - 25, 'daily commit burns the stake');
  let c = await RPC.call(A.worldLoops, sel.wagers, ['address'], [me], WT);
  ok(c[0] === true && c.length === 9, 'dailyWagers tuple (9 fields), pending');
  ok(Number(c[3]) === blk0 + 2, 'target = the commit block + 1 (the commit mined block ' + (blk0 + 1) + ')');
  ok(Number(c[5]) === 1, 'the W1 daily FAMILY (1) is snapshotted, no track');
  // (the demo mines a block per tx AND per emitted log, so the commit's own
  // event already mined the seed block: settle is ready at once — 2 txs)
  ok(await bn() >= Number(c[3]), 'the seed block is mined right after the commit (fast settle)');
  let threw = null;
  r = await RPC.send(A.worldLoops, sel.settle, ['address'], [me]);
  let lg = r.logs.find(l => l.topics[0] === T.settledD);
  ok(lg && lg.args.length === 7, 'DailyWagerSettled(day, stake, won, payout, seed, expired, track)');
  console.log('     daily wager:', lg.args.map(String).join(', '));
  ok(lg.args[2] ? Number(lg.args[3]) === 50 && bal() === b0 + 25 : Number(lg.args[3]) === 0 && bal() === b0 - 25, 'payout 2 x stake on a win, 0 on a loss');
  const drawn = BigInt(lg.args[6]);
  ok(drawn !== BigInt(today[2]), 'the race track was DRAWN AT SETTLE (not the day\'s public maze)');
  const tk = await RPC.call(A.trackManager, sel.getTrack, ['uint256'], [drawn], ['uint8', 'uint8', 'uint16', 'bytes', 'bytes', 'bytes']);
  ok(Number(tk[0]) > 0 && tk[3].length === Number(tk[0]) * Number(tk[1]), 'the drawn track is readable (TrackManager.getTrack)');
  threw = null;
  try { await RPC.send(A.worldLoops, sel.commit, ['uint32', 'uint8', 'uint256'], [1, 0, 5]); } catch (e) { threw = e.message; }
  ok(/WagerUsed/.test(threw || ''), 'one daily attempt per world per day');
  // ---- the trial-track wager is retired
  threw = null;
  try { await RPC.send(A.worldLoops, sel.challenge, ['uint32', 'uint8', 'uint256'], [1, 0, 10]); } catch (e) { threw = e.message || 'reverted'; }
  ok(threw !== null, 'challengeWorldGhost is gone (the trial-track wager is retired)');
  // ---- stake > reward refused
  RPC._demo.warp(86400);
  threw = null;
  try { await RPC.send(A.worldLoops, sel.commit, ['uint32', 'uint8', 'uint256'], [1, 0, 41]); } catch (e) { threw = e.message; }
  ok(/BadStake/.test(threw || ''), 'stake > daily reward: BadStake');
  // ---- aged-out target forfeits
  b0 = bal();
  await RPC.send(A.worldLoops, sel.commit, ['uint32', 'uint8', 'uint256'], [1, 0, 30]);
  await mine(300);
  r = await RPC.send(A.worldLoops, sel.settle, ['address'], [me]);
  lg = r.logs.find(l => l.topics[0] === T.settledD);
  ok(lg && lg.args[5] === true && lg.args[2] === false && BigInt(lg.args[6]) === 0n && bal() === b0 - 30, 'aged-out target: forfeited (expired, no track drawn), stake burned');
  c = await RPC.call(A.worldLoops, sel.wagers, ['address'], [me], WT);
  ok(c[0] === false, 'no re-arm: the commit is closed');
  // ---- the win path: the bud carries the ghost's own brain (an even matchup); one try per day
  const bud = BigInt((await RPC.call(A.worldCampaign, sel.budCarId, ['address', 'uint32', 'uint8'], [me, 1, 0], ['uint256']))[0]);
  const gw = x.B.CHAIN.getNNBrain(0x57A00001n);
  x.B.CHAIN.setBrainKind(bud, gw.kind, 1); x.B.CHAIN.setNNBrainWeights(bud, gw.words.slice());
  let wins = 0, tries = 0;
  const tracks = new Set();
  for (let d = 0; d < 24 && !wins; d++) {   // the demo blockhash salt is random per profile
    RPC._demo.warp(86400);
    b0 = bal();
    await RPC.send(A.worldLoops, sel.commit, ['uint32', 'uint8', 'uint256'], [1, 0, 40]);
    await mine(1);
    r = await RPC.send(A.worldLoops, sel.settle, ['address'], [me]);
    lg = r.logs.find(l => l.topics[0] === T.settledD);
    tries++;
    tracks.add(String(lg.args[6]));
    if (lg.args[2]) { wins++; ok(Number(lg.args[3]) === 80 && bal() === b0 + 40, 'a max-stake WIN pays 2 x stake = 2 x the daily reward (80)'); }
  }
  ok(wins === 1, 'even matchup: a win within ' + tries + ' daily tries');
  ok(tracks.size === tries, 'every settle drew its own track (' + tracks.size + ' tracks / ' + tries + ' settles)');
  console.log('blocks', await bn(), 'bytes', bal());
})().catch(e => { console.log('ERROR', e && e.stack || e); process.exitCode = 1; });
