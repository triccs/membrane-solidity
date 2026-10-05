'use strict';
// On-chain parity fixture for the ghost-wager twin (research/wager-house-edge.md
// §0.3 I2): wagers whose outcome the byte-exact JS twin predicts, replayed by
// test/WagerHouseEdgeSim.t.sol through the REAL WorldLoops commit / settle with
// the same bettor brains, days and pinned target hashes.
//
//   node scripts/wager-parity-fixture.js [rates.json] [out.json]
//
// Bettors per world: the held-out P3 best certified bud (scripts/wager-house-
// edge.py, from the merged rates) and the first certified bud of the held-out
// set. Daily wagers on 3 held-out days x 2 hashes. Exactly as
// WorldLoops.settleDailyWager (owner ruling 2026-10-04): k = keccak(blockhash,
// player, world, day); seed uint32(k); the TRACK a fresh draw of the world's
// daily family keyed by k (WorldDailyMaze.draw = demo/engine.js
// worldMaze.draw; no valid candidate -> the rung picked by k). The fixture
// records each drawn track's tiles so the on-chain replay can be diffed. The
// trial-track wager is retired (no trial entries). HARNESS: the `gd` harness
// (scripts/wager-rates.js, WAGER_HARNESS).
// Integration 2026-10-04: W5 / W6 dailies are the flow-convention families
// (DailySpecs 44 / 44 ticks, W6 ripen 1 / harvest 60; campaign-trials.md
// §23-§24) — the harness's daily.js must carry those ticks and modes. The W5 /
// W6 bettor brains and ghosts are still the pre-flow populations (re-pick flag).
const path = require('path');
const fs = require('fs');
const { execFileSync } = require('child_process');
const ROOT = path.resolve(__dirname, '..');
process.env.QROOT = process.env.QROOT || ROOT;
const H = process.env.WAGER_HARNESS
  || '/tmp/claude-0/-home-user-membrane-solidity/6c7b0d45-05cd-5d73-a052-1b8aca8d45d1/scratchpad/w26';
const RATES = path.resolve(process.argv[2] || path.join(ROOT, 'script/data/wager-rates.json'));
const OUT = path.resolve(process.argv[3] || path.join(ROOT, 'test/fixtures/wager-parity.json'));
const SUMF = path.join(require('os').tmpdir(), `wager-summary-${process.pid}.json`);
execFileSync('python3', [path.join(ROOT, 'scripts/wager-house-edge.py'), '--rates', RATES, '--no-fail', '--json', SUMF], { encoding: 'utf8' });
const summary = JSON.parse(fs.readFileSync(SUMF, 'utf8'));
fs.unlinkSync(SUMF);
process.chdir(H);
// Two harnesses: the 2026-10-02 rigor harness (daily.js + pops.json, days
// 20810-20812) or the 2026-10-04 daily-difficulty twin (`gd`: dd.js, its own
// held-out population, days 21100-21102; research/dailies-difficulty.md §7.12).
const GD = fs.existsSync(path.join(H, 'dd.js'));
const L = require(path.join(H, 'lib.js'));
const DD = GD ? require(path.join(H, 'dd.js')) : null;
if (!GD) throw new Error('the settle-drawn fixture needs the gd harness (dd.js)');
const CD = require(path.join(ROOT, 'demo/campaign-data.js'));
const GH = JSON.parse(fs.readFileSync(path.join(ROOT, 'script/data/daily-ghosts.json')));
const SPEC = GD ? null : JSON.parse(fs.readFileSync('pops.json'));
const DAYS = GD ? [21100, 21101, 21102] : [20810, 20811, 20812];
const heldRows = (wid) => (GD
  ? (wid === 1 ? DD.w1Rows('held').map(r => ({ line: r.line, s: r.s, w1: r.w1, kind: 2 })) : DD.certRows(wid, 'held'))
  : SPEC[wid].cert.held.flatMap(f => JSON.parse(fs.readFileSync(f))).filter(r => r.words || r.w1));
const kindOf = (wid, r) => (GD ? (r.kind || 2) : SPEC[wid].kind);
const MODES = GD ? DD.MODES : { 5: { winCondition: 2, winEventClass: 3, winEventTeam: false, carryEnabled: true, deliverReward: 40, deliverTeam: false },
  6: { winCondition: 2, winEventClass: 2, winEventTeam: true, harvestReward: 60, harvestTeam: false, ripenTicks: 1 } };   // ContentBuilder.farmMode (2026-10-03 flow W6)
