#!/usr/bin/env node
'use strict';
/* Snapshot the on-chain CAMPAIGN CONTENT into demo/campaign-data.js so the
 * no-wallet demo plays the SAME worlds as the chain (2026-09-28).
 *
 * The demo backend (demo/net-campaign.js) mirrors WorldCampaign / MirrorChapter
 * / WorldLoops on ENGINE.chain (the byte-exact QRaceEngine port). What it cannot
 * derive by itself is the CONTENT: the W1..W6 rung/trial tracks built by
 * script/WorldBuilder.sol + script/ContentBuilder.sol (keccak generators), the
 * worlds' Trial protocols and ModeSpecs, the M5 chapter deck, and the three
 * Genesis starter brains. Rather than re-port ~1,000 lines of Solidity track
 * generators, this script reads the deployed content back from a local anvil
 * (after run.sh has deployed + registered) and writes it as data: the tracks
 * are deterministic, so the snapshot is byte-identical to what RegisterWorlds
 * registers on any chain.
 *
 *   ./run.sh                                  # deploy + RegisterWorlds + RegisterStarters
 *   node scripts/dump-demo-campaign.js        # -> demo/campaign-data.js
 *
 * Re-run whenever WorldBuilder / ContentBuilder / genesis-stars.json change.
 */
const fs = require('fs');
const path = require('path');
const ROOT = path.join(__dirname, '..');
const dep = JSON.parse(fs.readFileSync(process.env.DEP || path.join(ROOT, 'ui/deployment.json'), 'utf8'));
const RPC_URL = process.env.RPC || 'http://127.0.0.1:8547';
// reuse the UI's ABI codec (ui/rpc.js) so the dump decodes exactly like the app
const src = fs.readFileSync(path.join(ROOT, 'ui/rpc.js'), 'utf8');
const RPCUI = eval(src.replace("'use strict';", '') + ';RPC');
const ABI = RPCUI.abi;

let idc = 1;
async function ethCall(to, sel, types, args, ret) {
  const data = '0x' + sel + (types.length ? ABI.encode(types, args) : '');
  const r = await fetch(RPC_URL, { method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: idc++, method: 'eth_call', params: [{ to, data }, 'latest'] }) });
  const j = await r.json();
  if (j.error) throw new Error(j.error.message);
  return ABI.decode(ret, j.result);
}
const MODE_T = 'tuple(uint8,uint8,int16,bool,int16,int16,int16,bool,uint8,uint8,bool,bytes,bool,int16,bool,uint16)';
const hex = (u8) => Array.from(u8).map(b => b.toString(16).padStart(2, '0')).join('');

