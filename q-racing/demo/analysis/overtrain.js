'use strict';
/* Can a player BRICK their pet by over-training? Take brains at the intended
   budget and keep going to 10x, checking whether racing ability degrades. */
const E = require('./../engine.js');
const T = E.buildTrack(E.generateMaze(9,9,1,{braid:1.0,goo:1,boost:0}), 'ROOKIE', 0);
function step(brain, r, base) {
  const d = Math.floor(r*4/10), p = d>=75?15:90-d;
  E.simulateRace(T, [{id:1,brain}], {training:true, epsilon:p/100, intPct:p, enableDecay:true, seed:(base+r*137)>>>0});
}
function rate(brain) {
  let f=0; for (let r=0;r<10;r++){
    const res=E.simulateRace(T,[{id:1,brain}],{training:false,raceEpsilons:new Map([[1,0.03]]),seed:(5000+r*977)>>>0});
    if(res.cars[0].finished)f++; } return f/10;
}
const CHECKS = [160, 320, 640, 1000, 1600];
const N = 14;
const acc = CHECKS.map(()=>0);
let broke = 0, wasGood = 0;
for (let p = 0; p < N; p++) {
  const base = 500000 + p*31337;
  const b = E.newBrain();
  let r = 0;
  const series = [];
  CHECKS.forEach((c, i) => {
    while (r < c) step(b, r++, base);
    const q = rate(b);
    acc[i] += q; series.push(q);
  });
  if (series[0] >= 0.9) { wasGood++; if (series[series.length-1] < 0.9) broke++; }
}
console.log('OVERTRAINING — rookie finish rate vs training races (avg of ' + N + ' brains):');
CHECKS.forEach((c,i) => console.log('  ' + String(c).padStart(4) + ' races: ' + Math.round(acc[i]/N*100) + '%'));
console.log('  brains healthy at 160 that DEGRADED by 1600: ' + broke + '/' + wasGood);
