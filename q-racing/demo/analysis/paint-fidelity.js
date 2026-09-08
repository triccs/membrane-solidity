'use strict';
/* Does the demo now SEE paint? (D12 fidelity check)
   On chain, QRaceEngine.stateHash gives painted tiles flag 6 — road physics,
   distinct observation. The demo's generateStateHash used to omit that branch,
   so painted and road tiles hashed identically and pets trained the same on
   both. This harness proves the fix:
     1. hash level — on a painted layout vs its all-road twin, the LEGACY flag
        rule (no paint branch) produces IDENTICAL hashes everywhere, while the
        fixed hash differs exactly at positions that can see a painted tile;
     2. training level — pets trained with identical seeds on the two twins
        end up with DIFFERENT brains, and only the painted-track brain holds
        states carrying the paint nibble (6).
   Run: node demo/analysis/paint-fidelity.js  (exits 1 on any failed check) */
const E = require('./../engine.js');

// --- twin layouts: one maze, corridor tiles painted in one copy only --------
function twinGrids(seed) {
  const base = E.generateMaze(13, 13, seed, { goo: 2, boost: 1 });
  const painted = base.map(row => row.map(p => ({ ...p })));
  const road = base.map(row => row.map(p => ({ ...p })));
  let paintedCount = 0;
  for (let y = 0; y < base.length; y++) for (let x = 0; x < base[0].length; x++) {
    const p = base[y][x];
    const eligible = !p.wall && !p.start && !p.finish && !p.sticky && p.speed === 1;
    if (eligible && (x + y) % 3 === 0) { painted[y][x] = E.Tile.paint(); paintedCount++; }
  }
  if (paintedCount < 3) throw new Error('twin gen: too few paintable tiles, pick another seed');
  return { painted, road, paintedCount };
}

// the PRE-FIX flag rule, reimplemented verbatim (no paint branch), so we can
// show the old hash could not tell the twins apart
function legacyHash(layout, x, y, speed) {
  const DIRS = E.DIRS;
  let key = 0;
  for (let i = 0; i < 4; i++) {
    const tx = x + DIRS[i][0] * speed, ty = y + DIRS[i][1] * speed;
    let flag = 4;
    if (tx < 0 || ty < 0 || ty >= layout.length || tx >= layout[0].length) flag = 0;
    else {
      const p = layout[ty][tx].p;
      const boosty = p.speed >= E.DEFAULT_BOOST_SPEED;
      flag = p.wall ? 0 : p.sticky ? 1 : boosty ? 2 : p.finish ? 3 : 4;
    }
    key |= flag << (i * 4);
  }
  return key >>> 0;
}

function hashHasPaint(h) {
  for (let i = 0; i < 4; i++) if (((h >> (i * 4)) & 0xF) === 6) return true;
  return false;
}

function brainPaintStates(brain) {
  let n = 0;
  for (const h of brain.keys()) if (hashHasPaint(h)) n++;
  return n;
}

function train(track, seedBase) {
  const b = E.newBrain();
  for (let r = 0; r < 300; r++) {
    const d = Math.floor(r * 4 / 10), e = d >= 75 ? 15 : 90 - d;
    E.simulateRace(track, [{ id: 1, brain: b }],
      { training: true, epsilon: e / 100, intPct: e, enableDecay: true, seed: (seedBase + r * 137) >>> 0 });
  }
  return b;
}

function finishes(track, brain) {
  let f = 0;
  for (let r = 0; r < 10; r++) {
    const res = E.simulateRace(track, [{ id: 1, brain }],
      { training: false, raceEpsilons: new Map([[1, 0.03]]), seed: (5000 + r * 977) >>> 0 });
    if (res.cars[0].finished) f++;
  }
  return f;
}

let failures = 0;
function check(name, ok, detail) {
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${detail ? '  (' + detail + ')' : ''}`);
  if (!ok) failures++;
}

for (const seed of [42, 1337, 90210]) {
  const { painted, road, paintedCount } = twinGrids(seed);
  const tp = E.buildTrack(painted, 'painted', 1);
  const tr = E.buildTrack(road, 'road-twin', 2);

  // --- 1. hash level ---------------------------------------------------------
  let legacyDiff = 0, fixedDiff = 0, paintVisible = 0, open = 0;
  for (let y = 0; y < tp.height; y++) for (let x = 0; x < tp.width; x++) {
    if (tp.layout[y][x].p.wall) continue;
    open++;
    const hp = E.generateStateHash(tp.layout, x, y, 1, tp.finishes, 0);
    const hr = E.generateStateHash(tr.layout, x, y, 1, tr.finishes, 0);
    if (legacyHash(tp.layout, x, y, 1) !== legacyHash(tr.layout, x, y, 1)) legacyDiff++;
    if (hp !== hr) fixedDiff++;
    if (hashHasPaint(hp)) paintVisible++;
  }
  check(`seed ${seed}: legacy hash is paint-blind`, legacyDiff === 0,
    `${legacyDiff}/${open} twin positions differ under the old rule`);
  check(`seed ${seed}: fixed hash splits the twins`, fixedDiff > 0 && fixedDiff === paintVisible,
    `${fixedDiff}/${open} positions differ, ${paintVisible} see a paint nibble, ${paintedCount} tiles painted`);

  // --- 2. training level -----------------------------------------------------
  const bp = train(tp, 500000 + seed);
  const br = train(tr, 500000 + seed);
  const paintStates = brainPaintStates(bp), roadPaintStates = brainPaintStates(br);
  check(`seed ${seed}: painted-track brain learned paint states`, paintStates > 0,
    `${paintStates} of ${bp.size} states carry flag 6`);
  check(`seed ${seed}: road-twin brain has none`, roadPaintStates === 0,
    `${roadPaintStates} of ${br.size}`);
  const keysEqual = bp.size === br.size && [...bp.keys()].every(k => br.has(k));
  check(`seed ${seed}: identical seeds now train DIFFERENT brains`, !keysEqual,
    `painted ${bp.size} states vs road ${br.size}`);
  console.log(`      sanity: finishes/10 — painted ${finishes(tp, bp)}, road ${finishes(tr, br)}`);
}

process.exit(failures ? 1 : 0);
