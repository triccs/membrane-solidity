'use strict';
/* ============================================================================
   SCOPE NOTE (2026-09-05): this twin does NOT model the P2/P3 engine additions
   — CRATE tiles (0xF0, contact/fire-smashable, race-local intact overlay),
   HURDLE tiles (0xE0, jumpable barrier), kind-3 brains (9-action MLP:
   move 0-3 / strafe-fire 4-7 / jump 8), heading, cone auto-aim, legalMask9,
   or the crateSmash replay bit (net-local.js encodes only bits 0-2 +
   lastAction&3). That is SAFE today because the demo generates its own
   content: Tile{} has no crate/hurdle constructor and generateMaze never
   emits 0xF0/0xE0, so no demo race can produce P2/P3 replay data. Runtime
   status: LIVE for the local demo only (demo/index.html loads it as the
   no-wallet backend behind net-local.js; ui/index.html does not) — it is the
   demo physics, not a dead dev artifact. TECH DEBT: a full P2/P3 physics port
   is deliberately deferred; do NOT hand this engine a track containing 0xF0
   or 0xE0 bytes without porting QRaceEngine.sol's crate/hurdle/kind-3
   semantics first (see src/QRaceEngine.sol CRATE/HURDLE constants,
   coneTarget, legalMask9, and the simulateTick jump/fire/contact-smash
   paths).
   ============================================================================
   Q-RACING ENGINE (DEMO MIRROR of QRaceEngine.sol — no chain) — faithful JS port of membrane-core race-engine (Rust/CosmWasm)
   Source of truth: membrane-core/contracts/race-engine/src/contract.rs
                    membrane-core/contracts/track-manager/src/contract.rs
   Documented divergences from the Rust:
     D1: the Rust simulate_tick misaligns new_positions indexes when a
         stuck/finished car precedes an active one (first pass pushes for
         skipped cars, second pass appends for active ones). Port keys every
         per-tick array by car index instead.
     D2: finished cars are excluded from collision detection (in Rust they can
         win an RPS duel for the finish tile they are parked on).
     D3: RPS collision resolution is inlined (seeded best-of-3) instead of a
         cross-contract query to rps-engine.
     D4: ALPHA is a parameter (default 0.1, the Rust constant) so the game's
         "Tutor Chip" upgrade can raise the learning rate.
     D5: race-mode epsilon: the Rust only offers EpsilonGreedy under
         training_mode; the port lets a non-training race pass a small epsilon
         (pet mood/"nerves") through the SAME ported EpsilonGreedy path,
         without recording history or applying Q-updates.
   ========================================================================== */
let STATE_MODE = 'none';
let REWARD_MODE = 'rust'; // 'rust' | 'potential' | 'compass'
/* Boost pads are currently INVISIBLE to the learner: the state-hash flag needs
   speed > DEFAULT_BOOST_SPEED but pads are exactly 3, so they hash as plain
   floor. Flip this to test making them visible. */
