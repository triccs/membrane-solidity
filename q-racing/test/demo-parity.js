#!/usr/bin/env node
'use strict';
/* DEMO-ENGINE DIFFERENTIAL HARNESS — node side.
 *
 * Replays every op-log written by test/DemoParity.t.sol (test/parity/out/*.jsonl)
 * through the demo's byte-exact JS twin (demo/engine.js -> ENGINE.chain) and
 * compares EVERY output the Solidity side recorded:
 *   - TrackManager: id, par (fastest), progress bytes, start list, equidistant flag
 *   - runRace: return tuple, RaceReplay {ticks, numCars, pbp, rps, modeFlags,
 *     ripenTicks}, LastRace {tierTag, training, ticks, numCars, subjectRank,
 *     replayHash, rankIdx, steps, finishedFlags}, per-mode readouts (dm hits/
 *     alive/outTick, harvests, rams, pickups/delivers, drafts)
 *   - brains: tabular rows (qStates order + packed Q) + brainStats, packed NN
 *     words (all lanes, incl. the init-garbage tail lanes), RPS + Blotto duel
 *     brains and the shared win/loss/draw record
 *
 * USAGE (from q-racing/):
 *   forge test --offline --match-path test/DemoParity.t.sol   # regenerate dumps
 *   node test/demo-parity.js [scenario ...]                    # compare
 * Exit code 0 iff every scenario is byte-exact.
 */
const fs = require('fs');
const path = require('path');
const ENGINE = require('../demo/engine.js');
const C = ENGINE.chain;

const OUT = process.env.PARITY_DIR || path.join(__dirname, 'parity', 'out');
const PLAYER = '0x000000000000000000000000000000000000beef';

const hex = (b) => C.toHex(b);
const fromHex = (s) => {
  const h = s.startsWith('0x') ? s.slice(2) : s;
  const o = new Uint8Array(h.length / 2);
  for (let i = 0; i < o.length; i++) o[i] = parseInt(h.substr(i * 2, 2), 16);
  return o;
};
const w64 = (w) => '0x' + BigInt(w).toString(16).padStart(64, '0');
const eqArr = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

function firstPbpDiff(a, b, n) {
  const A = fromHex(a), B = fromHex(b);
  for (let i = 0; i < Math.max(A.length, B.length); i++) {
    if (A[i] !== B[i]) {
      const rec = Math.floor(i / 3), tick = Math.floor(rec / n), car = rec % n;
      const f = ['x', 'y', 'flags'][i % 3];
      return `tick ${tick} car ${car} ${f}: sol=${A[i]} js=${B[i]}`;
    }
  }
  return 'length only';
}

