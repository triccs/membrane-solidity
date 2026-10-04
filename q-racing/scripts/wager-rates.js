'use strict';
// Ghost-wager win rates on the byte-exact JS twin (research/wager-house-edge.md §0.3).
//
//   node scripts/wager-rates.js <wid 1..6> <cal|held> [out.json]
//
// Measures, per population arm and per bud, how often the bud beats the world's
// ghost in BOTH BYTES wagers of src/WorldLoops.sol:
//   daily  — the day's family-draw track (WorldDailyMaze, campaign space 1),
//            DailyRaceLib head-to-head (eps 4 vs 3, Lane Blotto, noLearnMask 3,
//            the world's mode), K seeds per (bud, day): half SELECT, half EVAL;
//   trial  — (W1-W4; mode worlds have no trial-track wager) the world's on-chain
//            trial track (demo/campaign-data.js `trial`), the same DailyRaceLib
//            race with the world's trialMaxTicks, plus each other trial-pool draw
//            (the pool-drawn variant) and the pre-2026-10-03 cfg (reported only).
// The seed stands in for keccak(blockhash(target), player, world, day): any
// uniform u32 has the same distribution.
//
// HARNESS: the 2026-10-02 rigor harness + populations (lib.js / daily.js /
// worlds.js / pops.json, research/dailies-difficulty.md §6), WAGER_HARNESS env
// (default: this session's scratch w26/). The harness loads demo/engine.js from
// QROOT (default: this checkout). GHOSTS env: the ghost file (default
// script/data/daily-ghosts.json) — point it at a re-picked ghost set to re-run.
// Output: one JSON per (world, phase); scripts/wager-house-edge.py merges them.
const path = require('path');
const fs = require('fs');
const ROOT = path.resolve(__dirname, '..');
process.env.QROOT = process.env.QROOT || ROOT;
const H = process.env.WAGER_HARNESS
  || '/tmp/claude-0/-home-user-membrane-solidity/6c7b0d45-05cd-5d73-a052-1b8aca8d45d1/scratchpad/w26';
process.chdir(H);
// `gd` mode: the 2026-10-04 daily-difficulty twin (lane ghosts-dailies; its own
// arms, days and populations): scripts/wager-rates-gd.js, same output schema.
if (fs.existsSync(path.join(H, 'dd.js'))) return require('./wager-rates-gd.js')(H, ROOT);
const L = require(path.join(H, 'lib.js')), D = require(path.join(H, 'daily.js')), W = require(path.join(H, 'worlds.js'));
const CD = require(path.join(ROOT, 'demo/campaign-data.js'));

const wid = +process.argv[2], phase = process.argv[3];
const out = process.argv[4] || path.join(ROOT, `cache/wager-rates-w${wid}-${phase}.json`);
const GH = JSON.parse(fs.readFileSync(process.env.GHOSTS || path.join(ROOT, 'script/data/daily-ghosts.json')));
const K = +(process.env.K || 32), KC = +(process.env.KC || 16);           // seeds per (bud, day): CERT / controls
const KT = +(process.env.KT || 32), KTC = +(process.env.KTC || 16);       // seeds on the fixed trial track
const KP = +(process.env.KP || 8), KPC = +(process.env.KPC || 4);         // seeds per other pool draw
const NPART = +(process.env.NPART || 3), NMEM = +(process.env.NMEM || 3), MEM_RACES = +(process.env.MEM_RACES || 2400);
const CTL = process.env.CTL !== '0' && phase === 'held';                  // PART / MEM: held-out only
const SPEC = JSON.parse(fs.readFileSync('pops.json'))[wid];
const CAL = Array.from({ length: 10 }, (_, i) => 20800 + i), HELD = Array.from({ length: 20 }, (_, i) => 20810 + i);
const days = phase === 'cal' ? CAL : HELD;
const t0 = Date.now();
const log = (...a) => process.stderr.write(`[w${wid} ${phase} ${((Date.now() - t0) / 1000).toFixed(0)}s] ${a.join(' ')}\n`);

