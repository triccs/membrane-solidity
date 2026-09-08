'use strict';
/* The earlier verdict may be an artifact: on the fixed tier maps the boost pads
   mostly sit OFF the racing line (Pro used them 0.00 times per race in every
   variant). Player-built and daily maps will place them deliberately.
   So: build BOOST-RICH maps — pads on the optimal path at the head of straight
   runs — and re-ask whether visibility helps THERE. */
const E = require('./../engine.js');
const DIRS = [[0,-1],[0,1],[-1,0],[1,0]];

function optimalPath(track) {
  // walk downhill in BFS distance from the best start tile
  let cur = track.startingTiles.reduce((a, b) => (a.dist <= b.dist ? a : b));
  const path = [cur];
  const guard = track.width * track.height;
  for (let i = 0; i < guard && cur.dist > 0; i++) {
    let best = null;
    for (const [dx, dy] of DIRS) {
      const nx = cur.x + dx, ny = cur.y + dy;
      if (nx < 0 || ny < 0 || nx >= track.width || ny >= track.height) continue;
      const n = track.layout[ny][nx];
      if (n.p.wall) continue;
      if (!best || n.dist < best.dist) best = n;
    }
    if (!best || best.dist >= cur.dist) break;
    cur = best; path.push(cur);
  }
  return path;
}

/// place pads on the path wherever it runs straight for >= 3 tiles
function boostRich(grid, track, count) {
  const path = optimalPath(track);
  let placed = 0;
  for (let i = 1; i + 3 < path.length && placed < count; i++) {
    const dx = path[i + 1].x - path[i].x, dy = path[i + 1].y - path[i].y;
    let straight = true;
    for (let k = 1; k <= 2; k++) {
      if (path[i + k + 1].x - path[i + k].x !== dx || path[i + k + 1].y - path[i + k].y !== dy) { straight = false; break; }
    }
    const t = path[i];
    if (!straight || t.p.start || t.p.finish || t.p.sticky || t.p.speed > 1) continue;
    grid[t.y][t.x] = E.Tile.boost(3);
    placed++;
    i += 3;
  }
  return placed;
}

function train(brain, track, n, base) {
  for (let r = 0; r < n; r++) { const d = Math.floor(r*4/10), p = d>=75?15:90-d;
    E.simulateRace(track, [{id:1,brain}], {training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(base+r*137)>>>0}); }
}
function evaluate(brain, track) {
  let fin=0, steps=0, boost=0;
  for (let r=0;r<10;r++){
    const res=E.simulateRace(track,[{id:1,brain}],{training:false,raceEpsilons:new Map([[1,0.03]]),seed:(5000+r*977)>>>0});
    for (const s of res.snapshots) if (track.layout[s[0].y][s[0].x].p.speed > 1) boost++;
    if (res.cars[0].finished){ fin++; steps+=res.cars[0].steps; }
  }
  return { rate:fin/10, steps: fin?steps/fin:null, boost: boost/10 };
}

// build boost-RICH maps: pads deliberately on the racing line
const MAPS = [[11,11,211,0.95,2],[13,11,232,0.95,3],[13,13,1,0.9,4],[11,9,13,1.0,2]];
const tracks = [];
for (const [w,h,seed,braid,goo] of MAPS) {
  const grid = E.generateMaze(w,h,seed,{braid,goo,boost:0});
  let t = E.buildTrack(grid, 'm'+seed, seed);
  const n = boostRich(grid, t, 3);
  t = E.buildTrack(grid, 'm'+seed, seed);   // recompute after placing pads
  tracks.push({ t, pads: n });
}
console.log('pads placed on the racing line:', tracks.map(x=>x.pads).join(', '));
console.log('\n                       ' + tracks.map((_,i)=>('map'+(i+1)).padEnd(22)).join(''));
const N = 10;
for (const visible of [false, true]) {
  E.setBoostVisible(visible); E.setBoostReward(0); E.setBoostSpeed(3);
  const cells = [];
  for (const { t } of tracks) {
    let conv=0, ss=0, sn=0, bs=0;
    for (let p=0;p<N;p++){
      const b=E.newBrain(); train(b,t,400,500000+p*31337);
      const e=evaluate(b,t);
      if(e.rate>=0.9)conv++; if(e.steps){ss+=e.steps;sn++;} bs+=e.boost;
    }
    cells.push(`${String(Math.round(conv/N*100)).padStart(3)}% ${sn?(ss/sn).toFixed(1).padStart(5):'  -- '} b${(bs/N).toFixed(2)}`.padEnd(22));
  }
  console.log((visible?'VISIBLE   ':'invisible ').padEnd(23) + cells.join(''));
}
console.log('\nlegend: conv% avgSteps bBoostTilesPerRace');
