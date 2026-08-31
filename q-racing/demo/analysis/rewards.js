'use strict';
/* Does a principled reward beat the ported Rust one?
   'compass' = goal direction used as a POTENTIAL (policy-invariant shaping),
   which is where the goal signal actually pays off. */
const E = require('./../engine.js');
const CFG = [
  { k:'ROOKIE', c:9,  r:9,  s:1,   b:1.0,  g:1, bo:0, budget:160 },
  { k:'STREET', c:11, r:9,  s:13,  b:1.0,  g:2, bo:1, budget:240 },
  { k:'LEGEND', c:13, r:13, s:1,   b:0.9,  g:4, bo:2, budget:560 },
];
const T = CFG.map(x => E.buildTrack(E.generateMaze(x.c,x.r,x.s,{braid:x.b,goo:x.g,boost:x.bo}), x.k, 0));
function train(brain, track, n, base) {
  for (let r=0;r<n;r++){ const d=Math.floor(r*4/10), p=d>=75?15:90-d;
    E.simulateRace(track,[{id:1,brain}],{training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(base+r*137)>>>0}); }
}
function score(brain, track) {
  let f=0, st=0;
  for (let r=0;r<10;r++){
    const res=E.simulateRace(track,[{id:1,brain}],{training:false,raceEpsilons:new Map([[1,0.03]]),seed:(5000+r*977)>>>0});
    if(res.cars[0].finished){f++; st+=res.cars[0].steps;} }
  return { rate:f/10, steps: f?st/f:null };
}
const N = 14;
const VARIANTS = [
  ['rust',      'rust',      1.0],
  ['potential', 'potential', 1.0],   // gamma=1 shaping (correct form)
  ['compass',   'compass',   1.0],
];
for (const [label, mode, g] of VARIANTS) {
  E.setRewardMode(mode); E.setShapeGamma(g);
  const out = [];
  for (let t = 0; t < CFG.length; t++) {
    let conv = 0, stepsum = 0, n = 0;
    for (let p = 0; p < N; p++) {
      const b = E.newBrain();
      train(b, T[t], CFG[t].budget, 500000 + p*31337);
      const s = score(b, T[t]);
      if (s.rate >= 0.9) conv++;
      if (s.steps) { stepsum += s.steps; n++; }
    }
    out.push(`${CFG[t].k} ${String(Math.round(conv/N*100)).padStart(3)}% conv, ${n?(stepsum/n).toFixed(1):'—'} steps`);
  }
  console.log(label.padEnd(10) + ' | ' + out.join('  |  '));
}
