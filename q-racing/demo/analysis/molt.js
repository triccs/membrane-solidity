'use strict';
/* MOLT-CADENCE EXPERIMENT for the Ghost pack (population of evolving bosses).
   Pre-registered questions:
   Q1 corruption rate: how fast does continued absorption (training-mode races
      at the ghost schedule) break a converged brain?
   Q2 cadence: molt every W absorbed races, W in {25, 50, 100, 200} — which
      keeps the pack healthy at least cost?
   Q3 probation: how often is a fresh child broken (must-test before fighting)?
   Q4 recovery: inject a VERIFIED dud — how many molts until the pack is clean?
   Q5 generalization: does a pack absorbing multi-track training stay healthy
      on all tracks (the actual "boss evolves" axis)?                          */
const E = require('./../engine.js');
const CFG = [
  { c: 9,  r: 9,  s: 1,   b: 1.0,  g: 1, bo: 0 },   // rookie
  { c: 11, r: 9,  s: 13,  b: 1.0,  g: 2, bo: 1 },   // street
  { c: 11, r: 11, s: 211, b: 0.95, g: 2, bo: 1 },   // pro
];
const T = CFG.map(x => E.buildTrack(E.generateMaze(x.c, x.r, x.s, { braid: x.b, goo: x.g, boost: x.bo }), 't', x.s));

let rngS = 777;
const rnd = () => ((rngS = (Math.imul(rngS, 1103515245) + 12345) >>> 0) / 4294967296);

function trainOn(brain, track, n, base) {
  for (let r = 0; r < n; r++) {
    const d = Math.floor(r * 4 / 10), p = d >= 75 ? 15 : 90 - d;
    E.simulateRace(track, [{ id: 1, brain }], { training: true, epsilon: p / 100, intPct: p, enableDecay: true, seed: (base + r * 137) >>> 0 });
  }
}
/// ghost absorption: ongoing training-mode races at the cooled schedule (15%)
function absorb(brain, track, n, base) {
  for (let r = 0; r < n; r++) {
    E.simulateRace(track, [{ id: 1, brain }], { training: true, epsilon: 0.15, intPct: 15, enableDecay: true, seed: (base + r * 137) >>> 0 });
  }
}
function fr(brain, track, n = 6) {
  let f = 0;
  for (let r = 0; r < n; r++) {
    const res = E.simulateRace(track, [{ id: 1, brain }], { training: false, raceEpsilons: new Map([[1, 0.03]]), seed: (5000 + r * 977) >>> 0 });
    if (res.cars[0].finished) f++;
  }
  return f / n;
}
const clone = (b) => new Map([...b].map(([k, q]) => [k, q.slice()]));
function breed(a, b) {
  const child = E.newBrain();
  for (const k of new Set([...a.keys(), ...b.keys()])) {
    const qa = a.get(k), qb = b.get(k);
    let q = (qa && qb) ? (rnd() < 0.5 ? qa : qb) : (qa || qb);
    q = q.slice();
    if (rnd() < 0.15) { const i = Math.floor(rnd() * 4); q[i] = Math.max(-128, Math.min(127, q[i] + Math.floor(rnd() * 21) - 10)); }
    child.set(k, q);
  }
  return child;
}

// converged founders on the rookie track
function founders(n) {
  const out = [];
  for (let p = 0; out.length < n && p < 40; p++) {
    const b = E.newBrain();
    trainOn(b, T[0], 160, 500000 + p * 31337);
    if (fr(b, T[0]) >= 0.9) out.push(b);
  }
  return out;
}
// a VERIFIED dud (search until fr == 0)
function makeDud() {
  for (let p = 0; p < 60; p++) {
    const b = E.newBrain();
    trainOn(b, T[0], 120, 999000 + p * 31337);
    if (fr(b, T[0]) === 0) return b;
  }
  return null;
}

// ---- Q1: corruption under absorption, no molting
{
  const f = founders(3);
  const out = [];
  for (const chunk of [50, 100, 200, 400]) {
    let broken = 0;
    for (const b0 of f) {
      const b = clone(b0);
      absorb(b, T[0], chunk, 42);
      if (fr(b, T[0]) < 0.9) broken++;
    }
    out.push(`${chunk} races: ${broken}/3 broken`);
  }
  console.log('Q1 corruption (no molt): ' + out.join(' | '));
}

// ---- Q2/Q3/Q4: molt loop with cadence sweep + verified dud injection
const dud = makeDud();
console.log('Q4 dud verified: fr=' + (dud ? fr(dud, T[0]) : 'NOT FOUND — abort Q4'));
for (const W of [25, 50, 100, 200]) {
  rngS = 777;
  const base = founders(3);
  if (base.length < 3 || !dud) { console.log('cadence ' + W + ': skipped (founders/dud)'); continue; }
  let pack = [clone(base[0]), clone(base[1]), clone(base[2]), clone(dud)];
  let probationRejects = 0, molts = 0, dudGoneAt = -1, seed = 10000 + W;
  const meanHist = [];
  for (let cycle = 1; cycle <= 12; cycle++) {
    pack.forEach((b, i) => absorb(b, T[0], W, seed + cycle * 7919 + i * 104729));
    const scored = pack.map(b => ({ b, f: fr(b, T[0]) })).sort((a, c) => c.f - a.f);
    meanHist.push(scored.reduce((a, s) => a + s.f, 0) / 4);
    // molt: cull worst, breed child from best two, PROBATION: child must fr>=0.83 (5/6)
    let child = breed(scored[0].b, scored[1].b);
    molts++;
    if (fr(child, T[0]) < 0.83) { probationRejects++; child = clone(scored[0].b); } // fallback: clone the champion
    pack = [scored[0].b, scored[1].b, scored[2].b, child];
    if (dudGoneAt < 0 && scored.every(s => s.f >= 0.9)) dudGoneAt = cycle;
  }
  const tail = meanHist.slice(6);
  console.log(`cadence ${String(W).padStart(3)}: pack-mean last6 ${(tail.reduce((a, b) => a + b, 0) / tail.length * 100).toFixed(0)}% | dud cleared cycle ${dudGoneAt} | probation rejects ${probationRejects}/${molts}`);
}

// ---- Q5: multi-track pack — absorb across 3 tracks, eval on each
{
  rngS = 778;
  const f0 = founders(4);
  if (f0.length >= 4) {
    let pack = f0.map(clone);
    // give members street+pro schooling first
    pack.forEach((b, i) => { trainOn(b, T[1], 240, 61000 + i * 31337); trainOn(b, T[2], 320, 62000 + i * 31337); });
    let seed = 30000;
    for (let cycle = 1; cycle <= 8; cycle++) {
      pack.forEach((b, i) => { for (const t of [0, 1, 2]) absorb(b, T[t], 17, seed + cycle * 7919 + i * 104729 + t * 131); });
      const scored = pack.map(b => ({ b, f: (fr(b, T[0]) + fr(b, T[1]) + fr(b, T[2])) / 3 })).sort((a, c) => c.f - a.f);
      let child = breed(scored[0].b, scored[1].b);
      const cf = (fr(child, T[0]) + fr(child, T[1]) + fr(child, T[2])) / 3;
      if (cf < 0.8) child = clone(scored[0].b);
      pack = [scored[0].b, scored[1].b, scored[2].b, child];
    }
    const champ = pack[0];
    console.log(`Q5 multi-track champion after 8 molts: rookie ${Math.round(fr(champ, T[0]) * 100)}% | street ${Math.round(fr(champ, T[1]) * 100)}% | pro ${Math.round(fr(champ, T[2]) * 100)}%`);
  } else console.log('Q5 skipped (founders)');
}
