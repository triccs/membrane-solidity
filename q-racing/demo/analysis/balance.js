'use strict';
/* Measure: at each tier's intended training budget, how often does the player
   win, and what step counts do player vs rivals actually post? */
const E = require('./engine.js');
const TIERS = [
  { key:'ROOKIE', cols:9,  rows:9,  seed:1,   braid:1.0,  goo:1, boost:0, budget:160, rivalRaces:[20,40,60],    rivalEps:0.04 },
  { key:'STREET', cols:11, rows:9,  seed:64,  braid:1.0,  goo:2, boost:1, budget:240, rivalRaces:[80,140,200],  rivalEps:0.04 },
  { key:'PRO',    cols:11, rows:11, seed:211, braid:0.95, goo:2, boost:1, budget:320, rivalRaces:[120,220,320], rivalEps:0.03 },
  { key:'ELITE',  cols:13, rows:11, seed:232, braid:0.95, goo:3, boost:2, budget:400, rivalRaces:[160,300,400], rivalEps:0.03 },
  { key:'LEGEND', cols:13, rows:13, seed:78,  braid:0.9,  goo:4, boost:2, budget:560, rivalRaces:[240,420,560], rivalEps:0.03 },
];
function train(track, id, n, seedBase) {
  const b = E.newBrain();
  for (let r = 0; r < n; r++) {
    const drop = Math.floor(r * 4 / 10), pct = drop >= 75 ? 15 : 90 - drop;
    E.simulateRace(track, [{ id, brain: b }], { training:true, epsilon:pct/100, intPct:pct, enableDecay:true, seed:(seedBase + r*137)>>>0 });
  }
  return b;
}
for (const t of TIERS) {
  const grid = E.generateMaze(t.cols, t.rows, t.seed, { braid:t.braid, goo:t.goo, boost:t.boost });
  const track = E.buildTrack(grid, t.key, 0);
  const rivals = t.rivalRaces.map((n, s) => train(track, 0xA000+s, n, 7919 + s*104729));
  // 6 independent player brains at the intended budget
  let wins = 0, races = 0, pSteps = [], rSteps = [];
  for (let p = 0; p < 6; p++) {
    const pb = train(track, 1, t.budget, 500000 + p * 31337);
    for (let r = 0; r < 10; r++) {
      const eps = new Map([[1, 0.03], [0xA000,t.rivalEps], [0xA001,t.rivalEps], [0xA002,t.rivalEps]]);
      const res = E.simulateRace(track, [{id:1,brain:pb}].concat(rivals.map((b,j)=>({id:0xA000+j,brain:b}))),
        { training:false, raceEpsilons:eps, seed:(900000 + p*997 + r*131)>>>0 });
      races++;
      if (res.rankings[0] === 1) wins++;
      const me = res.cars.find(c=>c.id===1);
      if (me.finished) pSteps.push(me.steps);
      for (const c of res.cars) if (c.id !== 1 && c.finished) rSteps.push(c.steps);
    }
  }
  const med = a => a.length ? a.sort((x,y)=>x-y)[Math.floor(a.length/2)] : null;
  console.log(`${t.key.padEnd(7)} par ${String(track.fastestTickTime).padStart(2)} | player win ${String(Math.round(wins/races*100)).padStart(3)}% | median steps  player ${med(pSteps)}  rival ${med(rSteps)}`);
}
