'use strict';
/* Fix candidates for start fairness, measured by BRAIN win rate (each of 4
   equal brains should win ~25%):
   A. ring spawn: 4 starts at IDENTICAL BFS distance, spread apart + fixed slots
   B. ring spawn + per-race seeded slot shuffle
   C. solo time-trial (everyone races the SAME start alone; fewest steps wins,
      seeded tie-break) — the zero-interference comparator                     */
const E = require('./../engine.js');

function ringTrack(seed) {
  const grid = E.generateMaze(11, 11, seed, { braid: 0.95, goo: 2, boost: 1 });
  // need BFS dists first: keep the generator's own starts for the throwaway build
  const t0 = E.buildTrack(grid.map(r=>r.map(c=>({...c}))), 'tmp', seed);
  for (const row of grid) for (const c of row) c.start = false;
  // collect candidate tiles at the modal "far" distance band
  const byDist = new Map();
  for (const row of t0.layout) for (const c of row) {
    if (c.p.wall || c.p.finish || c.p.sticky || c.p.speed > 1 || c.dist === Infinity) continue;
    (byDist.get(c.dist) || byDist.set(c.dist, []).get(c.dist)).push(c);
  }
  // deepest band that has >= 4 spread-able tiles
  const bands = [...byDist.entries()].filter(([d, v]) => v.length >= 4).sort((a, b) => b[0] - a[0]);
  if (!bands.length) return null;
  const [d, tiles] = bands[0];
  // greedy max-spread pick of 4
  const picked = [tiles[0]];
  while (picked.length < 4) {
    let best = null, bestScore = -1;
    for (const c of tiles) {
      if (picked.includes(c)) continue;
      const score = Math.min(...picked.map(p => Math.abs(p.x - c.x) + Math.abs(p.y - c.y)));
      if (score > bestScore) { bestScore = score; best = c; }
    }
    picked.push(best);
  }
  for (const c of picked) grid[c.y][c.x].start = true;
  try { const t = E.buildTrack(grid, 'ring' + seed, seed); return { t, d }; } catch (e) { return null; }
}
function train(track, n, base) {
  const b = E.newBrain();
  for (let r=0;r<n;r++){ const dd=Math.floor(r*4/10), p=dd>=75?15:90-dd;
    E.simulateRace(track,[{id:1,brain:b}],{training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(base+r*137)>>>0}); }
  return b;
}
function brainWins(track, brains, races, shuffle) {
  const wins = [0,0,0,0];
  let rs = 4242; const rnd = () => ((rs=(Math.imul(rs,1103515245)+12345)>>>0)/4294967296);
  for (let r=0;r<races;r++){
    let order=[0,1,2,3];
    if (shuffle) for (let i=3;i>0;i--){ const j=Math.floor(rnd()*(i+1)); [order[i],order[j]]=[order[j],order[i]]; }
    const entrants = order.map(bi=>({ id: 10+bi, brain: brains[bi] }));
    const eps = new Map(); entrants.forEach(e=>eps.set(e.id,0.03));
    const res = E.simulateRace(track, entrants, { training:false, raceEpsilons:eps, seed:(9000+r*131)>>>0 });
    wins[res.rankings[0]-10]++;
  }
  return wins.map(w=>Math.round(w/races*100));
}
function timeTrial(track, brains, races) {
  const wins=[0,0,0,0];
  let rs=777; const rnd=()=>((rs=(Math.imul(rs,1103515245)+12345)>>>0)/4294967296);
  for (let r=0;r<races;r++){
    const steps = brains.map((b,i)=>{
      const res=E.simulateRace(track,[{id:10+i,brain:b}],{training:false,raceEpsilons:new Map([[10+i,0.03]]),seed:(9000+r*131)>>>0});
      return res.cars[0].finished ? res.cars[0].steps : 999;
    });
    const m=Math.min(...steps);
    const tied=steps.map((s,i)=>[s,i]).filter(([s])=>s===m).map(([,i])=>i);
    wins[tied[Math.floor(rnd()*tied.length)]]++;
  }
  return wins.map(w=>Math.round(w/races*100));
}

for (const seed of [211, 13]) {
  const rt = ringTrack(seed);
  if (!rt) { console.log('seed '+seed+': ring gen failed'); continue; }
  const dists = rt.t.startingTiles.map(x=>x.dist);
  const brains = [0,1,2,3].map(i=>train(rt.t, 320, 500000+i*31337));
  const conv = brains.map(b=>{ let f=0; for(let r=0;r<4;r++){const res=E.simulateRace(rt.t,[{id:1,brain:b}],{training:false,raceEpsilons:new Map([[1,0.03]]),seed:5000+r*977}); if(res.cars[0].finished)f++;} return f; });
  console.log(`seed ${seed} ring starts dist ${dists.join(',')} | brains conv ${conv.join('/')}4`);
  console.log(`  A ring, fixed slots : brain win% ${brainWins(rt.t, brains, 60, false).join('/')}`);
  console.log(`  B ring + shuffle    : brain win% ${brainWins(rt.t, brains, 60, true).join('/')}`);
  console.log(`  C solo time-trial   : brain win% ${timeTrial(rt.t, brains, 30).join('/')}`);
}
