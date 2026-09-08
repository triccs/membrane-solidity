'use strict';
/* The measured failure was: veteran + 400 Elite races = 0/8 on Elite, yet
   zero-shot (no Elite training) it transfers 35%. That is catastrophic
   forgetting from SEQUENTIAL training, not a representation problem.
   Standard remedy: interleave practice across all unlocked tracks. */
const E = require('./engine.js');
E.setStateMode('none');
const CFG = [
  { k:'ROOKIE', c:9,  r:9,  s:1,   b:1.0,  g:1, bo:0 },
  { k:'STREET', c:11, r:9,  s:13,  b:1.0,  g:2, bo:1 },
  { k:'PRO',    c:11, r:11, s:211, b:0.95, g:2, bo:1 },
  { k:'ELITE',  c:13, r:11, s:232, b:0.95, g:3, bo:2 },
];
const T = CFG.map(x => E.buildTrack(E.generateMaze(x.c,x.r,x.s,{braid:x.b,goo:x.g,boost:x.bo}), x.k, 0));
function one(brain, track, r, base) {
  const d = Math.floor(r*4/10), p = d>=75?15:90-d;
  E.simulateRace(track, [{id:1,brain}], {training:true, epsilon:p/100, intPct:p, enableDecay:true, seed:(base+r*137)>>>0});
}
function evalOn(brain, track, n) {
  let f=0; for (let r=0;r<n;r++){
    const res=E.simulateRace(track,[{id:1,brain}],{training:false,raceEpsilons:new Map([[1,0.03]]),seed:(5000+r*977)>>>0});
    if(res.cars[0].finished)f++; } return f/n;
}
const BUDGET = [160,240,320,400];
const N = 10;
let seq = [0,0,0,0], inter = [0,0,0,0];
for (let p = 0; p < N; p++) {
  const base = 500000 + p*31337;
  // A: sequential — finish one tier's budget, then the next (what the game does)
  const a = E.newBrain();
  let r = 0;
  for (let t = 0; t < 4; t++) for (let i = 0; i < BUDGET[t]; i++) one(a, T[t], r++, base);
  // B: interleaved — same TOTAL races, but each session samples an unlocked tier
  const b = E.newBrain();
  r = 0;
  for (let t = 0; t < 4; t++) {
    const total = BUDGET[t];
    for (let i = 0; i < total; i++) { const pick = (i + t) % (t + 1); one(b, T[pick], r++, base); }
  }
  for (let t = 0; t < 4; t++) { seq[t] += evalOn(a, T[t], 10); inter[t] += evalOn(b, T[t], 10); }
}
console.log('finish rate per tier after the FULL ladder (same total training races):');
console.log('  tier        :  ' + CFG.map(c=>c.k.padEnd(7)).join(''));
console.log('  sequential  :  ' + seq.map(x=>String(Math.round(x/N*100)+'%').padEnd(7)).join(''));
console.log('  interleaved :  ' + inter.map(x=>String(Math.round(x/N*100)+'%').padEnd(7)).join(''));
const avgS = seq.reduce((a,b)=>a+b)/4/N, avgI = inter.reduce((a,b)=>a+b)/4/N;
console.log(`  average     :  sequential ${Math.round(avgS*100)}%   interleaved ${Math.round(avgI*100)}%`);
