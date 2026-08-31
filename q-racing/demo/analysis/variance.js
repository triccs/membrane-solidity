'use strict';
/* Boost failed because its VALUE lives outside the 4-tile window. So test
   variance that needs no learning at all: race-day conditions applied to
   everyone. Good variance = outcomes get less predictable, but the
   better-trained pet still usually wins (skill must survive). */
const E = require('./../engine.js');
E.setBoostVisible(false); E.setBoostReward(0); E.setBoostSpeed(3);
const T = E.buildTrack(E.generateMaze(11,11,211,{braid:0.95,goo:2,boost:1}), 'PRO', 0);
function train(brain, n, base) {
  for (let r=0;r<n;r++){ const d=Math.floor(r*4/10), p=d>=75?15:90-d;
    E.simulateRace(T,[{id:1,brain}],{training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(base+r*137)>>>0}); }
}
// a well-drilled pet vs a lightly-drilled one, under shared "weather"
const strong = []; const weak = [];
for (let p=0;p<6;p++){ const a=E.newBrain(); train(a,320,500000+p*31337); strong.push(a);
                       const b=E.newBrain(); train(b,80, 900000+p*31337); weak.push(b); }
const rivals = [0.6,1.0,1.4].map((m,s)=>{ const b=E.newBrain();
  for (let r=0;r<Math.round(320*m);r++){ const d=Math.floor(r*4/10), p=d>=75?15:90-d;
    E.simulateRace(T,[{id:0xA000+s,brain:b}],{training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(7919+s*104729+r*137)>>>0}); }
  return b; });

function field(brainSet, weatherPct) {
  let wins=0, races=0;
  for (let p=0;p<brainSet.length;p++) for (let r=0;r<12;r++) {
    const m = new Map([[1, weatherPct/100]]);
    rivals.forEach((_,j)=>m.set(0xA000+j, (3 + weatherPct)/100));  // weather hits everyone
    const res = E.simulateRace(T, [{id:1,brain:brainSet[p]}].concat(rivals.map((b,j)=>({id:0xA000+j,brain:b}))),
      {training:false, raceEpsilons:m, seed:(900000+p*997+r*131)>>>0});
    races++; if (res.rankings[0]===1) wins++;
  }
  return Math.round(wins/races*100);
}
console.log('weather   trained-pet win%   under-trained win%   skill gap');
for (const w of [0, 3, 6, 10, 15, 22]) {
  const s = field(strong, w), k = field(weak, w);
  const label = w === 0 ? 'calm  ' : w <= 6 ? 'breezy' : w <= 15 ? 'wet   ' : 'storm ';
  console.log(`${label} ${String(w).padStart(2)}%      ${String(s).padStart(3)}%              ${String(k).padStart(3)}%            ${String(s-k).padStart(3)} pts`);
}