(async () => {
  const WC = dep.worldCampaign, TM = dep.trackManager, MC = dep.mirrorChapter;
  const [nWorlds] = await ethCall(WC, '7bb66481', [], [], ['uint32']);
  const worlds = [];
  const trackIds = new Set();
  for (let w = 1; w <= nWorlds; w++) {
    const [rungs, trial, rootable, live, bar, dnf, maxTicks] = await ethCall(WC, 'dd00e072', ['uint32'], [w],
      ['uint256[]', 'uint256', 'bool', 'bool', 'uint32', 'uint16', 'uint16']);
    const [mode] = await ethCall(WC, 'ecbc94c9', ['uint32'], [w], [MODE_T]);
    const m = mode.map((v) => (v instanceof Uint8Array ? '0x' + hex(v) : typeof v === 'bigint' ? Number(v) : v));
    // dailies v2: the world's DAILY-MAZE spec (script/DailySpecs.sol via RegisterWorlds WORLD_LOOPS)
    let daily = null, dailyTarget = 0;
    if (dep.worldLoops) {
      const [spec] = await ethCall(dep.worldLoops, '4dbcc552', ['uint32'], [w], ['tuple(uint8,uint8,uint8,uint8,bool,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint8,uint16)']);
      daily = spec.map((v) => (typeof v === 'bigint' ? Number(v) : v));
      // the solo daily's skill target (WorldLoops.dailyTarget, 2026-10-04)
      const [tg] = await ethCall(dep.worldLoops, '1418f065', ['uint32'], [w], ['uint16']);
      dailyTarget = Number(tg);
    }
    // the probe-gated curriculum (2026-09-30): gate, per-rung probe pools,
    // prerequisites, the pooled Trial, the brain spec (packed id<<16 | optimal)
    const [gate, trialDraws, trialMult, trialNeed, promoteTo, trainMask] = await ethCall(WC, 'cc6cf5c7', ['uint32'], [w],
      ['tuple(uint8,uint8,uint8,uint8,uint16,uint32)', 'uint256', 'uint16', 'uint8', 'uint8', 'uint16']);
    const unpack = (e) => ({ id: Number(BigInt(e) >> 16n), opt: Number(BigInt(e) & 0xFFFFn) });
    let pools = null, prereqs = null, trialPool = null;
    if (Number(gate[0]) > 0) {
      pools = [];
      for (let i = 0; i < rungs.length; i++) {
        const [pp] = await ethCall(WC, '9bd0d15c', ['uint32', 'uint256'], [w, i], ['uint256[]']);
        pools.push(pp.map(unpack));
      }
      // prereqsOf was dropped (EIP-170, 2026-10-02): every shipped curriculum is
      // linear (setCurriculum with an empty mask) == the demo's default
      prereqs = rungs.map((_, i) => (1 << i) - 1);
      pools.flat().forEach(e => trackIds.add(e.id));
    }
    if (Number(trialDraws) > 0) {
      const [tp] = await ethCall(WC, '45aef2f5', ['uint32'], [w], ['uint256[]']);
      trialPool = tp.map(unpack);
      trialPool.forEach(e => trackIds.add(e.id));
    }
    // cumulative skill (2026-10-02): lineageOf(0, w, 0) carries the world's
    // priorEvery / retainRaces / allowed sources
    const li = await ethCall(WC, '89f176ca', ['address', 'uint32', 'uint8'], ['0x0000000000000000000000000000000000000000', w, 0],
      ['uint64', 'uint64', 'uint8', 'uint8', 'uint64', 'bool', 'uint16']);
    const retention = Number(li[3]) > 0 ? [Number(li[2]), Number(li[3])] : null;
    worlds.push({ id: w, rungs: rungs.map(Number), trial: Number(trial), rootable, live, bar, dnf, maxTicks, mode: m, daily, dailyTarget,
      gate: Number(gate[0]) > 0 ? gate.map(Number) : null, pools, prereqs, trialPool, retention, sources: Number(li[4]),
      trialMult: Number(trialMult), trialNeed: Number(trialNeed), promoteTo: Number(promoteTo), trainMask: Number(trainMask) });
    rungs.forEach(t => trackIds.add(Number(t))); trackIds.add(Number(trial));
  }
  const chapters = [];
  const [nCh] = await ethCall(MC, 'a9d1225c', [], [], ['uint32']);
  for (let c = 1; c <= nCh; c++) {
    const [pairsA, pairsB, bar, live] = await ethCall(MC, '9cfe903b', ['uint32'], [c], ['uint256[]', 'uint256[]', 'uint32', 'bool', 'uint256']);
    const [world] = await ethCall(MC, 'aacaf6a0', ['uint32'], [c], ['uint32']);
    chapters.push({ id: c, world, pairsA: pairsA.map(Number), pairsB: pairsB.map(Number), bar, live });
    pairsA.concat(pairsB).forEach(t => trackIds.add(Number(t)));
  }
  const tracks = {};
  for (const id of [...trackIds].sort((a, b) => a - b)) {
    const [w, h, , tiles] = await ethCall(TM, '629058ca', ['uint256'], [id], ['uint8', 'uint8', 'uint16', 'bytes', 'bytes', 'bytes']);
    tracks[id] = { w, h, tiles: hex(tiles) };
  }
  const stars = JSON.parse(fs.readFileSync(path.join(ROOT, 'script/data/genesis-stars.json'), 'utf8'));
  const starters = ['ladder', 'ring', 'balanced'].map((k, i) => stars[k]
    ? { slot: i, key: k, carId: 0x57A00000 + i + 1, kind: stars[k].kind, words: stars[k].words.map(String) } : null);
  const out = `'use strict';
/* GENERATED by scripts/dump-demo-campaign.js from a local deploy (${new Date().toISOString().slice(0, 10)}).
 * Do not edit by hand: the campaign content the demo mirrors (W1..W${nWorlds} rungs,
 * trials, Trial protocols, ModeSpecs, daily-maze specs, the M5 chapter deck) plus the three Genesis
 * starter brains (script/data/genesis-stars.json). Track ids are the on-chain
 * TrackManager ids; tiles are raw bytes (hex). */
const CAMPAIGN_DATA = ${JSON.stringify({ worlds, chapters, tracks, starters })};
if (typeof module !== 'undefined') module.exports = CAMPAIGN_DATA;
`;
  fs.writeFileSync(path.join(ROOT, 'demo/campaign-data.js'), out);
  console.log(`wrote demo/campaign-data.js: ${nWorlds} worlds, ${nCh} chapters, ${Object.keys(tracks).length} tracks, ${starters.filter(Boolean).length} starters (${out.length} bytes)`);
})().catch(e => { console.error(e); process.exit(1); });
