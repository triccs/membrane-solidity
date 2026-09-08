'use strict';
/* YOUNG-BRAIN DISCOUNT: what fraction of the parents' crossover brain should a
   child inherit? Targets: (a) NOT race-ready at birth (training must matter),
   (b) converges in roughly HALF a fresh pet's budget (~80 vs ~160), and
   (c) dud rate no worse than fresh brains (the inherited buffer should help). */
const E = require('./../engine.js');
const grid = E.generateMaze(9,9,1,{braid:1.0,goo:1,boost:0});
const track = E.buildTrack(grid,'R',1);
let rngS = 999;
const rnd = () => ((rngS = (Math.imul(rngS,1103515245)+12345)>>>0) / 4294967296);

function trainN(brain, n, base) {
  for (let r=0;r<n;r++){ const d=Math.floor(r*4/10), p=d>=75?15:90-d;
    E.simulateRace(track,[{id:1,brain}],{training:true,epsilon:p/100,intPct:p,enableDecay:true,seed:(base+r*137)>>>0}); }
}
function fr(brain) {
  let f=0;
  for (let r=0;r<6;r++){
    const res=E.simulateRace(track,[{id:1,brain}],{training:false,raceEpsilons:new Map([[1,0.03]]),seed:(5000+r*977)>>>0});
    if(res.cars[0].finished)f++;
  }
  return f/6;
}
function breedDiscount(a, b, frac) {
  const child = E.newBrain();
  for (const k of new Set([...a.keys(), ...b.keys()])) {
    if (rnd() > frac) continue;                     // the youth discount
    const qa=a.get(k), qb=b.get(k);
    let q=(qa&&qb)?(rnd()<0.5?qa:qb):(qa||qb);
    q=q.slice();
    if (rnd()<0.15){const i=Math.floor(rnd()*4);q[i]=Math.max(-128,Math.min(127,q[i]+Math.floor(rnd()*21)-10));}
    child.set(k,q);
  }
  return child;
}
// converged parent pool
const parents=[];
for(let p=0;parents.length<6&&p<30;p++){const b=E.newBrain();trainN(b,160,500000+p*31337);if(fr(b)>=0.9)parents.push(b);}
console.log('parents:',parents.length);
// fresh-brain baseline: converged-at-checkpoint rates
const CKPT=[40,80,120,160];
{
  const conv=CKPT.map(()=>0); const N=8;
  for(let i=0;i<N;i++){const b=E.newBrain();let r=0;
    CKPT.forEach((c,ci)=>{trainN(b,c-r,700000+i*31337+r);r=c;if(fr(b)>=0.9)conv[ci]++;});}
  console.log('fresh    | birth-ready  0% | conv@'+CKPT.join('/@')+': '+conv.map(c=>Math.round(c/N*100)+'%').join(' '));
}
for (const frac of [1.0, 0.75, 0.6, 0.4, 0.25]) {
  const N=8; const conv=CKPT.map(()=>0); let birthReady=0;
  for(let i=0;i<N;i++){
    const a=parents[i%parents.length], b=parents[(i+1)%parents.length];
    const child=breedDiscount(a,b,frac);
    if(fr(child)>=0.9)birthReady++;
    let r=0;
    CKPT.forEach((c,ci)=>{trainN(child,c-r,800000+i*31337+frac*1e6+r);r=c;if(fr(child)>=0.9)conv[ci]++;});
  }
  console.log('inherit '+String(Math.round(frac*100)).padStart(3)+'% | birth-ready '+String(Math.round(birthReady/N*100)).padStart(3)+'% | conv@'+CKPT.join('/@')+': '+conv.map(c=>Math.round(c/N*100)+'%').join(' '));
}
