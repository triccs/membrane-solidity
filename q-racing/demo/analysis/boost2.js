'use strict';
/* How SHOULD boost information reach the learner?
   Visibility alone already failed. Test the full matrix, including making pads
   speed-4 (which the existing `speed > 3` rule already renders visible) and
   paying a reward for using one.
   Win condition: more pad use AND fewer steps AND convergence not worse. */
const E = require('./../engine.js');
const CFG = [
  { k:'PRO',    c:11, r:11, s:211, b:0.95, g:2, bo:1, budget:320 },
  { k:'ELITE',  c:13, r:11, s:232, b:0.95, g:3, bo:2, budget:400 },
  { k:'LEGEND', c:13, r:13, s:1,   b:0.9,  g:4, bo:2, budget:560 },
];
function build() { return CFG.map(x => E.buildTrack(E.generateMaze(x.c,x.r,x.s,{braid:x.b,goo:x.g,boost:x.bo}), x.k, 0)); }
function train(brain, track, n, base) {
  for (let r=0;r<n;r++){ const d=Math.floor(r*4/10), p=d>=75?15:90-d;
    E.simulateRace(track,[{id:1,brain}],{training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(base+r*137)>>>0}); }
}
function evaluate(brain, track) {
  let fin=0, steps=0, boost=0;
  for (let r=0;r<10;r++){
    const res=E.simulateRace(track,[{id:1,brain}],{training:false,raceEpsilons:new Map([[1,0.03]]),seed:(5000+r*977)>>>0});
    for (const snap of res.snapshots) if (track.layout[snap[0].y][snap[0].x].p.speed > 1) boost++;
    if (res.cars[0].finished){ fin++; steps += res.cars[0].steps; }
  }
  return { rate: fin/10, steps: fin?steps/fin:null, boost: boost/10 };
}
const VARIANTS = [
  { name: 'baseline (invisible, spd3, no reward)', vis:false, rew:0, spd:3 },
  { name: 'visible only        (spd3, >=)       ', vis:true,  rew:0, spd:3 },
  { name: 'speed-4 pads  (visible under `>3`)   ', vis:false, rew:0, spd:4 },
  { name: 'visible + reward +3                  ', vis:true,  rew:3, spd:3 },
  { name: 'reward +3 only (still invisible)     ', vis:false, rew:3, spd:3 },
  { name: 'speed-4 + reward +3                  ', vis:false, rew:3, spd:4 },
];
const N = 10;
for (const v of VARIANTS) {
  E.setBoostVisible(v.vis); E.setBoostReward(v.rew); E.setBoostSpeed(v.spd);
  const T = build();
  const cells = [];
  for (let t=0;t<CFG.length;t++) {
    let conv=0, ss=0, sn=0, bs=0;
    for (let p=0;p<N;p++) {
      const b=E.newBrain();
      train(b,T[t],CFG[t].budget,500000+p*31337);
      const e=evaluate(b,T[t]);
      if (e.rate>=0.9) conv++;
      if (e.steps){ ss+=e.steps; sn++; }
      bs+=e.boost;
    }
    cells.push(`${CFG[t].k[0]} ${String(Math.round(conv/N*100)).padStart(3)}%/${sn?(ss/sn).toFixed(1).padStart(4):' -- '}/${(bs/N).toFixed(2)}`);
  }
  console.log(v.name + ' | ' + cells.join('  '));
}
console.log('\nlegend: TIER conv%/avgSteps/boostTilesPerRace');