function runScenario(file) {
  const lines = fs.readFileSync(file, 'utf8').split('\n').filter(Boolean);
  const E = C.createEngine();
  const stats = { ops: lines.length, races: 0, trainRaces: 0, cars: 0, rpsEvents: 0, jumps: 0, fires: 0, dodges: 0,
                  smashBits: 0, rams: 0, drafts: 0, pickups: 0, delivers: 0, harvests: 0, dmHits: 0, nnChecks: 0,
                  brainChecks: 0, kinds: new Set() };
  const fail = (i, op, what) => ({ ok: false, at: i, op: op.op, what, stats });
  for (let i = 0; i < lines.length; i++) {
    const op = JSON.parse(lines[i]);
    try {
      switch (op.op) {
        case 'addTrack':
        case 'addRealmTrack': {
          const tiles = fromHex(op.tiles);
          const id = op.op === 'addTrack' ? E.addTrack(op.w, op.h, tiles) : E.addRealmTrack(op.w, op.h, tiles, fromHex(op.ext));
          const t = E.getTrack(id);
          const o = op.out;
          if (id !== o.id) return fail(i, op, `track id ${id} != ${o.id}`);
          if (t.fastest !== o.fastest) return fail(i, op, `fastest ${t.fastest} != ${o.fastest}`);
          if (hex(t.progress) !== o.progress) return fail(i, op, 'progress bytes differ');
          if (hex(t.starts) !== o.starts) return fail(i, op, 'starts differ');
          if (t.equidistantStarts !== o.equi) return fail(i, op, 'equidistantStarts differs');
          break;
        }
        case 'setBrainKind': E.setBrainKind(BigInt(op.id), op.kind, op.seed); break;
        case 'promoteBrain': E.promoteBrain(BigInt(op.parent), BigInt(op.child), op.seed); break;
        case 'promoteToDodge': E.promoteToDodge(BigInt(op.parent), BigInt(op.child), op.seed); break;
        case 'breedBrains': E.breedBrains(BigInt(op.a), BigInt(op.b), BigInt(op.child), op.seed, op.mut, op.inh); break;
        case 'checkNN': {
          stats.nnChecks++;
          const nn = E.getNNBrain(BigInt(op.id));
          if (nn.kind !== op.out.kind) return fail(i, op, `kind ${nn.kind} != ${op.out.kind}`);
          stats.kinds.add(nn.kind);
          const js = nn.words.map(w64);
          if (js.length !== op.out.words.length) return fail(i, op, `word count ${js.length} != ${op.out.words.length}`);
          for (let k = 0; k < js.length; k++) {
            if (js[k] !== op.out.words[k].toLowerCase()) return fail(i, op, `NN word ${k} differs (id ${op.id})`);
          }
          break;
        }
        case 'checkBrain': {
          stats.brainChecks++;
          const b = E.getBrain(BigInt(op.id));
          if (!eqArr(b.hashes, op.out.hashes)) return fail(i, op, `tabular hashes/order differ (id ${op.id}: ${b.hashes.length} vs ${op.out.hashes.length})`);
          if (!eqArr(b.packed, op.out.packed)) return fail(i, op, `tabular Q rows differ (id ${op.id})`);
          const st = E.brainStats(BigInt(op.id));
          if (!eqArr([st.statesSeen, st.avgConfPct, st.wallStates], op.out.stats)) return fail(i, op, 'brainStats differ');
          break;
        }
        case 'checkDuel': {
          const r = E.getRpsBrain(BigInt(op.id)), bl = E.getBlotBrain(BigInt(op.id));
          if (!eqArr(r.table.flat(), op.out.rps)) return fail(i, op, `RPS brain differs (id ${op.id})`);
          if (!eqArr(bl.table.flat(), op.out.blot)) return fail(i, op, `Blotto brain differs (id ${op.id})`);
          if (!eqArr([r.wins, r.losses, r.draws], op.out.rec)) return fail(i, op, `duel record differs (id ${op.id})`);
          break;
        }
        case 'race': {
          const cfg = Object.assign({}, op.cfg);
          const res = E.runRace(PLAYER, op.ids.map(BigInt), op.track, cfg);
          const o = op.out, rp = res.replay, lr = res.lastRace;
          const n = op.ids.length;
          stats.races++; if (cfg.training) stats.trainRaces++; stats.cars += n;
          if (hex(rp.pbp) !== o.pbp) return fail(i, op, 'pbp differs: ' + firstPbpDiff(o.pbp, hex(rp.pbp), n));
          if (hex(rp.rps) !== o.rps) return fail(i, op, `rps differs: sol=${o.rps} js=${hex(rp.rps)}`);
          const cmp = [
            ['ret.rank', res.subjectRank, o.ret[0]], ['ret.fin', res.subjectFinished, o.ret[1]], ['ret.steps', res.subjectSteps, o.ret[2]],
            ['ticks', rp.ticks, o.ticks], ['numCars', rp.numCars, o.numCars],
            ['modeFlags', rp.modeFlags, o.modeFlags], ['ripenTicks', rp.ripenTicks, o.ripenTicks],
            ['lr.tierTag', lr.tierTag, o.lr.tierTag], ['lr.training', lr.training, o.lr.training],
            ['lr.ticks', lr.ticks, o.lr.ticks], ['lr.numCars', lr.numCars, o.lr.numCars],
            ['lr.subjectRank', lr.subjectRank, o.lr.subjectRank], ['lr.replayHash', lr.replayHash, o.lr.replayHash],
            ['lr.rankIdx', hex(lr.rankIdx), o.lr.rankIdx], ['lr.fin', hex(lr.finishedFlags), o.lr.fin],
          ];
          for (const [k, a, b] of cmp) if (a !== b) return fail(i, op, `${k}: js=${a} sol=${b}`);
          if (!eqArr(lr.steps, o.lr.steps)) return fail(i, op, 'lr.steps differ');
          const ro = o.ro;
          const arrs = [['dmHits', lr.dmHits, ro.dmHits], ['dmOutTick', lr.dmOutTick, ro.dmOutTick],
            ['harvests', lr.harvests, ro.harvests], ['rams', lr.rams, ro.rams], ['pickups', lr.pickups, ro.pickups],
            ['delivers', lr.delivers, ro.delivers], ['drafts', lr.drafts, ro.drafts]];
          for (const [k, a, b] of arrs) if (!eqArr(a, b)) return fail(i, op, `readout ${k}: js=${a} sol=${b}`);
          if (hex(lr.dmAlive) !== ro.dmAlive) return fail(i, op, 'readout dmAlive differs');
          // exercised-feature tallies (proves the scenario actually hit the verbs)
          stats.rpsEvents += rp.rps.length / 3;
          for (let p = 2 + 3 * n; p < rp.pbp.length; p += 3) {
            const a = rp.pbp[p] >> 4;
            if (rp.pbp[p] & 8) stats.smashBits++;
            if (a === 8) stats.jumps++; else if (a >= 4 && a <= 7) stats.fires++; else if (a === 9) stats.dodges++;
          }
          const sum = (a) => a.reduce((x, y) => x + y, 0);
          // (readouts are sticky per player in LastRace storage — only tally armed modes)
          if (cfg.ramEnabled) stats.rams += sum(ro.rams);
          if (cfg.draftEnabled) stats.drafts += sum(ro.drafts);
          if (cfg.carryEnabled) { stats.pickups += sum(ro.pickups); stats.delivers += sum(ro.delivers); }
          if (cfg.winCond === 2) stats.harvests += sum(ro.harvests);
          if (cfg.dmHp > 0) stats.dmHits += sum(ro.dmHits);
          break;
        }
        case 'resetBrain': E.resetBrain(BigInt(op.id)); break;
        case 'checkQRow': {
          const id = BigInt(op.id), k = E.getNNBrain(id).kind;
          const q = k === 3 ? E.nnQRow9(id, op.hash) : k === 4 ? E.nnQRow10(id, op.hash) : E.nnQRow(id, op.hash);
          if (!eqArr(q, op.out)) return fail(i, op, `nnQRow differs: js=${q} sol=${op.out}`);
          break;
        }
        case 'duelOnce': {
          const m = op.masks;
          const aw = E.duelOnce(BigInt(op.a), BigInt(op.b), op.seed, op.game, op.bo3, m[0], m[1], m[2], m[3], m[4]);
          if (aw !== op.out) return fail(i, op, `duelOnce: js=${aw} sol=${op.out}`);
          break;
        }
        default: return fail(i, op, 'unknown op ' + op.op);
      }
    } catch (e) {
      return fail(i, op, 'JS threw: ' + (e && e.stack || e));
    }
  }
  return { ok: true, stats };
}

