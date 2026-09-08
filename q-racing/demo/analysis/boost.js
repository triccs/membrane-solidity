'use strict';
/* Does making boost pads VISIBLE to the learner help?
   Today the state-hash flag needs speed > 3 but pads are exactly 3, so a pad
   hashes as plain floor — the pet cannot learn to seek one.
   Pre-registered win condition: pets step on boost pads MORE and finish in
   FEWER steps, without losing convergence to the larger state space. */
const E = require('./../engine.js');
const CFG = [
  { k: 'PRO',    c: 11, r: 11, s: 211, b: 0.95, g: 2, bo: 1, budget: 320 },
  { k: 'ELITE',  c: 13, r: 11, s: 232, b: 0.95, g: 3, bo: 2, budget: 400 },
  { k: 'LEGEND', c: 13, r: 13, s: 1,   b: 0.9,  g: 4, bo: 2, budget: 560 },
];
const T = CFG.map(x => E.buildTrack(E.generateMaze(x.c, x.r, x.s, { braid: x.b, goo: x.g, boost: x.bo }), x.k, 0));

function train(brain, track, n, base) {
  for (let r = 0; r < n; r++) {
    const d = Math.floor(r * 4 / 10), p = d >= 75 ? 15 : 90 - d;
    E.simulateRace(track, [{ id: 1, brain }], { training: true, epsilon: p / 100, intPct: p, enableDecay: true, seed: (base + r * 137) >>> 0 });
  }
}
function evaluate(brain, track) {
  let fin = 0, steps = 0, boostHits = 0;
  for (let r = 0; r < 10; r++) {
    const res = E.simulateRace(track, [{ id: 1, brain }], { training: false, raceEpsilons: new Map([[1, 0.03]]), seed: (5000 + r * 977) >>> 0 });
    for (const snap of res.snapshots) {
      const c = snap[0];
      if (track.layout[c.y][c.x].p.speed > 1) boostHits++;
    }
    if (res.cars[0].finished) { fin++; steps += res.cars[0].steps; }
  }
  return { rate: fin / 10, steps: fin ? steps / fin : null, boost: boostHits / 10 };
}

const N = 12;
for (const visible of [false, true]) {
  E.setBoostVisible(visible);
  const out = [];
  for (let t = 0; t < CFG.length; t++) {
    let conv = 0, stepSum = 0, stepN = 0, boostSum = 0, states = 0;
    for (let p = 0; p < N; p++) {
      const b = E.newBrain();
      train(b, T[t], CFG[t].budget, 500000 + p * 31337);
      states += b.size;
      const e = evaluate(b, T[t]);
      if (e.rate >= 0.9) conv++;
      if (e.steps) { stepSum += e.steps; stepN++; }
      boostSum += e.boost;
    }
    out.push(`${CFG[t].k} conv ${String(Math.round(conv / N * 100)).padStart(3)}% steps ${stepN ? (stepSum / stepN).toFixed(1).padStart(5) : '  —  '} boost/race ${(boostSum / N).toFixed(2)} states ${(states / N).toFixed(0)}`);
  }
  console.log((visible ? 'VISIBLE  ' : 'invisible') + ' | ' + out.join(' | '));
}
