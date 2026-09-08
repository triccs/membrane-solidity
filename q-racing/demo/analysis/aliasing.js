'use strict';
/* Is there a CHEAP, on-chain-computable proxy for learnability?
   The car sees only its 4 neighbours. If two tiles share a state hash but need
   DIFFERENT optimal moves, no memoryless policy can get both right — that is
   exactly the aliasing that makes a maze unlearnable. Computable in O(cells).
   Question: does it predict whether brains actually converge? */
const E = require('./../engine.js');

function optimalDir(track, t) {
  // direction that most reduces BFS distance to the finish
  const DIRS = [[0,-1],[0,1],[-1,0],[1,0]];
  let best = -1, bd = t.dist;
  for (let i = 0; i < 4; i++) {
    const nx = t.x + DIRS[i][0], ny = t.y + DIRS[i][1];
    if (nx < 0 || ny < 0 || nx >= track.width || ny >= track.height) continue;
    const n = track.layout[ny][nx];
    if (n.p.wall) continue;
    if (n.dist < bd) { bd = n.dist; best = i; }
  }
  return best;
}

/// fraction of reachable tiles whose state hash demands conflicting moves
function aliasScore(track) {
  const byHash = new Map();
  let total = 0;
  for (const row of track.layout) for (const t of row) {
    if (t.p.wall || t.dist === Infinity || t.p.finish) continue;
    const d = optimalDir(track, t);
    if (d < 0) continue;
    const h = E.generateStateHash(track.layout, t.x, t.y, 1);
    if (!byHash.has(h)) byHash.set(h, new Set());
    byHash.get(h).add(d);
    total++;
  }
  let conflicted = 0;
  for (const row of track.layout) for (const t of row) {
    if (t.p.wall || t.dist === Infinity || t.p.finish) continue;
    const d = optimalDir(track, t);
    if (d < 0) continue;
    const h = E.generateStateHash(track.layout, t.x, t.y, 1);
    if (byHash.get(h).size > 1) conflicted++;
  }
  return total ? conflicted / total : 1;
}

function converges(track, n, races) {
  let ok = 0;
  for (let p = 0; p < n; p++) {
    const b = E.newBrain();
    for (let r = 0; r < races; r++) {
      const d = Math.floor(r*4/10), e = d>=75?15:90-d;
      E.simulateRace(track,[{id:1,brain:b}],{training:true,epsilon:e/100,intPct:e,enableDecay:true,seed:(500000+p*31337+r*137)>>>0});
    }
    let f=0;
    for (let r=0;r<10;r++){
      const res=E.simulateRace(track,[{id:1,brain:b}],{training:false,raceEpsilons:new Map([[1,0.03]]),seed:(5000+r*977)>>>0});
      if(res.cars[0].finished)f++;
    }
    if (f >= 9) ok++;
  }
  return ok / n;
}

const rows = [];
for (let seed = 1; rows.length < 24 && seed < 400; seed += 3) {
  let track;
  try {
    const grid = E.generateMaze(11, 11, seed, { braid: 0.85, goo: 3, boost: 2 });
    track = E.buildTrack(grid, 's'+seed, seed);
  } catch (e) { continue; }
  if (track.startingTiles.length < 4) continue;
  rows.push({ seed, alias: aliasScore(track), conv: converges(track, 6, 240) });
}
rows.sort((a,b) => a.alias - b.alias);
console.log('alias%  converged%   (24 random daily-shaped mazes, 6 brains each)');
for (const r of rows) {
  const bar = '#'.repeat(Math.round(r.conv * 20));
  console.log(String(Math.round(r.alias*100)).padStart(5) + '%' + String(Math.round(r.conv*100)).padStart(10) + '%  ' + bar);
}
const lo = rows.filter(r => r.alias <= 0.30), hi = rows.filter(r => r.alias > 0.30);
const avg = a => a.length ? (a.reduce((s,r)=>s+r.conv,0)/a.length*100).toFixed(0) : '—';
console.log(`\nalias <= 30%: ${lo.length} mazes, avg convergence ${avg(lo)}%`);
console.log(`alias >  30%: ${hi.length} mazes, avg convergence ${avg(hi)}%`);