/// World daily mazes (dailies v2): WorldMazeGen.generate + ClassMaze.analyze +
/// WorldDailyMaze.previewSeed, candidate by candidate (world-maze.wmaze).
/// The DailySpecs presets, in test/DemoParity.t.sol WorldMazeParityTest._spec order.
function MAZE_SPECS() {
  const WM = ENGINE.worldMaze;
  return [
    { w: 11, h: 11, openPct: 40, goo: 3, boosts: 2 },
    { w: 13, h: 13, openPct: 35, goo: 4, gooOffLine: true, boosts: 4 },
    { w: 11, h: 11, openPct: 30, goo: 2, boosts: 1, hurdles: 2 },
    { w: 11, h: 11, openPct: 40, goo: 2, boosts: 1, crates: 3 },
    { w: 11, h: 11, openPct: 40, goo: 1, items: 2, deposits: 2, maxTicks: 60 },
    { w: 11, h: 11, openPct: 40, goo: 1, plots: 5, maxTicks: 40 },
    // DailySpecs.*Family (WorldFamilyGen family draws, 2026-09-30)
    { w: 1, h: 1 }, { w: 1, h: 2 }, { w: 1, h: 3, maxTicks: 40 }, { w: 1, h: 4, maxTicks: 40 },
    { w: 1, h: 5, maxTicks: 60 }, { w: 1, h: 6, maxTicks: 30 },
  ].map(o => WM.specObj(WM.specTuple(o)));
}

