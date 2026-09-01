'use strict';
/* Precompute demo rival brains with the SAME tracks + training budgets that
   Deploy.s.sol uses on-chain, so the demo loop matches the real one. */
const E = require('./engine.js');
const fs = require('fs');

const TIERS = [
  { key: 'ROOKIE', cols: 9,  rows: 9,  seed: 1,   braid: 1.0,  goo: 1, boost: 0, budget: 160 },
  { key: 'STREET', cols: 11, rows: 9,  seed: 13,  braid: 1.0,  goo: 2, boost: 1, budget: 240 },
  { key: 'PRO',    cols: 11, rows: 11, seed: 211, braid: 0.95, goo: 2, boost: 1, budget: 320 },
  { key: 'ELITE',  cols: 13, rows: 11, seed: 232, braid: 0.95, goo: 3, boost: 2, budget: 400 },
  { key: 'LEGEND', cols: 13, rows: 13, seed: 1,  braid: 0.9,  goo: 4, boost: 2, budget: 560 },
];

const out = [];
for (let ti = 0; ti < TIERS.length; ti++) {
  const t = TIERS[ti];
  const grid = E.generateMaze(t.cols, t.rows, t.seed, { braid: t.braid, goo: t.goo, boost: t.boost });
  const track = E.buildTrack(grid, t.key, ti);
  const budgets = [0.6, 1.0, 1.4].map(m => Math.round(t.budget * m));
  const brains = budgets.map((n, slot) => {
    const brain = E.newBrain();
    for (let r = 0; r < n; r++) {
      const drop = Math.floor(r * 4 / 10);
      const pct = drop >= 75 ? 15 : 90 - drop;
      E.simulateRace(track, [{ id: 0xA000 + ti * 16 + slot, brain }], {
        training: true, epsilon: pct / 100, intPct: pct, enableDecay: true,
        seed: ((7919 + slot * 104729 + r * 137) >>> 0),
      });
    }
    return [...brain.entries()];
  });
  const stats = brains.map(b => b.length);
  out.push(brains);
  console.error(`${t.key}: par ${track.fastestTickTime}, rival states ${stats.join('/')}`);
}
fs.writeFileSync('rivals.js', 'const RIVAL_BRAINS = ' + JSON.stringify(out) + ';\n');