let BOOST_VISIBLE = true;   // D9: pads are visible; authors place them on the racing line
let BOOST_REWARD = 0;      // reward for standing on a boost pad
let BOOST_SPEED = 3;       // pad speed; 4 is visible under the existing `> 3` rule // 'none' | 'goal' | 'heading' | 'both'
const ENGINE = (() => {
  let FINISHES = null;
  let GOAL_XY = [0, 0];
  const SHAPE_SCALE = 3;
  let SHAPE_GAMMA = 1.0;

  // --- constants (contract.rs:60-92, race_engine.rs:8-9, state.rs:16) ---
  const ALPHA = 0.1;
  const GAMMA = 0.9;
  const MAX_Q = 127, MIN_Q = -128;
  const DEFAULT_SPEED = 1;
  const DEFAULT_BOOST_SPEED = 3;
  const MAX_TICKS = 100;
  const NUM_ACTIONS = 4;                       // UP=0 DOWN=1 LEFT=2 RIGHT=3
  const DIRS = [[0, -1], [0, 1], [-1, 0], [1, 0]]; // U D L R (contract.rs:1298)
  const ACTION_NAMES = ['up', 'down', 'left', 'right'];
  const MAX_POSSIBLE_STATES = 625;             // 5^4 legacy display denominator
  // (D12 widened the on-chain alphabet to 7 flags / 2401 states; the demo can
  //  now emit Paint=6 too, so mappedPct is a floor estimate on painted tracks)

  // Default RewardNumbers (contract.rs:86-92)
  const DEFAULT_REWARDS = {
    distance: 1,
    goingBackward: { penalty: -1, includeProgress: true },
    stuck: -5,
    wall: -8,
    noMove: -1,
    rank: { first: 100, second: 50, third: 25, other: 0 },
  };

  // --- deterministic PRNG (contract.rs:105-121), u32 wrapping semantics ---
  function pseudoRandom(seed, modulus) {
    return ((Math.imul(1103515245, seed >>> 0) + 12345) >>> 0) % (modulus >>> 0);
  }
  function mixSeed(a, b) {
    let x = ((a >>> 0) ^ (b >>> 0)) >>> 0;
    x = (x ^ (x >>> 16)) >>> 0;
    x = Math.imul(x, 0x7feb352d) >>> 0;
    x = (x ^ (x >>> 15)) >>> 0;
    x = Math.imul(x, 0x846ca68b) >>> 0;
    x = (x ^ (x >>> 16)) >>> 0;
    return x;
  }
  // Rust f32::round rounds half away from zero; JS Math.round rounds half up.
  function rustRound(x) { return x < 0 ? -Math.round(-x) : Math.round(x); }

  // --- tiles (types.rs:1678-1803) ---
  const Tile = {
    normal: () => ({ speed: 1, wall: false, sticky: false, damage: 0, finish: false, start: false }),
    wall:   () => ({ ...Tile.normal(), wall: true }),
    sticky: () => ({ ...Tile.normal(), sticky: true }),
    boost:  (s = DEFAULT_BOOST_SPEED) => ({ ...Tile.normal(), speed: s }),
    finish: () => ({ ...Tile.normal(), finish: true }),
    start:  () => ({ ...Tile.normal(), start: true }),
    paint:  () => ({ ...Tile.normal(), paint: true }), // road physics, distinct observation (D12)
  };

  /* --- track build: validation + multi-source BFS from finish tiles
         (track-manager/src/contract.rs:60-377) ------------------------------
     progress_towards_finish = max(0, minStartSteps - distance)
     fastestTickTime = min BFS distance over start tiles                      */
  function buildTrack(grid, name, id) {
    const h = grid.length, w = grid[0].length;
    const layout = grid.map((row, y) => row.map((p, x) => ({
      p, x, y, progress: 0, dist: Infinity,
    })));
    const queue = [];
    let qi = 0;
    for (const row of layout) for (const t of row) if (t.p.finish) { t.dist = 0; queue.push(t); }
    if (!queue.length) throw new Error('track has no finish tile');
    while (qi < queue.length) {
      const t = queue[qi++];
      for (const [dx, dy] of DIRS) {
        const nx = t.x + dx, ny = t.y + dy;
        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
        const n = layout[ny][nx];
        if (n.p.wall || n.dist !== Infinity) continue;
        n.dist = t.dist + 1;
        queue.push(n);
      }
    }
    const starts = [];
    for (const row of layout) for (const t of row) if (t.p.start) starts.push(t);
    if (!starts.length) throw new Error('track has no start tile');
    for (const s of starts) if (s.dist === Infinity) throw new Error('start tile cannot reach finish');
    const minStartSteps = Math.min(...starts.map(s => s.dist));
    for (const row of layout) for (const t of row) {
      t.progress = (t.dist === Infinity) ? 0 : Math.max(0, minStartSteps - t.dist);
    }
    const finishes = [];
    for (const row of layout) for (const t of row) if (t.p.finish) finishes.push(t);
    return { id, name, width: w, height: h, layout, startingTiles: starts,
             fastestTickTime: minStartSteps, finishes };
  }

  // --- state hash (contract.rs:1309-1348): 4 dirs x 4-bit tile flag,
  //     lookahead offset scaled by current speed; OOB counts as Wall ---------
  // TileFlag: Wall=0 Sticky=1 Boost=2 Finish=3 Normal=4 Paint=6 (D12; mirrors
  // QRaceEngine.stateHash — paint is road physics with a distinct look, so it
  // must hash distinctly or painted tracks train as their all-road twins.
  // Opponent=5 is a raceStateHash overlay on chain; the demo has no
  // opponentSense, so 5 never appears here.)
  function goalOctant(finishes, x, y) {
    if (!finishes || !finishes.length) return 0;
    let best = finishes[0], bd = Infinity;
    for (const f of finishes) {
      const d = Math.abs(f.x - x) + Math.abs(f.y - y);
      if (d < bd) { bd = d; best = f; }
    }
    const dx = best.x - x, dy = best.y - y;
    if (dx === 0 && dy === 0) return 0;
    // 8 sectors: which way is the finish, coarsely
    const ax = Math.abs(dx), ay = Math.abs(dy);
    if (ax > 2 * ay) return dx > 0 ? 1 : 2;
    if (ay > 2 * ax) return dy > 0 ? 3 : 4;
    if (dx > 0) return dy > 0 ? 5 : 6;
    return dy > 0 ? 7 : 0;
  }

  function generateStateHash(layout, x, y, speed, finishes, heading) {
    let key = 0;
    for (let i = 0; i < 4; i++) {
      const tx = x + DIRS[i][0] * speed;
      const ty = y + DIRS[i][1] * speed;
      let flag = 4;
      if (tx < 0 || ty < 0 || ty >= layout.length || tx >= layout[0].length) {
        flag = 0;
      } else {
        const p = layout[ty][tx].p;
        const boosty = BOOST_VISIBLE ? (p.speed >= DEFAULT_BOOST_SPEED) : (p.speed > DEFAULT_BOOST_SPEED);
        flag = p.wall ? 0 : p.sticky ? 1 : boosty ? 2 : p.finish ? 3 : p.paint ? 6 : 4;
      }
      key |= flag << (i * 4);
    }
    // Heading lets a policy express RELATIVE moves ("keep the wall on your
    // left"), the classic maze rule that holds on every maze. Goal octant is a
    // straight-line compass, which walls routinely make misleading.
    if (STATE_MODE === 'goal' || STATE_MODE === 'both') key |= goalOctant(finishes, x, y) << 16;
    if (STATE_MODE === 'heading' || STATE_MODE === 'both') key |= ((heading | 0) & 3) << 20;
    return key >>> 0;
  }

  // --- brains: persistent Q-table, Map<stateHash, [q0,q1,q2,q3]> (i8 range) ---
  function newBrain() { return new Map(); }
  function serializeBrain(brain) { return [...brain.entries()]; }
  function deserializeBrain(data) { return new Map((data || []).map(([h, q]) => [h, q.slice()])); }

  // --- in-race car state (race_engine.rs:184-201) ---
  function makeCar(id, brain, startTile) {
    return {
      id, brain,
      x: startTile.x, y: startTile.y, tile: startTile,
      stuck: false, finished: false, steps: 0,
      lastAction: 0, hitWall: false,
      speed: Math.max(DEFAULT_SPEED, startTile.p.speed),
      history: [],            // [stateHash, action, tileBeforeMove]
      raceCache: new Map(),   // per-race Q cache incl. random-init unseen states
    };
  }

  // best-action pick with seeded random tie-break (contract.rs:1177-1195)
  function bestWithTieBreak(q, seed) {
    let best = [0], bv = q[0];
    for (let i = 1; i < q.length; i++) {
      if (q[i] > bv) { bv = q[i]; best = [i]; }
      else if (q[i] === bv) best.push(i);
    }
    if (best.length === 1) return best[0];
    return best[pseudoRandom(seed, best.length)];
  }

  // --- action selection (contract.rs:1127-1286) ---
  function calculateCarAction(car, layout, strategy, tickIndex, raceSeed) {
    const baseSeed = Math.imul(raceSeed >>> 0, ((car.id >>> 0) + tickIndex) >>> 0) >>> 0;
    const hash = generateStateHash(layout, car.x, car.y, car.speed, FINISHES, car.lastAction);
    const seed = mixSeed(baseSeed, hash);

    let q = car.raceCache.get(hash);
    if (!q) {
      const stored = car.brain.get(hash);
      q = stored ? stored.slice()
        : [ // unseen state: small random init instead of zeros (contract.rs:1152-1162)
            pseudoRandom(seed, 5), pseudoRandom((seed + 1) >>> 0, 5),
            pseudoRandom((seed + 2) >>> 0, 5), pseudoRandom((seed + 3) >>> 0, 5),
          ];
      car.raceCache.set(hash, q);
    }

    switch (strategy.kind) {
      case 'best':
        return bestWithTieBreak(q, seed);
      case 'random':
        return pseudoRandom(seed, NUM_ACTIONS);
      case 'epsilonGreedy': {
        const threshold = Math.floor(strategy.epsilon * 100);
        if (pseudoRandom(seed, 100) < threshold) return pseudoRandom((seed + 1) >>> 0, NUM_ACTIONS);
        return bestWithTieBreak(q, (seed + 2) >>> 0);
      }
      case 'epsilonDecay': {
        let threshold;
        if (strategy.intPct !== undefined) {
          // bit-exact emulation of the Solidity integer decay schedule
          threshold = strategy.intPct - Math.floor((strategy.intPct - 1) * strategy.currentTick / strategy.totalTicks);
        } else {
          const progress = strategy.currentTick / strategy.totalTicks;
          const eps = strategy.initialEpsilon - (strategy.initialEpsilon - strategy.finalEpsilon) * progress;
          threshold = Math.floor(eps * 100);
        }
        if (pseudoRandom(seed, 100) < threshold) return pseudoRandom((seed + 1) >>> 0, NUM_ACTIONS);
        return bestWithTieBreak(q, (seed + 3) >>> 0);
      }
      default:
        return bestWithTieBreak(q, seed);
    }
  }

  // --- strategy factory (contract.rs:141-173) + D5 race-epsilon extension ---
  function makeStrategy(cfg, tickIndex, maxTicks) {
    if (!cfg.trainingMode) {
      if (cfg.raceEpsilon > 0) return { kind: 'epsilonGreedy', epsilon: cfg.raceEpsilon }; // D5
      return { kind: 'best' };
    }
    if (cfg.epsilon === 0) return { kind: 'best' };
    if (cfg.enableDecay && tickIndex > 0 && maxTicks > 0) {
      return { kind: 'epsilonDecay', initialEpsilon: cfg.epsilon, finalEpsilon: 0.01, currentTick: tickIndex, totalTicks: maxTicks,
               intPct: cfg.intPct };
    }
    return { kind: 'epsilonGreedy', epsilon: cfg.epsilon };
  }

  // --- movement (contract.rs:1353-1410): OOB clamps to edge, wall bounces ---
  function calculateNewPosition(x, y, action, tilesMoved, layout) {
    const d = DIRS[action];
    let nx = x + d[0] * tilesMoved, ny = y + d[1] * tilesMoved;
    let hitWall = false;
    if (nx < 0 || ny < 0 || nx >= layout[0].length || ny >= layout.length) {
      hitWall = true;
      if (action === 0) ny = 0;
      else if (action === 1) ny = layout.length - 1;
      else if (action === 2) nx = 0;
      else if (action === 3) nx = layout[0].length - 1;
      nx = Math.min(Math.max(nx, 0), layout[0].length - 1);
      ny = Math.min(Math.max(ny, 0), layout.length - 1);
      if (layout[ny][nx].p.wall) { nx = x; ny = y; } // clamped-to tile may be a wall
    } else if (layout[ny][nx].p.wall) {
      hitWall = true; nx = x; ny = y;
    }
    return [nx, ny, hitWall];
  }

  // --- tile effects (contract.rs:1413-1475) ---
  function applyTileEffects(car, nx, ny, layout) {
    const tile = layout[ny][nx];
    car.x = nx; car.y = ny; car.tile = tile;
    car.steps += 1;
    car.speed = Math.max(DEFAULT_SPEED, tile.p.speed);
    if (tile.p.finish) car.finished = true;
    if (tile.p.sticky) car.stuck = true;
    // tile.p.damage tracked but inert, matching the Rust TODO (contract.rs:1469-1472)
  }

  // --- inline RPS duel (D3): seeded best-of-3, returns winning car ---
  function rpsDuel(seed, carA, carB) {
    const throws = [];
    let a = 0, b = 0;
    for (let r = 0; r < 9 && a < 2 && b < 2; r++) {
      const s = mixSeed(seed, ((carA.id * 31 + carB.id) >>> 0) + r);
      const ma = pseudoRandom(s, 3), mb = pseudoRandom((s + 7) >>> 0, 3);
      throws.push([ma, mb]);
      if (ma !== mb) { if ((ma - mb + 3) % 3 === 1) a++; else b++; }
    }
    let winner;
    if (a !== b) winner = a > b ? carA : carB;
    else winner = pseudoRandom(mixSeed(seed, 0xdeed), 2) === 0 ? carA : carB;
    return { winner, throws };
  }

  // --- one tick (contract.rs:954-1122, with D1 index fix) ---
  function simulateTick(state, tcfg, tickIndex, maxTicks, seed) {
    const cars = state.cars, layout = state.layout;
    const events = [];
    for (const car of cars) car.hitWall = false;             // reset_car_state_for_tick
    const wasStuck = cars.map(c => c.stuck);

    // first pass: choose actions
    const actions = cars.map((car, i) => {
      if (car.finished || car.stuck) return 0;
      const strategy = makeStrategy(tcfg, tickIndex, maxTicks);
      const a = calculateCarAction(car, layout, strategy, tickIndex, seed);
      car.lastAction = a;
      return a;
    });

    // second pass: intended positions (keyed by car index — D1)
    const intended = cars.map((car, i) => {
      if (car.finished || car.stuck) return [car.x, car.y, false];
      return calculateNewPosition(car.x, car.y, actions[i], car.speed, layout);
    });

    // collisions among active cars (D2): loser of RPS stays in place
    const finalPos = intended.map(p => [p[0], p[1]]);
    const resolved = new Set();
    for (let i = 0; i < cars.length; i++) {
      if (cars[i].finished || resolved.has(i)) continue;
      for (let j = i + 1; j < cars.length; j++) {
        if (cars[j].finished || resolved.has(j)) continue;
        if (finalPos[i][0] === finalPos[j][0] && finalPos[i][1] === finalPos[j][1]) {
          const duel = rpsDuel(mixSeed(seed, tickIndex * 131 + i * 17 + j), cars[i], cars[j]);
          const loser = duel.winner === cars[i] ? j : i;
          finalPos[loser] = [cars[loser].x, cars[loser].y];
          resolved.add(i); resolved.add(j);
          events.push({ type: 'rps', winner: duel.winner.id, loser: cars[loser].id, throws: duel.throws });
        }
      }
    }

    // final pass: record history, apply effects
    cars.forEach((car, i) => {
      if (car.finished) return;
      const [nx, ny] = finalPos[i];
      const hitWall = (!wasStuck[i]) && intended[i][2];
      const hash = generateStateHash(layout, car.x, car.y, car.speed, FINISHES, car.lastAction);
      if (tcfg.trainingMode) car.history.push([hash, car.lastAction, car.tile, hitWall]);
      car.hitWall = hitWall;
      const prevTile = car.tile;
      applyTileEffects(car, nx, ny, layout);
      if (wasStuck[i]) car.stuck = false;                    // skip exactly one turn

      if (hitWall) events.push({ type: 'bonk', car: car.id });
      if (car.tile.p.sticky && !prevTile.p.sticky) events.push({ type: 'goo', car: car.id });
      if (car.tile.p.speed > DEFAULT_SPEED && prevTile !== car.tile) events.push({ type: 'boost', car: car.id });
      if (car.finished && !state.finishAnnounced.has(car.id)) {
        state.finishAnnounced.add(car.id);
        events.push({ type: 'finish', car: car.id, steps: car.steps });
      }
    });

    return events;
  }

  // --- ranking (contract.rs:1592-1640): finished by steps asc,
  //     unfinished below them by progress desc ---
  /* D8 (fairness fix): the Rust sorts finishers by steps with a STABLE sort, so
     a dead heat is silently awarded to the lower car index — and the player is
     always index 0. On tracks where everyone converges to near-optimal that
     hands the player ~99% of wins. Break ties with the same seeded PRNG the
     engine already uses for RPS duels. */
  function calculateResults(cars, seed) {
    const tie = (c) => pseudoRandom(mixSeed(seed >>> 0, c.id >>> 0), 1024);
    const finished = cars.filter(c => c.finished)
      .sort((a, b) => (a.steps - b.steps) || (tie(a) - tie(b)));
    const unfinished = cars.filter(c => !c.finished)
      .sort((a, b) => (b.tile.progress - a.tile.progress) || (tie(a) - tie(b)));
    return finished.concat(unfinished).map(c => c.id);
  }

  // --- reward (contract.rs:2095-2165) ---
  function calculateActionReward(car, rankings, lastTile, tile, actionIndex, totalActions, rw, fastestTickTime, stepHitWall) {
    let reward = 0;
    if (car.finished && actionIndex + 1 === totalActions) {
      const rank = rankings.indexOf(car.id);
      reward += rank === 0 ? rw.rank.first : rank === 1 ? rw.rank.second : rank === 2 ? rw.rank.third : rw.rank.other;
      reward += Math.trunc(100.0 * fastestTickTime / totalActions);
    }
    if (stepHitWall === undefined ? car.hitWall : stepHitWall) reward += rw.wall;
    if (tile.p.sticky) reward += rw.stuck;
    if (BOOST_REWARD && tile.p.speed > 1) reward += BOOST_REWARD;
    /* Potential-based shaping (Ng et al. 1999): r_shaped = γ·Φ(s') − Φ(s).
       This is provably policy-invariant — it CANNOT create a positive-reward
       cycle, which is exactly the defect D7 patched by hand. Two potentials:
         'potential' — Φ = BFS progress (exact, needs the distance field)
         'compass'   — Φ = −Manhattan distance to the finish (cheap, no BFS;
                       the goal compass used as a POTENTIAL rather than as a
                       state feature, where it only fragmented experience) */
    if (REWARD_MODE !== 'rust') {
      const phi = (t) => REWARD_MODE === 'potential'
        ? t.progress
        : -(Math.abs(t.x - GOAL_XY[0]) + Math.abs(t.y - GOAL_XY[1]));
      // γ=1 for the shaping term. With γ<1 and a large potential, a forward
      // step near the goal scores 0.9(p+1) − p, which turns NEGATIVE for large
      // p — i.e. it penalises approaching the finish. γ=1 is the standard
      // practical choice and keeps the shaping a clean progress gradient.
      const g = SHAPE_GAMMA;
      reward += Math.round(g * phi(tile) - phi(lastTile)) * SHAPE_SCALE;
      return reward;
    }
    const delta = tile.progress - lastTile.progress;
    if (delta === 0) reward += rw.noMove;
    else if (delta < 0) {
      // D7 (game fix): charge the progress of the tile we LEFT, not the one we
      // arrived at. The Rust charges the arrival tile, so a forward+back
      // oscillation nets +1 — a positive-reward cycle brains lock onto.
      const p = rw.goingBackward.includeProgress ? Math.max(lastTile.progress, 1) : 1;
      reward += rw.goingBackward.penalty * p;
    } else {
      reward += rw.distance * tile.progress;
    }
    return reward;
  }

  // --- Q-update, reverse pass with TD bootstrap (contract.rs:1988-2092) ---
  function applyQLearningUpdates(cars, rankings, rw, fastestTickTime, alpha) {
    alpha = alpha ?? ALPHA;
    for (const car of cars) {
      const n = car.history.length;
      for (let i = n - 1; i >= 0; i--) {
        const [hash, action, tileBefore] = car.history[i];
        const lastTile = i === 0 ? car.tile /* mirrors contract.rs:2010-2013 */ : car.history[i - 1][2];
        const reward = calculateActionReward(car, rankings, lastTile, tileBefore, i, n, rw, fastestTickTime, undefined /* P1: final-tick hitWall for every step, matching QRaceEngine.sol */);
        // NOTE (parity): the Rust passes (last_tile=prev history tile, tile=this
        // step's pre-move tile); the reward reads progress off both.
        const q = (car.brain.get(hash) || [0, 0, 0, 0]).slice(); // storage-first (contract.rs:2022)
        const oldValue = q[action];
        let nextMax = 0;
        if (i + 1 < n) {
          const nextHash = car.history[i + 1][0];
          const nq = car.brain.get(nextHash) || car.raceCache.get(nextHash) || [0, 0, 0, 0];
          nextMax = Math.max(...nq);
        }
        const target = reward + GAMMA * nextMax;
        const newValue = rustRound(oldValue + alpha * (target - oldValue));
        q[action] = Math.min(Math.max(newValue, MIN_Q), MAX_Q);
        car.brain.set(hash, q);
        car.raceCache.set(hash, q.slice());
      }
    }
  }

  // --- brain progress (contract.rs:1530-1591) ---
  function brainProgress(brain) {
    let statesSeen = 0, confSum = 0, wallStates = 0;
    for (const [hash, q] of brain.entries()) {
      statesSeen++;
      const maxQ = Math.max(...q);
      confSum += Math.max(0, Math.min(100, maxQ * 100 / MAX_Q));
      let best = 0;
      for (let i = 1; i < 4; i++) if (q[i] > q[best]) best = i;
      if (((hash >>> (best * 4)) & 0xF) === 0) wallStates++; // preferred action points at a wall
    }
    return {
      statesSeen,
      mappedPct: Math.min(100, Math.round(statesSeen * 100 / MAX_POSSIBLE_STATES)),
      avgConfidence: statesSeen ? Math.round(confSum / statesSeen) : 0,
      wallStates,
    };
  }

  /* --- full race -----------------------------------------------------------
     opts: { training, epsilon, enableDecay, raceEpsilons: Map(id->eps),
             maxTicks, seed, alpha, rewards }
     returns { rankings, ticks, snapshots, events, cars }                     */
  function simulateRace(track, entrants, opts = {}) {
    FINISHES = track.finishes;
    GOAL_XY = track.finishes.length ? [track.finishes[0].x, track.finishes[0].y] : [0, 0];
    const maxTicks = opts.maxTicks ?? MAX_TICKS;
    const seed = (opts.seed ?? 12345) >>> 0;
    const layout = track.layout;
    const starts = track.startingTiles;
    // D10 mirror: seeded start-slot shuffle, identical to QRaceEngine —
    // fixed slot assignment let start geometry decide races (measured).
    const perm = entrants.map((_, i) => i);
    for (let i = perm.length - 1; i > 0; i--) {
      const j = pseudoRandom(mixSeed(seed, (0x51075 + i) >>> 0), i + 1);
      [perm[i], perm[j]] = [perm[j], perm[i]];
    }
    const cars = entrants.map((e, i) => makeCar(e.id, e.brain, starts[perm[i] % starts.length]));
    const state = { cars, layout, finishAnnounced: new Set() };

    const snapshots = [cars.map(c => snapCar(c))];
    const allEvents = [];
    let tick = 0;
    while (tick < maxTicks && !cars.every(c => c.finished)) {
      const tcfg = {
        trainingMode: !!opts.training,
        epsilon: opts.epsilon ?? 0.9,
        enableDecay: opts.enableDecay ?? true,
        raceEpsilon: 0,
        intPct: opts.intPct,
      };
      // per-car race nerves (D5): resolved inside the tick via a per-car config
      const events = simulateTickPerCar(state, tcfg, opts.raceEpsilons, tick, maxTicks, seed);
      allEvents.push(events);
      snapshots.push(cars.map(c => snapCar(c)));
      tick++;
    }

    const rankings = calculateResults(cars, seed);
    if (opts.training) {
      applyQLearningUpdates(cars, rankings, opts.rewards ?? DEFAULT_REWARDS, track.fastestTickTime, opts.alpha);
    }
    return { rankings, ticks: tick, snapshots, events: allEvents, cars };
  }

  // wrapper allowing per-car raceEpsilon while sharing one tick implementation
  function simulateTickPerCar(state, tcfg, raceEpsilons, tickIndex, maxTicks, seed) {
    if (!raceEpsilons || tcfg.trainingMode) return simulateTick(state, tcfg, tickIndex, maxTicks, seed);
    // per-car strategy: temporarily patch config per car via cfg lookup
    const cars = state.cars, layout = state.layout;
    const events = [];
    for (const car of cars) car.hitWall = false;
    const wasStuck = cars.map(c => c.stuck);
    const actions = cars.map((car) => {
      if (car.finished || car.stuck) return 0;
      const eps = raceEpsilons.get(car.id) || 0;
      const strategy = makeStrategy({ trainingMode: false, raceEpsilon: eps }, tickIndex, maxTicks);
      const a = calculateCarAction(car, layout, strategy, tickIndex, seed);
      car.lastAction = a;
      return a;
    });
    const intended = cars.map((car, i) => {
      if (car.finished || car.stuck) return [car.x, car.y, false];
      return calculateNewPosition(car.x, car.y, actions[i], car.speed, layout);
    });
    const finalPos = intended.map(p => [p[0], p[1]]);
    const resolved = new Set();
    for (let i = 0; i < cars.length; i++) {
      if (cars[i].finished || resolved.has(i)) continue;
      for (let j = i + 1; j < cars.length; j++) {
        if (cars[j].finished || resolved.has(j)) continue;
        if (finalPos[i][0] === finalPos[j][0] && finalPos[i][1] === finalPos[j][1]) {
          const duel = rpsDuel(mixSeed(seed, tickIndex * 131 + i * 17 + j), cars[i], cars[j]);
          const loser = duel.winner === cars[i] ? j : i;
          finalPos[loser] = [cars[loser].x, cars[loser].y];
          resolved.add(i); resolved.add(j);
          events.push({ type: 'rps', winner: duel.winner.id, loser: cars[loser].id, throws: duel.throws });
        }
      }
    }
    cars.forEach((car, i) => {
      if (car.finished) return;
      const [nx, ny] = finalPos[i];
      const hitWall = (!wasStuck[i]) && intended[i][2];
      car.hitWall = hitWall;
      const prevTile = car.tile;
      applyTileEffects(car, nx, ny, layout);
      if (wasStuck[i]) car.stuck = false;
      if (hitWall) events.push({ type: 'bonk', car: car.id });
      if (car.tile.p.sticky && !prevTile.p.sticky) events.push({ type: 'goo', car: car.id });
      if (car.tile.p.speed > DEFAULT_SPEED && prevTile !== car.tile) events.push({ type: 'boost', car: car.id });
      if (car.finished && !state.finishAnnounced.has(car.id)) {
        state.finishAnnounced.add(car.id);
        events.push({ type: 'finish', car: car.id, steps: car.steps });
      }
    });
    return events;
  }

  function snapCar(c) {
    return { id: c.id, x: c.x, y: c.y, stuck: c.stuck, finished: c.finished, steps: c.steps, speed: c.speed, progress: c.tile.progress, hitWall: c.hitWall, lastAction: c.lastAction };
  }

  /* --- maze generator (game layer; the Rust track-manager takes hand-authored
         layouts, so this plays the role of a track author) -------------------
     Recursive backtracker on odd grid + braiding (loop creation) + goo/boost
     placement, then validated/BFS'd through the ported buildTrack().         */
  function generateMaze(cols, rows, seed, opts = {}) {
    const braid = opts.braid ?? 0.5;        // fraction of dead-ends opened up
    const gooCount = opts.goo ?? 3;
    const boostRuns = opts.boost ?? 2;
    let s = seed >>> 0;
    const rnd = () => ((s = (Math.imul(s, 1103515245) + 12345) >>> 0) / 4294967296);
    const ri = (n) => Math.floor(rnd() * n);

    if (cols % 2 === 0) cols++;
    if (rows % 2 === 0) rows++;
    const g = Array.from({ length: rows }, () => Array.from({ length: cols }, () => Tile.wall()));
    // carve with recursive backtracker over odd cells
    const stack = [[1, rows - 2]];
    g[rows - 2][1] = Tile.normal();
    const carveDirs = [[0, -2], [0, 2], [-2, 0], [2, 0]];
    while (stack.length) {
      const [cx, cy] = stack[stack.length - 1];
      const options = carveDirs
        .map(([dx, dy]) => [cx + dx, cy + dy, cx + dx / 2, cy + dy / 2])
        .filter(([nx, ny]) => nx > 0 && ny > 0 && nx < cols - 1 && ny < rows - 1 && g[ny][nx].wall);
      if (!options.length) { stack.pop(); continue; }
      const [nx, ny, wx, wy] = options[ri(options.length)];
      g[wy][wx] = Tile.normal();
      g[ny][nx] = Tile.normal();
      stack.push([nx, ny]);
    }
    // braid: open a fraction of dead ends to create loops (flow-friendly racing)
    for (let y = 1; y < rows - 1; y++) for (let x = 1; x < cols - 1; x++) {
      if (g[y][x].wall) continue;
      const walls = DIRS.filter(([dx, dy]) => g[y + dy][x + dx].wall);
      if (walls.length === 3 && rnd() < braid) {
        const openable = DIRS.filter(([dx, dy]) => {
          const nx = x + dx, ny = y + dy;
          return nx > 0 && ny > 0 && nx < cols - 1 && ny < rows - 1 && g[ny][nx].wall &&
            !(x + 2 * dx < 0 || y + 2 * dy < 0 || x + 2 * dx >= cols || y + 2 * dy >= rows) &&
            !g[y + 2 * dy][x + 2 * dx].wall;
        });
        if (openable.length) {
          const [dx, dy] = openable[ri(openable.length)];
          g[y + dy][x + dx] = Tile.normal();
        }
      }
    }
    // start pocket bottom-left: mark up to 4 open tiles as starts
    const startSeed = [1, rows - 2];
    const startTiles = [];
    const seen = new Set();
    const bfs = [startSeed];
    while (bfs.length && startTiles.length < 4) {
      const [x, y] = bfs.shift();
      const k = x + ',' + y;
      if (seen.has(k) || g[y][x].wall) continue;
      seen.add(k);
      startTiles.push([x, y]);
      for (const [dx, dy] of DIRS) bfs.push([x + dx, y + dy]);
    }
    for (const [x, y] of startTiles) g[y][x] = Tile.start();
    // finish top-right open tile
    let placedFinish = false;
    outer:
    for (let y = 1; y < rows - 1; y++) for (let x = cols - 2; x > 0; x--) {
      if (!g[y][x].wall && !g[y][x].start) { g[y][x] = Tile.finish(); placedFinish = true; break outer; }
    }
    if (!placedFinish) throw new Error('maze gen: nowhere to place finish');
    // goo on random open corridor tiles
    let placedGoo = 0, guard = 0;
    while (placedGoo < gooCount && guard++ < 500) {
      const x = 1 + ri(cols - 2), y = 1 + ri(rows - 2);
      const t = g[y][x];
      if (!t.wall && !t.start && !t.finish && !t.sticky && t.speed === 1) { g[y][x] = Tile.sticky(); placedGoo++; }
    }
    // boost pads at the head of straight runs of >= 3 open tiles
    let placedBoost = 0;
    guard = 0;
    while (placedBoost < boostRuns && guard++ < 800) {
      const x = 1 + ri(cols - 2), y = 1 + ri(rows - 2);
      const t = g[y][x];
      if (t.wall || t.start || t.finish || t.sticky || t.speed !== 1) continue;
      for (const [dx, dy] of [[1, 0], [0, 1]]) {
        const a = g[y + dy]?.[x + dx], b = g[y + 2 * dy]?.[x + 2 * dx], c = g[y + 3 * dy]?.[x + 3 * dx];
        if (a && b && c && !a.wall && !b.wall && !c.wall) {
          g[y][x] = Tile.boost(BOOST_SPEED);
          placedBoost++;
          break;
        }
      }
    }
    // paint on random open corridor tiles (D12) — opt-in, default 0 so legacy
    // maze RNG streams are byte-exact; placed last so boost/goo can't overwrite
    const paintCount = opts.paint ?? 0;
    let placedPaint = 0;
    guard = 0;
    while (placedPaint < paintCount && guard++ < 500) {
      const x = 1 + ri(cols - 2), y = 1 + ri(rows - 2);
      const t = g[y][x];
      if (!t.wall && !t.start && !t.finish && !t.sticky && !t.paint && t.speed === 1) {
        g[y][x] = Tile.paint(); placedPaint++;
      }
    }
    return g;
  }

  function _boostsOnLine(grid, count) {
    const h = grid.length, w = grid[0].length;
    const idx = (x, y) => y * w + x;
    const dist = new Array(w * h).fill(Infinity);
    const q = [];
    for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) if (grid[y][x].finish) { dist[idx(x,y)] = 0; q.push([x,y]); }
    for (let qi = 0; qi < q.length; qi++) {
      const [cx, cy] = q[qi];
      for (const [dx, dy] of DIRS) {
        const nx = cx + dx, ny = cy + dy;
        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
        if (grid[ny][nx].wall || dist[idx(nx,ny)] !== Infinity) continue;
        dist[idx(nx,ny)] = dist[idx(cx,cy)] + 1;
        q.push([nx, ny]);
      }
    }
    let bx = -1, by = -1, bd = Infinity;
    for (let y = 0; y < h; y++) for (let x = 0; x < w; x++)
      if (grid[y][x].start && dist[idx(x,y)] < bd) { bd = dist[idx(x,y)]; bx = x; by = y; }
    if (bx < 0) return;
    let placed = 0, lastDir = -1, run = 0, cx = bx, cy = by;
    for (let hops = 0; hops < w * h && placed < count; hops++) {
      if (dist[idx(cx,cy)] === 0) break;
      let best = -1, nbx = 0, nby = 0, nd = dist[idx(cx,cy)];
      for (let d = 0; d < 4; d++) {
        const nx = cx + DIRS[d][0], ny = cy + DIRS[d][1];
        if (nx < 0 || ny < 0 || nx >= w || ny >= h || grid[ny][nx].wall) continue;
        if (dist[idx(nx,ny)] < nd) { nd = dist[idx(nx,ny)]; best = d; nbx = nx; nby = ny; }
      }
      if (best < 0) break;
      run = (best === lastDir) ? run + 1 : 0;
      lastDir = best;
      const t = grid[cy][cx];
      if (run === 2 && !t.start && !t.finish && !t.sticky && t.speed === 1) {
        grid[cy][cx] = Tile.boost(DEFAULT_BOOST_SPEED); placed++; run = 0;
      }
      cx = nbx; cy = nby;
    }
  }

  // --- breeding crossover (mirror of QRaceEngine.breedBrains, QRaceEngine.sol:831) ---
  // Child = union of parents' Q-tables: coin-flip where both know a state, else
  // the sole parent's row; each row kept with p = inheritPct/100 (young-brain
  // discount) then mutated with p = mutatePct/100 (one action nudged +-10). The
  // keep-roll and mutation-roll use distinct salts (0xA11CE / 0xBEEF), exactly
  // like the contract, so the demo tells the same story as chain.
  function breedBrains(parentA, parentB, seed, mutatePct = 15, inheritPct = 40) {
    seed = seed >>> 0;
    const child = new Map();
    function inheritRows(from, other, flipVsOther) {
      for (const [h, qFrom] of from) {
        const inOther = other.has(h);
        if (!flipVsOther && inOther) continue;                    // pass 2: other already handled it in pass 1
        if (inheritPct < 100 &&
            pseudoRandom(mixSeed((seed ^ 0xA11CE) >>> 0, h), 100) >= inheritPct) continue;
        let q;
        if (flipVsOther && inOther) {
          q = (pseudoRandom(mixSeed(seed, h), 2) === 0 ? qFrom : other.get(h)).slice();
        } else {
          q = qFrom.slice();
        }
        const ms = mixSeed((seed ^ 0xBEEF) >>> 0, h);
        if (mutatePct > 0 && pseudoRandom(ms, 100) < mutatePct) {
          const a = pseudoRandom(ms >>> 8, 4);
          let v = q[a] + pseudoRandom(ms >>> 16, 21) - 10;
          if (v > 127) v = 127; if (v < -128) v = -128;
          q[a] = v;
        }
        child.set(h, q);
      }
    }
    inheritRows(parentA, parentB, true);   // A's states (coin-flip vs B)
    inheritRows(parentB, parentA, false);  // B-only states
    return child;
  }

  return {
    ALPHA, GAMMA, MAX_Q, MIN_Q, DEFAULT_SPEED, DEFAULT_BOOST_SPEED, MAX_TICKS,
    NUM_ACTIONS, DIRS, ACTION_NAMES, MAX_POSSIBLE_STATES, DEFAULT_REWARDS,
    pseudoRandom, mixSeed, Tile, buildTrack, generateStateHash, breedBrains,
    newBrain, serializeBrain, deserializeBrain,
    calculateCarAction, simulateRace, calculateResults, brainProgress,
    goalOctant, setStateMode(v) { STATE_MODE = v; }, get stateMode() { return STATE_MODE; },
    setRewardMode(v) { REWARD_MODE = v; }, get rewardMode() { return REWARD_MODE; },
    setBoostVisible(v) { BOOST_VISIBLE = v; },
    setBoostReward(v) { BOOST_REWARD = v; },
    setBoostSpeed(v) { BOOST_SPEED = v; },
    setShapeGamma(v) { SHAPE_GAMMA = v; },
    generateMaze,
  };
})();
if (typeof module !== 'undefined') module.exports = ENGINE;
