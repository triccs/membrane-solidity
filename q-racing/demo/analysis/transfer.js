'use strict';
/* THE test the user actually cares about: does learning ABSTRACT to new races?
   Pre-registered criterion: a brain trained on tiers 0-2 must beat a
   never-trained brain on a maze it has NEVER seen (zero-shot transfer). */
const E = require('./engine.js');
const CFG = [
  { k:'ROOKIE', c:9,  r:9,  s:1,   b:1.0,  g:1, bo:0 },
  { k:'STREET', c:11, r:9,  s:13,  b:1.0,  g:2, bo:1 },
  { k:'PRO',    c:11, r:11, s:211, b:0.95, g:2, bo:1 },
  { k:'ELITE',  c:13, r:11, s:232, b:0.95, g:3, bo:2 },  // held out
  { k:'LEGEND', c:13, r:13, s:1,   b:0.9,  g:4, bo:2 },  // held out
];
const T = CFG.map(x => E.buildTrack(E.generateMaze(x.c, x.r, x.s, {braid:x.b, goo:x.g, boost:x.bo}), x.k, 0));
function train(brain, track, n, base) {
  for (let r = 0; r < n; r++) {
    const d = Math.floor(r*4/10), p = d>=75?15:90-d;
    E.simulateRace(track, [{id:1, brain}], {training:true, epsilon:p/100, intPct:p, enableDecay:true, seed:(base+r*137)>>>0});
  }
}
function evalOn(brain, track, n) {
  let fin = 0, steps = 0;
  for (let r = 0; r < n; r++) {
    const res = E.simulateRace(track, [{id:1, brain}], {training:false, raceEpsilons:new Map([[1,0.03]]), seed:(5000+r*977)>>>0});
    if (res.cars[0].finished) { fin++; steps += res.cars[0].steps; }
  }
  return { rate: fin/n, steps: fin ? +(steps/fin).toFixed(1) : null };
}
function run(label, mode) {
  E.setStateMode(mode);
  let zsE = 0, zsL = 0, naive = 0, states = 0;
  const N = 10;
  for (let p = 0; p < N; p++) {
    const base = 500000 + p*31337;
    const vet = E.newBrain();
    train(vet, T[0], 160, base); train(vet, T[1], 240, base+7); train(vet, T[2], 320, base+13);
    states += vet.size;
    zsE += evalOn(vet, T[3], 10).rate;   // never seen
    zsL += evalOn(vet, T[4], 10).rate;   // never seen
    naive += evalOn(E.newBrain(), T[3], 10).rate;
  }
  console.log(`${label}`);
  console.log(`  brain size: ${(states/N).toFixed(0)} states`);
  console.log(`  ZERO-SHOT on unseen ELITE : ${(zsE/N*100).toFixed(0)}% finish   (untrained baseline ${(naive/N*100).toFixed(0)}%)`);
  console.log(`  ZERO-SHOT on unseen LEGEND: ${(zsL/N*100).toFixed(0)}% finish`);
}
run('neighbours only (shipped)      ', 'none');
run('neighbours + goal compass       ', 'goal');
run('neighbours + heading            ', 'heading');
run('neighbours + heading + compass  ', 'both');