// ---- populations: EXACTLY dg.js's construction order (ids from 5000000), so
// salt 0 reproduces the §6 held-out table (instrument check I0)
let nextId = 5000000n;
function load(words, kind) { const id = nextId++; L.E.setBrainKind(id, kind, 1); L.E.setNNBrainWeights(id, words.map(BigInt)); return id; }
function rows(files) { const o = []; for (const f of files) o.push(...JSON.parse(fs.readFileSync(f))); return o; }
const certRows = rows(SPEC.cert[phase]).filter(r => r.words || r.w1);
const CERT = certRows.map(r => ({ arm: 'CERT', tag: `W${wid}.CERT.${L.LINES[r.line]}.${r.s}`, line: r.line, s: r.s, id: load(r.words || r.w1, SPEC.kind) }));
const w1Rows = rows(SPEC.w1[phase]).filter(r => r.cert);
const UNTR = w1Rows.slice(0, SPEC.nCtl || 30).map(r => {
  if (wid === 1) return { arm: 'UNTR', tag: `W1.UNTR(starter).${L.LINES[r.line]}.${r.s}`, line: r.line, s: r.s, id: load(r.starter, 2) };
  const parent = load(r.w1, 2), id = nextId++;
  L.cbud(parent, id, L.walkSeed(wid, r.line, r.s, 55));
  if (SPEC.kind === 3) L.E.promoteBrain(id, id, 7);
  return { arm: 'UNTR', tag: `W${wid}.UNTR.${L.LINES[r.line]}.${r.s}`, line: r.line, s: r.s, id };
});
const offRows = rows(SPEC.off[phase]).filter(r => r[SPEC.off.field || 'words']);
const OFF = offRows.slice(0, SPEC.nCtl || 30).map(r => ({ arm: 'OFF', tag: `OFF.${SPEC.off.name}.${L.LINES[r.line]}.${r.s}`, line: r.line, s: r.s,
  id: load(r[SPEC.off.field || 'words'], SPEC.off.kind || 2) }));
const BLANK = Array.from({ length: 10 }, (_, i) => {
  const id = nextId++; L.E.setBrainKind(id, 2, 9000 + i); if (SPEC.kind === 3) L.E.promoteBrain(id, id, 9);
  return { arm: 'BLANK', tag: 'BLANK.' + i, line: -1, s: i, id };
});
const gsrc = GH['w' + wid];
if (!gsrc) { log('no ghost for this world in', process.env.GHOSTS || 'daily-ghosts.json'); process.exit(0); }
const gid = load(gsrc.words, gsrc.kind);

// ---- I0: dg.js's held-out rate (salt 0) per arm
function rate0(arm) {
  let s = 0, g = 0, n = 0;
  for (const b of arm) for (const d of days) { n++; if (D.solo(wid, d, b.id)) s++; if (D.vsGhost(wid, d, b.id, gid).beat) g++; }
  return { S: +(100 * s / n).toFixed(1), G: +(100 * g / n).toFixed(1), n };
}
const i0 = { CERT: rate0(CERT), UNTR: rate0(UNTR), OFF: rate0(OFF), BLANK: rate0(BLANK) };
log('I0', JSON.stringify(i0));

// ---- PART / MEM (held-out): branch-ins of the same parents, through the twin's world
function worldDef() {
  if (wid === 1) return W.w1();
  if (wid === 2) return require(path.join(H, 'w2new.js')).w2new();
  if (wid === 3) return require(path.join(H, 'wverb.js')).w3v2();
  if (wid === 4) return require(path.join(H, 'wverb.js')).w4v2();
  if (wid === 5) { process.env.W5MIN = '2'; process.env.W5PE = '0'; process.env.W5RR = '0'; return require(path.join(H, 'wev.js')).w5(); }
  process.env.W6MIN = '4'; process.env.W6PE = '0'; process.env.W6RR = '0'; return require(path.join(H, 'wev.js')).w6();
}
const W1 = L.registerWorld(W.w1());
const Wd = wid === 1 ? W1 : L.registerWorld(worldDef());
const PART = [], MEM = [];
if (CTL) {
  const lineage = wid === 1 ? 0 : L.lineageFrom(W1);
  const pick = (line, n) => w1Rows.filter(r => r.line === line).slice(0, n);
  const branch = (r, slot, tag) => {
    const p = L.player(r.line, r.s);
    let parent;
    if (wid === 1) parent = L.starter(r.line, r.s);
    else { parent = L.budCarId(p, 1, 0); L.E.setBrainKind(parent, 2, 1); L.E.setNNBrainWeights(parent, r.w1.map(BigInt)); }
    return L.newBud(Wd, p, slot, parent, L.walkSeed(wid, r.line, r.s, tag), lineage);
  };
  const keep = (b, arm, r, extra) => {   // copy the trained bud to a fresh id (bud ids are per (player, world, slot))
    const id = nextId++; L.copyBrain(b.id, id);
    return Object.assign({ arm, tag: `W${wid}.${arm}.${L.LINES[r.line]}.${r.s}`, line: r.line, s: r.s, id }, extra);
  };
  for (let line = 0; line < 3; line++) {
    for (const r of pick(line, NPART)) {
      const b = branch(r, 4, 77);
      let spent = 0, grad = false;
      while (!grad && spent < 800) { L.train(b, 0, 16); spent += 16; grad = L.probe(b, 0).grad; }
      PART.push(keep(b, 'PART', r, { races: b.races, grad: grad ? 1 : 0 }));
      log('PART', PART[PART.length - 1].tag, 'races', b.races, 'grad', grad);
    }
    for (const r of pick(line, NMEM)) {
      const b = branch(r, 5, 88);
      L.train(b, 0, MEM_RACES, Wd.rungs[0]);
      MEM.push(keep(b, 'MEM', r, { races: b.races }));
      log('MEM', MEM[MEM.length - 1].tag, 'races', b.races);
    }
  }
}

