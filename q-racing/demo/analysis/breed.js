'use strict';
/* Can two Q-brains BREED? A brain is Map<state, int8[4]>. Crossover: child
   takes each known state's Q-row from parent A or B (coin flip per state);
   states known to only one parent are inherited from that parent. Mutation:
   with rate m, a row gets small noise. Pre-registered questions:
   1) child finish-rate distribution vs parents (viable at all?)
   2) does a cull-and-breed population RECOVER from an injected dud?          */
const E = require('./../engine.js');
const grid = E.generateMaze(9,9,1,{braid:1.0,goo:1,boost:0});
const track = E.buildTrack(grid,'R',1);

function train(base, n) {
  const b = E.newBrain();
  for (let r=0;r<n;r++){ const d=Math.floor(r*4/10), p=d>=75?15:90-d;
    E.simulateRace(track,[{id:1,brain:b}],{training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(base+r*137)>>>0}); }
  return b;
}
function finishRate(brain, n=10) {
  let f=0;
  for (let r=0;r<n;r++){
    const res=E.simulateRace(track,[{id:1,brain}],{training:false,raceEpsilons:new Map([[1,0.03]]),seed:(5000+r*977)>>>0});
    if(res.cars[0].finished)f++;
  }
  return f/n;
}
let rngS = 12345;
const rnd = () => ((rngS = (Math.imul(rngS,1103515245)+12345)>>>0) / 4294967296);

function breed(a, b, mutRate) {
  const child = E.newBrain();
  const keys = new Set([...a.keys(), ...b.keys()]);
  for (const k of keys) {
    const qa = a.get(k), qb = b.get(k);
    let q = (qa && qb) ? (rnd() < 0.5 ? qa : qb) : (qa || qb);
    q = q.slice();
    if (rnd() < mutRate) {
      const i = Math.floor(rnd()*4);
      q[i] = Math.max(-128, Math.min(127, q[i] + Math.floor(rnd()*21) - 10));
    }
    child.set(k, q);
  }
  return child;
}

// Q1: 8 converged parents, all pairings, child viability at 3 mutation rates
const parents = [];
for (let p=0; parents.length<8 && p<30; p++) {
  const b = train(500000+p*31337, 160);
  if (finishRate(b) >= 0.9) parents.push(b);
}
console.log('converged parents found:', parents.length);
for (const mut of [0, 0.15, 0.4]) {
  const rates = [];
  for (let i=0;i<parents.length;i++) for (let j=i+1;j<parents.length;j++)
    rates.push(finishRate(breed(parents[i],parents[j],mut)));
  const good = rates.filter(r=>r>=0.9).length;
  console.log(`mutation ${mut}: ${rates.length} children | >=90% finish: ${Math.round(good/rates.length*100)}% | mean ${(rates.reduce((a,b)=>a+b,0)/rates.length*100).toFixed(0)}%`);
}

// Q2: population recovery — 4 ghosts, one replaced by an injected DUD;
// each "week": everyone absorbs community training, worst is culled and
// replaced by a child of the two best. Does mean skill recover?
const dud = train(1000+0*31337, 120);           // a known-stuck stream base
console.log('\ninjected dud finish rate:', finishRate(dud));
let pop = parents.slice(0,3).map(b=>new Map(b));
pop.push(new Map(dud));
for (let week=1; week<=4; week++) {
  // community training: each ghost absorbs 30 more races (continues learning)
  pop = pop.map((b,i)=>{ const c=new Map([...b].map(([k,q])=>[k,q.slice()]));
    for (let r=0;r<30;r++) E.simulateRace(track,[{id:1,brain:c}],{training:true,epsilon:0.2,intPct:20,enableDecay:true,seed:(week*7919+r*137+i*104729)>>>0});
    return c; });
  const scored = pop.map(b=>({b, f:finishRate(b)})).sort((a,c)=>c.f-a.f);
  const culled = scored[scored.length-1].f;
  const child = breed(scored[0].b, scored[1].b, 0.15);
  pop = [scored[0].b, scored[1].b, scored[2].b, child];
  console.log(`week ${week}: rates ${scored.map(s=>(s.f*100).toFixed(0)).join('/')} | culled ${Math.round(culled*100)}% | child ${Math.round(finishRate(child)*100)}%`);
}
