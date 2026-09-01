'use strict';
/* Search rival training budgets per tier to hit a rising difficulty curve.
   Player brains are trained ONCE per tier and reused across candidate rival
   configs, so the only thing varying is rival strength. */
const E = require('./engine.js');
const TIERS = [
  { key:'ROOKIE', cols:9,  rows:9,  seed:1,   braid:1.0,  goo:1, boost:0, budget:160, target:0.65 },
  { key:'STREET', cols:11, rows:9,  seed:64,  braid:1.0,  goo:2, boost:1, budget:240, target:0.55 },
  { key:'PRO',    cols:11, rows:11, seed:211, braid:0.95, goo:2, boost:1, budget:320, target:0.50 },
  { key:'ELITE',  cols:13, rows:11, seed:232, braid:0.95, goo:3, boost:2, budget:400, target:0.45 },
  { key:'LEGEND', cols:13, rows:13, seed:78,  braid:0.9,  goo:4, boost:2, budget:560, target:0.35 },
];
// candidate rival ladders (weakest→strongest slot) and their race sloppiness
const CANDIDATES = [
  { races:[3,6,10],       eps:10 }, { races:[5,10,18],      eps:8 },
  { races:[8,16,28],      eps:6 },  { races:[15,30,50],     eps:5 },
  { races:[20,40,60],     eps:4 },  { races:[40,80,140],    eps:4 },
  { races:[80,140,200],   eps:4 },  { races:[120,220,320],  eps:3 },
  { races:[160,300,400],  eps:3 },  { races:[240,420,560],  eps:3 },
  { races:[400,700,1000], eps:3 },  { races:[700,1100,1500],eps:2 },
];
function train(track, id, n, seedBase) {
  const b = E.newBrain();
  for (let r = 0; r < n; r++) {
    const drop = Math.floor(r*4/10), pct = drop>=75?15:90-drop;
    E.simulateRace(track, [{id, brain:b}], {training:true, epsilon:pct/100, intPct:pct, enableDecay:true, seed:(seedBase+r*137)>>>0});
  }
  return b;
}
const PLAYERS = 6, RACES = 10;
for (const t of TIERS) {
  const grid = E.generateMaze(t.cols, t.rows, t.seed, {braid:t.braid, goo:t.goo, boost:t.boost});
  const track = E.buildTrack(grid, t.key, 0);
  const playerBrains = Array.from({length:PLAYERS}, (_,p) => train(track, 1, t.budget, 500000 + p*31337));
  let best = null;
  for (const cand of CANDIDATES) {
    const rivals = cand.races.map((n,s) => train(track, 0xA000+s, n, 7919 + s*104729));
    let wins = 0, races = 0, rivalFin = 0, rivalTotal = 0;
    for (let p = 0; p < PLAYERS; p++) {
      for (let r = 0; r < RACES; r++) {
        const eps = new Map([[1,0.03],[0xA000,cand.eps/100],[0xA001,cand.eps/100],[0xA002,cand.eps/100]]);
        const res = E.simulateRace(track, [{id:1,brain:playerBrains[p]}].concat(rivals.map((b,j)=>({id:0xA000+j,brain:b}))),
          {training:false, raceEpsilons:eps, seed:(900000+p*997+r*131)>>>0});
        races++;
        if (res.rankings[0] === 1) wins++;
        for (const c of res.cars) if (c.id !== 1) { rivalTotal++; if (c.finished) rivalFin++; }
      }
    }
    const wr = wins/races, rf = rivalFin/rivalTotal;
    // prefer hitting the target win rate, but rivals must mostly FINISH (a field
    // of DNF rivals is a hollow win, not a race)
    const score = Math.abs(wr - t.target) + (rf < 0.6 ? (0.6 - rf) * 2 : 0);
    if (!best || score < best.score) best = {score, wr, rf, cand};
  }
  console.log(`${t.key.padEnd(7)} target ${Math.round(t.target*100)}% -> won ${String(Math.round(best.wr*100)).padStart(3)}%  rivalFinish ${String(Math.round(best.rf*100)).padStart(3)}%  races ${JSON.stringify(best.cand.races)} eps ${best.cand.eps}%`);
}