// ---- the races
const u32 = L.u32;
function daily(b, k) {   // per day: [SELECT wins, EVAL wins] (k/2 seeds each)
  const h = k / 2;
  return days.map(d => {
    let sel = 0, ev = 0;
    for (let s = 0; s < k; s++) if (D.vsGhost(wid, d, b.id, gid, s).beat) { if (s < h) sel++; else ev++; }
    return [sel, ev];
  });
}
const RACING = wid <= 4;   // registerWorldGhost refuses mode worlds (W5 / W6)
const WINFO = CD.worlds.find(x => x.id === wid);
function chainTrack(id) { const t = CD.tracks[String(id)]; return L.track(t.w, t.h, Buffer.from(t.tiles, 'hex'), 'chain' + id); }
let TT = null, POOL = [];
const i1 = {};
if (RACING) {
  TT = chainTrack(WINFO.trial);
  POOL = (WINFO.trialPool || []).filter(e => e.id !== WINFO.trial).map(e => chainTrack(e.id));
  i1.trialTileEq = !!Wd.trialTrack && Wd.trialTrack.key === TT.key;
  i1.poolEq = !!Wd.trialPool && Wd.trialPool.length === (WINFO.trialPool || []).length
    && Wd.trialPool.every((t, j) => t.key === chainTrack(WINFO.trialPool[j].id).key);
  log('I1', JSON.stringify(i1));
}
const TMAX = WINFO ? WINFO.maxTicks : 0;   // worldInfo.trialMaxTicks
function trialRace(id, t, seed, base) {
  const cfg = base
    ? { raceEps: [4, 3], seed: seed >>> 0, nnExtInputs: L.E.getNNBrain(id).kind !== 0, duelGame: 1, noLearnMask: 3 }
    : { raceEps: [4, 3], maxTicks: TMAX, nnExtInputs: true, seed: seed >>> 0, duelGame: 1, noLearnMask: 3 };
  const res = L.race([id, gid], t, L.C.applyMode(cfg, Wd.mode || {}));
  return base ? res.subjectRank === 0 : (res.subjectFinished && res.subjectRank === 0);
}
const tseed = (id, j, s) => u32(L.kec([['str', 'TW'], ['u32', wid], ['u256', id], ['u32', j], ['u32', s]]));
function trial(b, kt, kp) {
  let sel = 0, ev = 0, base = 0;
  for (let s = 0; s < kt; s++) if (trialRace(b.id, TT, tseed(b.id, 0, s), false)) { if (s < kt / 2) sel++; else ev++; }
  for (let s = 0; s < kt / 2; s++) if (trialRace(b.id, TT, tseed(b.id, 0, 1000 + s), true)) base++;
  const pool = POOL.map((t, j) => { let w = 0; for (let s = 0; s < kp; s++) if (trialRace(b.id, t, tseed(b.id, j + 1, s), false)) w++; return w; });
  return { sel, ev, base, pool };
}

const arms = { CERT, UNTR, OFF, BLANK, PART, MEM };
const res = { world: wid, phase, ghost: gsrc.source, ghostKind: gsrc.kind, days, K, KC, KT, KTC, KP, KPC, trialMaxTicks: TMAX, i0, i1, arms: {} };
for (const [name, arm] of Object.entries(arms)) {
  const cert = name === 'CERT';
  res.arms[name] = arm.map(b => {
    const r = { tag: b.tag, line: b.line, s: b.s, daily: daily(b, cert ? K : KC) };
    if (b.races !== undefined) r.races = b.races;
    if (b.grad !== undefined) r.grad = b.grad;
    if (RACING) r.trial = trial(b, cert ? KT : KTC, cert ? KP : KPC);
    return r;
  });
  const tot = res.arms[name].reduce((a, r) => { for (const [x, y] of r.daily) { a.w += x + y; } a.n += r.daily.length * (cert ? K : KC); return a; }, { w: 0, n: 0 });
  log(name, 'buds', arm.length, 'daily p', (tot.w / Math.max(1, tot.n)).toFixed(3));
  fs.writeFileSync(out, JSON.stringify(res));
}
log('done', out, 'races', L.stats().races);
