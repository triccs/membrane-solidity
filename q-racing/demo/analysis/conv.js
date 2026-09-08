'use strict';
/* Root diagnostic: what fraction of independent brains actually SOLVE each
   track at a given training budget? Player win rate is capped by this. */
const E = require('./engine.js');
const TIERS = [
  { key:'ROOKIE', cols:9,  rows:9,  seed:1,   braid:1.0,  goo:1, boost:0 },
  { key:'STREET', cols:11, rows:9,  seed:64,  braid:1.0,  goo:2, boost:1 },
  { key:'PRO',    cols:11, rows:11, seed:211, braid:0.95, goo:2, boost:1 },
  { key:'ELITE',  cols:13, rows:11, seed:232, braid:0.95, goo:3, boost:2 },
  { key:'LEGEND', cols:13, rows:13, seed:78,  braid:0.9,  goo:4, boost:2 },
];
function train(track, n, seedBase) {
  const b = E.newBrain();
  for (let r = 0; r < n; r++) {
    const drop = Math.floor(r*4/10), pct = drop>=75?15:90-drop;
    E.simulateRace(track, [{id:1, brain:b}], {training:true, epsilon:pct/100, intPct:pct, enableDecay:true, seed:(seedBase+r*137)>>>0});
  }
  return b;
}
function solves(track, brain) {
  let f = 0;
  for (let r = 0; r < 10; r++) {
    const res = E.simulateRace(track, [{id:1,brain}], {training:false, raceEpsilons:new Map([[1,0.03]]), seed:(5000+r*977)>>>0});
    if (res.cars[0].finished) f++;
  }
  return f >= 9;
}
const N = 12;
for (const t of TIERS) {
  const grid = E.generateMaze(t.cols, t.rows, t.seed, {braid:t.braid, goo:t.goo, boost:t.boost});
  const track = E.buildTrack(grid, t.key, 0);
  const row = [];
  for (const budget of [160, 320, 640, 1200]) {
    let ok = 0;
    for (let p = 0; p < N; p++) if (solves(track, train(track, budget, 500000+p*31337))) ok++;
    row.push(`${budget}:${Math.round(ok/N*100)}%`);
  }
  console.log(`${t.key.padEnd(7)} par ${String(track.fastestTickTime).padStart(2)} | convergence  ${row.join('  ')}`);
}
