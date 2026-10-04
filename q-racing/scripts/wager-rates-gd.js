'use strict';
// Ghost-wager win rates, `gd` harness mode (research/dailies-difficulty.md §7.12).
//
//   WAGER_HARNESS=<gd dir> node scripts/wager-rates.js <wid 1..6> <cal|held> [out.json]
//
// scripts/wager-rates.js dispatches here when the harness directory holds the
// 2026-10-04 daily-difficulty twin (`dd.js`, lane ghosts-dailies): the same
// measurement as the 2026-10-03 mode (per bud, K seeds per (bud, day), half
// SELECT / half EVAL; the trial-track wager on W1-W4) and the same output
// schema (scripts/wager-house-edge.py --merge), on THAT lane's populations,
// arms and days:
//   days   calibration 21000-21029, held-out 21100-21129
//   arms   CERT (every certified bud of the world), UNTR, OFF, BLANK, MEM (every
//          single-rung memorizer arm pooled), PART (held-out only: 3 per line,
//          the UNTR branch-in trained 16 + probe on rung 0 until it graduates
//          or 800 races, as the 2026-10-03 mode)
//   races  the daily wager settle race on the day's family draw: the bettor's
//          frozen clone at its chain car id ("WL.dwager", player, 1) as car 0
//          (eps 4) vs the ghost at 0x6D6C0000 + world (eps 3), DailyRaceLib;
//          the trial-track wager: the clone at ("WL.frozen", player) on the
//          world's on-chain trial track (demo/campaign-data.js) with the
//          world's trialMaxTicks.
// I0 here = the lane's own single-seed G (the h2h with salt = the bud's id),
// which must equal research/dailies-difficulty.md §7.9 for an unchanged ghost.
const path = require('path');
const fs = require('fs');

