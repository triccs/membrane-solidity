'use strict';
/* Do the consumables actually do their job?
   Tonic (30 BYTES): -3 player race-epsilon for one race.
   Tread (45 BYTES): cancels the weather for the player for one race.
   Pre-registered pass criteria:
     1. In bad weather (Wet 9% / Squall 15%) a consumable lifts win rate >= 8pts.
     2. In Calm they are near-useless (< 5pt lift) — situational, not mandatory.
     3. No loadout pushes win rate ABOVE the calm baseline — you can buy back
        your skill, never more than your skill. */
const E = require('./../engine.js');
const T = E.buildTrack(E.generateMaze(11,11,211,{braid:0.95,goo:2,boost:1}), 'PRO', 0);
function train(id, n, base) {
  const b = E.newBrain();
  for (let r=0;r<n;r++){ const d=Math.floor(r*4/10), p=d>=75?15:90-d;
    E.simulateRace(T,[{id,brain:b}],{training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(base+r*137)>>>0}); }
  return b;
}
const players = Array.from({length:6},(_,p)=>train(1,320,500000+p*31337));
const rivals = [0.6,1.0,1.4].map((m,s)=>train(0xA000+s,Math.round(320*m),7919+s*104729));

// mirrors PocketGP._epsWithConditions: happy mood base 3
function playerEps(weather, tonic, tread) {
  let w = tread ? 0 : weather;
  let eps = 3 + w;
  if (tonic) { const floor = Math.min(eps, 3); eps = Math.max(floor, eps - 3); }
  return Math.min(25, eps);
}
function winRate(weather, tonic, tread) {
  let wins=0, races=0;
  for (let p=0;p<players.length;p++) for (let r=0;r<10;r++) {
    const m = new Map([[1, playerEps(weather,tonic,tread)/100]]);
    rivals.forEach((_,j)=>m.set(0xA000+j, (3+weather)/100));   // rivals never get items
    const res = E.simulateRace(T,[{id:1,brain:players[p]}].concat(rivals.map((b,j)=>({id:0xA000+j,brain:b}))),
      {training:false, raceEpsilons:m, seed:(900000+p*997+r*131)>>>0});
    races++; if (res.rankings[0]===1) wins++;
  }
  return Math.round(wins/races*100);
}
const calmBase = winRate(0,false,false);
console.log('weather      none  tonic  tread  both   (player win %, 60 races/cell; calm baseline ' + calmBase + '%)');
for (const w of [0,4,9,15]) {
  const label = w===0?'Calm  0%':w===4?'Breezy4%':w===9?'Wet   9%':'Squall15%';
  console.log(label.padEnd(11)
    + String(winRate(w,false,false)).padStart(4)+'%'
    + String(winRate(w,true,false)).padStart(6)+'%'
    + String(winRate(w,false,true)).padStart(6)+'%'
    + String(winRate(w,true,true)).padStart(6)+'%');
}