// The engine mixes the low 32 bits of each CAR ID into its RNG (tie-breaks,
// exploration), so an exact replay races the chain's own car ids: the ghost
// at GhostImport's carId and the bettor's brain at the commit's frozen clone.
function loadAt(id, words, kind) { L.E.setBrainKind(id, kind, 1); L.E.setNNBrainWeights(id, words.map(BigInt)); return id; }
const GHOST_CAR_BASE = 0x6D6C0000n;                                                     // GhostImport.GHOST_CAR_BASE_DEFAULT
const dailyClone = (player) => L.kec([['str', 'WL.dwager'], ['addr', player], ['u16', 1]]);   // WorldLoops.dailyWagerCarId(player, 1)
const hx = (n) => '0x' + BigInt.asUintN(256, BigInt(n)).toString(16).padStart(64, '0');
const keyOf = (bh, player, wid, day) => L.kec([['u256', bh], ['addr', player], ['u32', wid], ['u32', day]]);
/// WorldLoops._wagerTrack: the world's daily family (DailySpecs, as dd.js SPEC) drawn by k
function drawnTrack(wid, k) {
  const sp = L.WM.specObj([1, DD.SPEC[wid].fam, 0, 0, false, 0, 0, 0, 0, 0, 0, 0, 0, DD.SPEC[wid].ticks]);
  const g = L.WM.draw(sp, k);
  if (!g.ok) throw new Error('no valid draw (the fixture expects the family path)');
  return L.track(g.w, g.h, g.tiles, 'draw');
}
function cfg(wid, seed, ticks) {
  return L.C.applyMode({ raceEps: [4, 3], maxTicks: ticks, nnExtInputs: true, seed: seed >>> 0, duelGame: 1, noLearnMask: 3 }, MODES[wid] || {});
}
function beat(wid, res) {   // DailyRaceLib.score(beatGhost)
  const m = MODES[wid];
  if (m) {
    const lr = res.lastRace, v = m.winEventClass === 3 ? lr.delivers : lr.harvests;
    const mine = (v && v[0]) || 0, theirs = (v && v[1]) || 0;
    return mine > theirs || (m.winEventClass === 3 && mine === theirs && mine !== 0 && res.subjectRank === 0);
  }
  return res.subjectFinished && res.subjectRank === 0;
}
const out = { _note: 'Generated by scripts/wager-parity-fixture.js: twin-predicted daily ghost-wager outcomes (track drawn at settle, 2026-10-04), replayed on chain by test/WagerHouseEdgeSim.t.sol.',
  ratesGhosts: {}, worlds: [] };
for (let wid = 1; wid <= 6; wid++) {
  const g = GH['w' + wid];
  if (!g) continue;
  const gid = loadAt(GHOST_CAR_BASE + BigInt(wid), g.words, g.kind);
  const rows = heldRows(wid);
  const tagOf = (r) => `W${wid}.CERT.${L.LINES[r.line]}.${r.s}`;
  const best = summary.worlds['w' + wid].daily.P3.tag;
  const picks = [rows.find(r => tagOf(r) === best), rows[0]].filter((r, i, a) => r && a.findIndex(x => x === r) === i);
  const W = { world: wid, ghost: g.source, bettors: [] };
  picks.forEach((r, bi) => {
    const words = (r.words || r.w1).map(String);
    // one wallet per wager: a wallet has ONE attempt per world per day
    let pn = 0;
    const nextPlayer = () => '0x' + (0xBE770000 + wid * 4096 + bi * 256 + pn++).toString(16).padStart(40, '0');
    const B = { tag: tagOf(r), kind: kindOf(wid, r), words, daily: [] };
    for (const day of DAYS) {
      for (let i = 0; i < 2; i++) {
        const bh = L.kec([['str', 'wager-parity'], ['u32', wid], ['u32', day], ['u32', bi], ['u32', i]]);
        const player = nextPlayer();
        const id = loadAt(dailyClone(player), words, kindOf(wid, r));
        const k = keyOf(bh, player, wid, day);
        const t = drawnTrack(wid, k);
        const res = L.race([id, gid], t, cfg(wid, L.u32(k), DD.SPEC[wid].ticks));
        B.daily.push({ day, hash: hx(bh), player, won: beat(wid, res), tiles: '0x' + Buffer.from(t.tiles).toString('hex') });
      }
    }
    W.bettors.push(B);
    process.stderr.write(`w${wid} ${B.tag}: daily ${B.daily.map(x => +x.won).join('')}\n`);
  });
  out.worlds.push(W);
}
fs.writeFileSync(OUT, JSON.stringify(out, null, 1));
process.stderr.write('wrote ' + OUT + '\n');
