'use strict';
/* The campaign is too easy: a lightly-trained brain reaches Elite. Difficulty
   must live in the RACES. Rival sharpness (race epsilon) is the dial — find a
   ramp where each tier demands a brain actually trained for it. */
const E = require('./../engine.js');
const CFG = [
  { k:'ROOKIE', c:9,  r:9,  s:1,   b:1.0,  g:1, bo:0, budget:160 },
  { k:'STREET', c:11, r:9,  s:13,  b:1.0,  g:2, bo:1, budget:240 },
  { k:'PRO',    c:11, r:11, s:211, b:0.95, g:2, bo:1, budget:320 },
  { k:'ELITE',  c:13, r:11, s:232, b:0.95, g:3, bo:2, budget:400 },
  { k:'LEGEND', c:13, r:13, s:1,   b:0.9,  g:4, bo:2, budget:560 },
];
const T = CFG.map(x => E.buildTrack(E.generateMaze(x.c,x.r,x.s,{braid:x.b,goo:x.g,boost:x.bo}), x.k, 0));
function train(brain, track, n, base) {
  for (let r=0;r<n;r++){ const d=Math.floor(r*4/10), p=d>=75?15:90-d;
    E.simulateRace(track,[{id:1,brain}],{training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(base+r*137)>>>0}); }
}
// "undertrained tourist": only ever practised Rookie, then walks into tier T
function winRate(tierIdx, rivalEps, trainedFor) {
  const rb = [0.6,1.0,1.4].map(m=>Math.round(CFG[tierIdx].budget*m));
  const rivals = rb.map((n,s)=>{ const b=E.newBrain(); train(b,T[tierIdx],n,7919+s*104729); return b; });
  let wins=0, races=0;
  for (let p=0;p<6;p++){
    const brain = E.newBrain();
    if (trainedFor === 'tier') train(brain, T[tierIdx], CFG[tierIdx].budget, 500000+p*31337);
    else train(brain, T[0], 160, 500000+p*31337);   // rookie-only tourist
    for (let r=0;r<8;r++){
      const m=new Map([[1,0.03]]); rivals.forEach((_,j)=>m.set(0xA000+j, rivalEps/100));
      const res=E.simulateRace(T[tierIdx],[{id:1,brain}].concat(rivals.map((b,j)=>({id:0xA000+j,brain:b}))),
        {training:false,raceEpsilons:m,seed:(900000+p*997+r*131)>>>0});
      races++; if(res.rankings[0]===1) wins++;
    }
  }
  return Math.round(wins/races*100);
}
const CURRENT = [24,17,2,5,24];
const RAMP    = [24,6,3,3,2];
console.log('tier      rivalEps  trained-for-tier   rookie-only tourist');
for (let t=0;t<5;t++) {
  const cur = `cur ${String(CURRENT[t]).padStart(2)}%: ${String(winRate(t,CURRENT[t],'tier')).padStart(3)}% / ${String(winRate(t,CURRENT[t],'tourist')).padStart(3)}%`;
  const rmp = `ramp ${String(RAMP[t]).padStart(2)}%: ${String(winRate(t,RAMP[t],'tier')).padStart(3)}% / ${String(winRate(t,RAMP[t],'tourist')).padStart(3)}%`;
  console.log(CFG[t].k.padEnd(9) + '  ' + cur + '   |   ' + rmp);
}