module.exports = function run(H, ROOT) {
  const D = require(path.join(H, 'dd.js')), L = D.L;
  const CD = require(path.join(ROOT, 'demo/campaign-data.js'));
  const wid = +process.argv[2], phase = process.argv[3];
  const out = process.argv[4] || path.join(ROOT, `cache/wager-rates-w${wid}-${phase}.json`);
  const GH = JSON.parse(fs.readFileSync(process.env.GHOSTS || path.join(ROOT, 'script/data/daily-ghosts.json')));
  const K = +(process.env.K || 32), KC = +(process.env.KC || 16);
  const KT = +(process.env.KT || 32), KTC = +(process.env.KTC || 16);
  const KP = +(process.env.KP || 8), KPC = +(process.env.KPC || 4);
  const NPART = +(process.env.NPART || 3);
  const CTL = process.env.CTL !== '0' && phase === 'held';
  const days = D.DAYS[phase];
  const t0 = Date.now();
  const log = (...a) => process.stderr.write(`[w${wid} ${phase} ${((Date.now() - t0) / 1000).toFixed(0)}s] ${a.join(' ')}\n`);

  const gsrc = GH['w' + wid];
  if (!gsrc) { log('no ghost for this world'); return; }
  const A = D.arms(wid, phase);
  const gid = D.GHOSTID(wid);
  const gseed = L.u32(L.kec([['str', 'DG'], ['u256', wid]]));
  L.freeBrain(gid); L.E.setBrainKind(gid, gsrc.kind, gseed); L.E.setNNBrainWeights(gid, gsrc.words.map(BigInt));

  const pick = (cls) => A.filter(a => (cls === 'MEM' ? a.cls.startsWith('MEM') : a.cls === cls));
  const arms = { CERT: pick('CERT'), UNTR: pick('UNTR'), OFF: pick('OFF'), BLANK: pick('BLANK'), PART: [], MEM: pick('MEM') };

  // I0: the lane's single-seed h2h (pick.js / §7.9)
  const i0 = {};
  for (const name of ['CERT', 'UNTR', 'OFF', 'BLANK']) {
    let b = 0, n = 0;
    for (const a of arms[name]) for (const d of days) { b += D.h2h(wid, d, a, gid); n++; }
    i0[name] = { G: n ? +(100 * b / n).toFixed(1) : null, n };
  }
  log('I0', JSON.stringify(i0));

  const Wd = D.worldObj(wid), W1 = L.WORLDS.get(1);
  if (CTL) {
    const lineage = wid === 1 ? 0 : L.lineageFrom(W1);
    const w1 = D.w1Rows(phase);
    let next = 1n << 221n;
    for (let line = 0; line < 3; line++) {
      for (const r of w1.filter(x => x.line === line).slice(0, NPART)) {
        const p = L.player(line, r.s);
        let parent;
        if (wid === 1) parent = L.starter(line, r.s);
        else { parent = next++; D.setBrain(parent, 2, r.w1); }
        const b = L.newBud(Wd, p, 6, parent, L.walkSeed(wid, line, r.s, 77), lineage);
        let spent = 0, grad = false;
        while (!grad && spent < 800) { L.train(b, 0, 16); spent += 16; grad = L.probe(b, 0).grad; }
        arms.PART.push({ cls: 'PART', tag: `W${wid}.PART.${L.LINES[line]}.${r.s}`, line, s: r.s, p, id: b.id, races: b.races, grad: grad ? 1 : 0 });
        L.freeBrain(parent);
        log('PART', arms.PART[arms.PART.length - 1].tag, 'races', b.races, 'grad', grad);
      }
    }
  }

  const salt = (a, s) => L.kec([['str', 'WR'], ['u256', a.id], ['u32', s]]);
  function daily(a, k) {
    const fz = D.DWAGER(a.p); L.copyBrain(a.id, fz);
    const h = k / 2;
    return days.map(d => {
      let sel = 0, ev = 0;
      for (let s = 0; s < k; s++) if (D.vsGhost(wid, d, fz, gid, salt(a, s))) { if (s < h) sel++; else ev++; }
      return [sel, ev];
    });
  }
  const RACING = wid <= 4;
  const WINFO = CD.worlds.find(x => x.id === wid);
  const chainTrack = (id) => { const t = CD.tracks[String(id)]; return L.track(t.w, t.h, Buffer.from(t.tiles, 'hex'), 'chain' + id); };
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
  const TMAX = WINFO ? WINFO.maxTicks : 0;
  const frozen = (p) => L.kec([['str', 'WL.frozen'], ['addr', p]]);
  function trialRace(id, t, seed, base) {
    const cfg = base
      ? { raceEps: [4, 3], seed: seed >>> 0, nnExtInputs: true, duelGame: 1, noLearnMask: 3 }
      : { raceEps: [4, 3], maxTicks: TMAX, nnExtInputs: true, seed: seed >>> 0, duelGame: 1, noLearnMask: 3 };
    const res = L.race([id, gid], t, L.C.applyMode(cfg, Wd.mode || {}));
    return base ? res.subjectRank === 0 : (res.subjectFinished && res.subjectRank === 0);
  }
  const tseed = (a, j, s) => L.u32(L.kec([['str', 'TW'], ['u32', wid], ['u256', a.id], ['u32', j], ['u32', s]]));
  function trial(a, kt, kp) {
    const fz = frozen(a.p); L.copyBrain(a.id, fz);
    let sel = 0, ev = 0, base = 0;
    for (let s = 0; s < kt; s++) if (trialRace(fz, TT, tseed(a, 0, s), false)) { if (s < kt / 2) sel++; else ev++; }
    for (let s = 0; s < kt / 2; s++) if (trialRace(fz, TT, tseed(a, 0, 1000 + s), true)) base++;
    const pool = POOL.map((t, j) => { let w = 0; for (let s = 0; s < kp; s++) if (trialRace(fz, t, tseed(a, j + 1, s), false)) w++; return w; });
    return { sel, ev, base, pool };
  }

  const res = { world: wid, phase, harness: 'gd', ghost: gsrc.source, ghostKind: gsrc.kind, days, K, KC, KT, KTC, KP, KPC, trialMaxTicks: TMAX, i0, i1, arms: {} };
  for (const [name, arm] of Object.entries(arms)) {
    const cert = name === 'CERT';
    res.arms[name] = arm.map(a => {
      const r = { tag: a.tag, line: a.line, s: a.s, daily: daily(a, cert ? K : KC) };
      if (a.races !== undefined) r.races = a.races;
      if (a.grad !== undefined) r.grad = a.grad;
      if (RACING) r.trial = trial(a, cert ? KT : KTC, cert ? KP : KPC);
      return r;
    });
    const tot = res.arms[name].reduce((acc, r) => { for (const [x, y] of r.daily) acc.w += x + y; acc.n += r.daily.length * (cert ? K : KC); return acc; }, { w: 0, n: 0 });
    log(name, 'buds', arm.length, 'daily p', (tot.w / Math.max(1, tot.n)).toFixed(3));
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, JSON.stringify(res));
  }
  log('done', out, 'races', L.stats().races);
};
