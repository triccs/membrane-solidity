'use strict';
/* Where does a tier's training budget actually need to be?
   The budgets (160/240/320/400/560) were INPUTS to the track search, never
   measured. Train one brain incrementally and checkpoint convergence at each
   budget, so the curve is directly comparable across tiers. */
const E = require('./../engine.js');
const CFG = [
  { k:'ROOKIE', c:9,  r:9,  s:1,   b:1.0,  g:1, bo:0, shipped:160 },
  { k:'STREET', c:11, r:9,  s:13,  b:1.0,  g:2, bo:1, shipped:240 },
  { k:'PRO',    c:11, r:11, s:211, b:0.95, g:2, bo:1, shipped:320 },
  { k:'ELITE',  c:13, r:11, s:232, b:0.95, g:3, bo:2, shipped:400 },
  { k:'LEGEND', c:13, r:13, s:1,   b:0.9,  g:4, bo:2, shipped:560 },
];
const T = CFG.map(x => E.buildTrack(E.generateMaze(x.c,x.r,x.s,{braid:x.b,goo:x.g,boost:x.bo}), x.k, 0));
const CHECKS = [20, 40, 60, 80, 120, 160, 240, 320, 400, 560];
const N = 12;
function step(brain, track, r, base) {
  const d = Math.floor(r*4/10), p = d>=75?15:90-d;
  E.simulateRace(track, [{id:1,brain}], {training:true, epsilon:p/100, intPct:p, enableDecay:true, seed:(base+r*137)>>>0});
}
function solves(brain, track) {
  let f=0; for (let r=0;r<10;r++){
    const res=E.simulateRace(track,[{id:1,brain}],{training:false,raceEpsilons:new Map([[1,0.03]]),seed:(5000+r*977)>>>0});
    if(res.cars[0].finished)f++; } return f>=9;
}
console.log('convergence (of ' + N + ' brains) vs training races — shipped budget marked *');
console.log('tier      ' + CHECKS.map(c=>String(c).padStart(5)).join(''));
for (let t = 0; t < CFG.length; t++) {
  const acc = CHECKS.map(()=>0);
  for (let p = 0; p < N; p++) {
    const b = E.newBrain();
    let r = 0;
    CHECKS.forEach((c, i) => { while (r < c) step(b, T[t], r++, 500000 + p*31337); if (solves(b, T[t])) acc[i]++; });
  }
  const row = CHECKS.map((c, i) => {
    const pct = Math.round(acc[i]/N*100);
    return (String(pct) + (c === CFG[t].shipped ? '*' : '') + '%').padStart(5);
  }).join('');
  console.log(CFG[t].k.padEnd(9) + row);
}