function checkWorldMaze() {
  const f = path.join(OUT, 'world-maze.wmaze');
  if (!fs.existsSync(f)) { console.log('world maze: no dump (skipped)'); return 0; }
  const WM = ENGINE.worldMaze;
  const specs = MAZE_SPECS();
  const lines = fs.readFileSync(f, 'utf8').split('\n').filter(Boolean);
  let bad = 0, okN = 0;
  for (const ln of lines) {
    const r = JSON.parse(ln);
    const seed = WM.previewSeed(r.space, r.world, r.day, r.attempt);
    const g = WM.generate(specs[r.preset], seed);
    const a = WM.analyze(g.tiles, g.w, g.h);
    const same = seed === r.seed && g.ok === r.ok && a.solvable === r.solvable && a.aliasPct === r.alias && hex(g.tiles) === r.tiles;
    if (!same) { if (bad++ < 3) console.log(`FAIL world maze preset ${r.preset} day ${r.day} attempt ${r.attempt}: seed ${seed}/${r.seed} ok ${g.ok}/${r.ok} alias ${a.aliasPct}/${r.alias} tiles ${hex(g.tiles) === r.tiles}`); }
    else if (r.ok) okN++;
  }
  console.log(bad ? `world maze: ${bad}/${lines.length} candidates FAILED` : `world maze: ${lines.length} candidates byte-exact (${okN} placed)`);
  return bad;
}

/// The daily ghost wager's SETTLE-TIME draw (WorldDailyMaze.draw, owner ruling
/// 2026-10-04): per preset and key, the kept candidate (wager-draw.wmaze).
function checkWagerDraw() {
  const f = path.join(OUT, 'wager-draw.wmaze');
  if (!fs.existsSync(f)) { console.log('wager draw: no dump (skipped)'); return 0; }
  const WM = ENGINE.worldMaze, specs = MAZE_SPECS();
  const lines = fs.readFileSync(f, 'utf8').split('\n').filter(Boolean);
  let bad = 0, okN = 0;
  for (const ln of lines) {
    const r = JSON.parse(ln);
    const g = WM.draw(specs[r.preset], BigInt(r.key));
    const same = g.ok === r.ok && (!r.ok || (g.w === r.w && g.h === r.h && hex(g.tiles) === r.tiles));
    if (!same) { if (bad++ < 3) console.log(`FAIL wager draw preset ${r.preset} key ${r.key}: ok ${g.ok}/${r.ok}`); }
    else if (r.ok) okN++;
  }
  console.log(bad ? `wager draw: ${bad}/${lines.length} draws FAILED` : `wager draw: ${lines.length} draws byte-exact (${okN} drawn)`);
  return bad;
}

function main() {
  if (!fs.existsSync(OUT)) { console.error('no dumps: run forge test --offline --match-path test/DemoParity.t.sol first'); process.exit(2); }
  const want = process.argv.slice(2);
  const files = fs.readdirSync(OUT).filter(f => f.endsWith('.jsonl'))
    .filter(f => !want.length || want.includes(f.replace(/\.jsonl$/, ''))).sort();
  if (!files.length) { console.error('no scenario dumps found in ' + OUT); process.exit(2); }
  let bad = 0;
  for (const f of files) {
    const t0 = Date.now();
    const r = runScenario(path.join(OUT, f));
    const s = r.stats;
    const feat = `races=${s.races} (train ${s.trainRaces}) rpsEv=${s.rpsEvents} jumps=${s.jumps} fires=${s.fires} ` +
      `dodges=${s.dodges} bit3=${s.smashBits} rams=${s.rams} drafts=${s.drafts} pick=${s.pickups} deliv=${s.delivers} ` +
      `harv=${s.harvests} dmHits=${s.dmHits} nnKinds=[${[...s.kinds].sort()}] checks=${s.brainChecks}tab/${s.nnChecks}nn`;
    const name = f.replace(/\.jsonl$/, '').padEnd(16);
    if (r.ok) console.log(`PASS ${name} ${s.ops} ops, ${Date.now() - t0}ms  ${feat}`);
    else { bad++; console.log(`FAIL ${name} op #${r.at} (${r.op}): ${r.what}\n     ${feat}`); }
  }
  console.log(bad ? `\n${bad}/${files.length} scenario(s) FAILED` : `\nall ${files.length} scenarios byte-exact`);
  const mazeBad = !want.length ? checkWorldMaze() + checkWagerDraw() : 0;
  process.exit(bad || mazeBad ? 1 : 0);
}
main();
