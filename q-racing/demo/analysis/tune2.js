'use strict';
/* Training count is a cliff (solve-or-DNF). Instead: train rivals to COMPETENCE,
   then use race-epsilon (sloppiness) as the continuous difficulty dial. */
const E = require('./engine.js');
const TIERS = [
  { key:'ROOKIE', cols:9,  rows:9,  seed:1,   braid:1.0,  goo:1, boost:0, budget:160, target:0.65 },
  { key:'STREET', cols:11, rows:9,  seed:64,  braid:1.0,  goo:2, boost:1, budget:240, target:0.55 },
  { key:'PRO',    cols:11, rows:11, seed:211, braid:0.95, goo:2, boost:1, budget:320, target:0.50 },
  { key:'ELITE',  cols:13, rows:11, seed:232, braid:0.95, goo:3, boost:2, budget:400, target:0.45 },
  { key:'LEGEND', cols:13, rows:13, seed:78,  braid:0.9,  goo:4, boost:2, budget:560, target:0.35 },
];
function train(track, id, n, seedBase) {
  const b = E.newBrain();
  for (let r = 0; r < n; r++) {
    const drop = Math.floor(r*4/10), pct = drop>=75?15:90-drop;
    E.simulateRace(track, [{id, brain:b}], {training:true, epsilon:pct/100, intPct:pct, enableDecay:true, seed:(seedBase+r*137)>>>0});
  }
  return b;
}
function soloFinishRate(track, brain, id, eps) {
  let f = 0;
  for (let r = 0; r < 20; r++) {
    const m = new Map([[id, eps/100]]);
    const res = E.simulateRace(track, [{id, brain}], {training:false, raceEpsilons:m, seed:(31337+r*811)>>>0});
    if (res.cars[0].finished) f++;
  }
  return f/20;
}
const PLAYERS = 6, RACES = 10;
const RIVAL_BUDGETS = [200, 400, 800, 1600];
const EPS_GRID = [2,3,5,8,12,16,20,25,30,36,44];
for (const t of TIERS) {
  const grid = E.generateMaze(t.cols, t.rows, t.seed, {braid:t.braid, goo:t.goo, boost:t.boost});
  const track = E.buildTrack(grid, t.key, 0);
  const players = Array.from({length:PLAYERS}, (_,p) => train(track, 1, t.budget, 500000+p*31337));
  // pick the smallest rival budget whose 3 brains all solve the track cleanly
  let chosen = null;
  for (const nb of RIVAL_BUDGETS) {
    const rv = [0,1,2].map(s => train(track, 0xA000+s, nb, 7919+s*104729));
    const fr = rv.map(b => soloFinishRate(track, b, 0xA000, 3));
    if (fr.every(x => x >= 0.95)) { chosen = {nb, rv, fr}; break; }
    chosen = {nb, rv, fr};
  }
  let best = null;
  for (const eps of EPS_GRID) {
    let wins=0, races=0, rf=0, rt=0;
    for (let p=0;p<PLAYERS;p++) for (let r=0;r<RACES;r++) {
      const m = new Map([[1,0.03]]); chosen.rv.forEach((_,j)=>m.set(0xA000+j, eps/100));
      const res = E.simulateRace(track, [{id:1,brain:players[p]}].concat(chosen.rv.map((b,j)=>({id:0xA000+j,brain:b}))),
        {training:false, raceEpsilons:m, seed:(900000+p*997+r*131)>>>0});
      races++; if (res.rankings[0]===1) wins++;
      for (const c of res.cars) if (c.id!==1) { rt++; if (c.finished) rf++; }
    }
    const wr=wins/races, rfr=rf/rt;
    const score = Math.abs(wr-t.target) + (rfr<0.7 ? (0.7-rfr)*1.5 : 0);
    if (!best || score<best.score) best={score,wr,rfr,eps};
  }
  console.log(`${t.key.padEnd(7)} rivalTrain ${String(chosen.nb).padStart(4)} (solo finish ${chosen.fr.map(x=>Math.round(x*100)).join('/')}%) | eps ${String(best.eps).padStart(2)}% -> win ${String(Math.round(best.wr*100)).padStart(3)}% (target ${Math.round(t.target*100)}%)  rivalFinish ${Math.round(best.rfr*100)}%`);
}
