'use strict';
/* START-POSITION DIVERSITY experiment.
   Today: starts cluster in a bottom-left pocket; entrant i gets starts[i % n]
   (player is ALWAYS slot 0). Questions:
   Q1 is there a slot bias today? (4 equal converged brains, win rate by slot)
   Q2 spread starts (different corners/edges): how unequal are the BFS
      distances candidate generators produce, and what slot bias follows?
   Q3 fairness fixes: (a) equidistant spread placement, (b) seeded slot
      shuffle per race — measure both. */
const E = require('./../engine.js');

function mkTrack(seed, spread) {
  const grid = E.generateMaze(11, 11, seed, { braid: 0.95, goo: 2, boost: 1 });
  if (spread) {
    // strip pocket starts, re-place at up to 4 distinct open corners/edges
    for (const row of grid) for (const t of row) if (t.start) { t.start = false; }
    const H = grid.length, W = grid[0].length;
    const spots = [[1,1],[W-2,1],[1,H-2],[W-2,H-2]];
    for (const [x,y] of spots) {
      // walk inward until an open non-special tile
      let px=x, py=y, guard=0;
      while (guard++ < 50 && (grid[py][px].wall || grid[py][px].finish || grid[py][px].sticky || grid[py][px].speed>1)) {
        px += px < W/2 ? 1 : -1;
        if (grid[py][px].wall && guard % 2) py += py < H/2 ? 1 : -1;
      }
      if (!grid[py][px].wall) grid[py][px].start = true;
    }
  }
  try { return E.buildTrack(grid, 's'+seed, seed); } catch (e) { return null; }
}
function train(track, n, base) {
  const b = E.newBrain();
  for (let r=0;r<n;r++){ const d=Math.floor(r*4/10), p=d>=75?15:90-d;
    E.simulateRace(track,[{id:1,brain:b}],{training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(base+r*137)>>>0}); }
  return b;
}
function slotBias(track, brains, races, shuffle) {
  // 4 EQUAL-quality brains; measure wins by SLOT (start position), not brain
  const wins = [0,0,0,0];
  let rs = 4242;
  const rnd = () => ((rs = (Math.imul(rs,1103515245)+12345)>>>0) / 4294967296);
  for (let r=0;r<races;r++){
    let order = [0,1,2,3];
    if (shuffle) for (let i=3;i>0;i--){ const j=Math.floor(rnd()*(i+1)); [order[i],order[j]]=[order[j],order[i]]; }
    const entrants = order.map((slotBrain,pos)=>({ id: 10+slotBrain, brain: brains[slotBrain] }));
    const eps = new Map(); entrants.forEach(e=>eps.set(e.id, 0.03));
    const res = E.simulateRace(track, entrants, { training:false, raceEpsilons:eps, seed:(9000+r*131)>>>0 });
    const winnerId = res.rankings[0];
    const pos = entrants.findIndex(e=>e.id===winnerId);   // which START SLOT won
    wins[pos]++;
  }
  return wins.map(w=>Math.round(w/races*100));
}

// candidate tracks
for (const seed of [211, 232, 13]) {
  const pocket = mkTrack(seed, false);
  const spread = mkTrack(seed, true);
  if (!pocket || !spread) { console.log('seed '+seed+': gen failed'); continue; }
  const pd = pocket.startingTiles.map(t=>t.dist);
  const sd = spread.startingTiles.map(t=>t.dist);
  // one shared set of equal brains (trained on the pocket variant — same maze walls)
  const brains = [0,1,2,3].map(i=>train(pocket, 320, 500000+i*31337));
  console.log(`seed ${seed}`);
  console.log(`  pocket start dists ${pd.join(',')} | win% by slot: ${slotBias(pocket, brains, 60, false).join('/')}`);
  console.log(`  spread start dists ${sd.join(',')} | win% by slot (fixed): ${slotBias(spread, brains, 60, false).join('/')}`);
  console.log(`  spread + per-race slot shuffle       : ${slotBias(spread, brains, 60, true).join('/')}`);
}
