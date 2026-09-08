'use strict';
/* Re-search a tier's maze seed under the D7 reward with a STRICT bar:
   >=7/8 independent brains must solve the track at the tier's budget. */
const E = require('./engine.js');
const [cols, rows, budget, braid, goo, boost, tag] = process.argv.slice(2);
const C = +cols, R = +rows, B = +budget, BR = +braid, G = +goo, BO = +boost;
function train(track, n, seedBase) {
  const b = E.newBrain();
  for (let r = 0; r < n; r++) {
    const drop = Math.floor(r*4/10), pct = drop>=75?15:90-drop;
    E.simulateRace(track, [{id:1,brain:b}], {training:true, epsilon:pct/100, intPct:pct, enableDecay:true, seed:(seedBase+r*137)>>>0});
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
const found = [];
for (let seed = 1; seed < 600 && found.length < 2; seed += 3) {
  let track;
  try {
    const grid = E.generateMaze(C, R, seed, {braid:BR, goo:G, boost:BO});
    track = E.buildTrack(grid, tag, seed);
  } catch (e) { continue; }
  if (track.startingTiles.length < 4) continue;
  let ok = 0;
  for (let p = 0; p < 8; p++) { if (solves(track, train(track, B, 500000+p*31337))) ok++; if (ok + (8-p-1) < 7) break; }
  if (ok >= 7) { found.push({seed, ok, par: track.fastestTickTime}); console.log(tag, 'GOOD', JSON.stringify(found[found.length-1])); }
}
if (!found.length) console.log(tag, 'NONE');
