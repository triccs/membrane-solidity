'use strict';
const E = require('./engine.js');
const TIERS = [
  { key:'ROOKIE', cols:9,  rows:9,  seed:1,   braid:1.0,  goo:1, boost:0, budget:160, target:0.65 },
  { key:'STREET', cols:11, rows:9,  seed:13,  braid:1.0,  goo:2, boost:1, budget:240, target:0.55 },
  { key:'PRO',    cols:11, rows:11, seed:211, braid:0.95, goo:2, boost:1, budget:320, target:0.50 },
  { key:'ELITE',  cols:13, rows:11, seed:232, braid:0.95, goo:3, boost:2, budget:400, target:0.45 },
  { key:'LEGEND', cols:13, rows:13, seed:1,   braid:0.9,  goo:4, boost:2, budget:560, target:0.35 },
];
function train(track,id,n,seedBase){const b=E.newBrain();
 for(let r=0;r<n;r++){const drop=Math.floor(r*4/10),pct=drop>=75?15:90-drop;
  E.simulateRace(track,[{id,brain:b}],{training:true,epsilon:pct/100,intPct:pct,enableDecay:true,seed:(seedBase+r*137)>>>0});}
 return b;}

const EPS = [2,3,5,8,11,14,17,20,24,28,33];
const out = [];
for (const t of TIERS) {
  const grid=E.generateMaze(t.cols,t.rows,t.seed,{braid:t.braid,goo:t.goo,boost:t.boost});
  const track=E.buildTrack(grid,t.key,0);
  const players=Array.from({length:8},(_,p)=>train(track,1,t.budget,500000+p*31337));
  const rb=[0.6,1.0,1.4].map(m=>Math.round(t.budget*m));
  const rivals=rb.map((n,s)=>train(track,0xA000+s,n,7919+s*104729));
  let best=null;
  for (const eps of EPS) {
    let wins=0,races=0,rf=0,rt=0;
    for(let p=0;p<8;p++)for(let r=0;r<10;r++){
      const m=new Map([[1,0.03]]); rivals.forEach((_,j)=>m.set(0xA000+j,eps/100));
      const res=E.simulateRace(track,[{id:1,brain:players[p]}].concat(rivals.map((b,j)=>({id:0xA000+j,brain:b}))),
        {training:false,raceEpsilons:m,seed:(900000+p*997+r*131)>>>0});
      races++; if(res.rankings[0]===1)wins++;
      for(const c of res.cars) if(c.id!==1){rt++; if(c.finished)rf++;}
    }
    const wr=wins/races,rfr=rf/rt;
    const score=Math.abs(wr-t.target)+(rfr<0.75?(0.75-rfr)*1.2:0);
    if(!best||score<best.score)best={score,wr,rfr,eps};
  }
  out.push({key:t.key,eps:best.eps});
  console.log(`${t.key.padEnd(7)} rivalBudget ${rb.join('/')} | eps ${String(best.eps).padStart(2)}% -> win ${String(Math.round(best.wr*100)).padStart(3)}% (target ${Math.round(t.target*100)}%)  rivals finish ${Math.round(best.rfr*100)}%`);
}
console.log('RIVAL_EPS=' + JSON.stringify(out.map(o=>o.eps)));
