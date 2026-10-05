'use strict';
/* ============================================================================
   SCOPE NOTE (updated 2026-09-27): this file holds TWO engines.

   1) ENGINE.chain (bottom of file) — a BYTE-EXACT port of the on-chain engine:
      src/QRaceEngine.sol runRace + every mode it runs, src/TrackManager.sol
      (addTrack/addRealmTrack BFS incl. hurdle jump edges + fireable
      passability), src/TileTable.sol, src/QBrainLib.sol, and
      WorldRegistry.ModeCfgLib.applyMode. PORTED + VERIFIED byte-exact by the
      differential harness (test/DemoParity.t.sol dumps op-logs from the real
      contracts; test/demo-parity.js replays them here and compares replay
      bytes pbp/rps, RaceReplay modeFlags/ripenTicks, replayHash, ranks/steps,
      every per-mode readout, tabular Q rows, packed NN words, duel brains):
        - tabular brains, D5 nerves, D10 start shuffle, D12 opponentSense,
          D13 training-start rotation, D14 merit contention, D15 no-contact,
          D16 bo3 RPS, D17 Lane Blotto (duel bandits + records), meritTrace,
          noLearnMask, duelOnce, breedBrains (tabular + NN), resetBrain
        - NN kinds 1 (linear) / 2 (MLP Q8.8) / 3 (9-action strafe-fire+JUMP)
          / 4 (10-action +DODGE): keccak initModel (incl. the tail lanes),
          load/flush, activeFrom (Tier A/C + realm world channels + cone/
          hurdle/dodge senses), forward passes, TD training (full + masked
          nnTrainMask, masked alpha x8 / clamp x4, aligned kind-3 credit),
          legalMask9/10, PROMOTE 2->3 and 3->4, nnQRow/9/10 views
        - P2/P3: crates 0xF0 + nova 0xF1 (race-local intact overlay, contact +
          cone-fire smash, bit3), hurdles 0xE0 (bounce + JUMP), crateReward
          individual/team, deathmatch (dmHp, seed-rotated fire resolution,
          dodge/stun, hitReward/hitPenalty, dmStunNoHist)
        - L2: TileTable rows, PLOT 0xD0 state machine + ripen TIMER + flag-7
          sense + EV_HARVEST, CARRY item 0x90 / deposit 0xA0 + holding bit +
          EV_DELIVER, RAM shoves, DRAFT slipstream, reserved classes
          0x50..0xC0 road-clamped, ModeSpec/buildMode, EVENT_COUNT ranking
          (harvest + deliver), per-mode LastRace readouts (sticky per player,
          exactly like the storage slot)
      NOT ported: src/QBrainNet.sol (the frozen Stage-0 spike; the engine does
      not link it). Rerun: `forge test --offline --match-path
      test/DemoParity.t.sol && node test/demo-parity.js` (from q-racing/).

   2) ENGINE (legacy, below) — the Rust-port demo physics the demo's tier /
      daily / ghost / arena flows still race on: the shipped rival roster
      (rivals.js) was tuned on it. It is NOT chain-exact (D-list below: e.g.
      its RPS duel is a seeded best-of-3 coin, not the on-chain bandit/Blotto;
      no D13 rotation) and it is P2/P3/L2-FREE: Tile{} has no crate/hurdle/
      plot/item constructor and generateMaze never emits 0xF0/0xE0/0xD0/0x90/
      0xA0/0x50..0xC0. Do NOT hand the legacy ENGINE a creator track — route
      creator content to ENGINE.chain (demo/net-local.js does this for the
      Workshop: wsCheck/wsPublish/wsRace/getTrack(800+i)). Tabular brains are
      the same Map<hash,int8[4]> in both engines, so a pet races in either.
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

/* ============================================================================
   ENGINE.chain — BYTE-EXACT PORT of the on-chain engine (added 2026-09-27)
   ----------------------------------------------------------------------------
   A line-by-line JS twin of src/QRaceEngine.sol (runRace + every mode it can
   run), src/TrackManager.sol (addTrack/addRealmTrack BFS incl. hurdle jump
   edges), src/TileTable.sol (the default tile-class rows), src/QBrainLib.sol
   (NN kinds 1-4: init/load/flush/forward/TD/breed/promote) and
   WorldRegistry.ModeCfgLib.applyMode. Unlike the legacy ENGINE above (the
   Rust-port demo physics the shipped rival roster was tuned on), this core is
   held to BYTE-EXACT parity with Solidity by a differential harness:
       test/DemoParity.t.sol  (Solidity side: dumps op-logs + outputs to JSON)
       test/demo-parity.js    (node side: replays each op-log here, compares)
   Integer semantics mirror the EVM: uint32 seeds wrap (Math.imul/>>>0),
   int256 products/quotients run in BigInt where they can exceed 2^53,
   division truncates toward zero, >> on int256 is floor (SAR), and keccak256
   (initModel / NN breeding / replayHash / event topics) is a real Keccak-f.
   Storage is an in-memory object per createEngine() — the same mappings the
   contract keeps (qTable rows in first-sight order == qStates, rpsQ/blotQ,
   duel counters, brainKind/nnW/nnSeed, lastRace).
   ========================================================================== */
const QRACE_CHAIN = (() => {
  // ------------------------------------------------------------ keccak256
  const M64 = (1n << 64n) - 1n;
  const KRC = [
    0x0000000000000001n, 0x0000000000008082n, 0x800000000000808An, 0x8000000080008000n,
    0x000000000000808Bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
    0x000000000000008An, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000An,
    0x000000008000808Bn, 0x800000000000008Bn, 0x8000000000008089n, 0x8000000000008003n,
    0x8000000000008002n, 0x8000000000000080n, 0x000000000000800An, 0x800000008000000An,
    0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
  ];
  const KROT = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14];
  const KROTB = KROT.map(BigInt), KROTI = KROT.map(n => BigInt(64 - n));
  function keccakF(A) {
    const C = new Array(5), B = new Array(25);
    for (let r = 0; r < 24; r++) {
      for (let x = 0; x < 5; x++) C[x] = A[x] ^ A[x + 5] ^ A[x + 10] ^ A[x + 15] ^ A[x + 20];
      for (let x = 0; x < 5; x++) {
        const c1 = C[(x + 1) % 5];
        const d = C[(x + 4) % 5] ^ (((c1 << 1n) | (c1 >> 63n)) & M64);
        for (let y = 0; y < 25; y += 5) A[x + y] ^= d;
      }
      for (let x = 0; x < 5; x++) for (let y = 0; y < 5; y++) {
        const i = x + 5 * y, v = A[i];
        B[y + 5 * ((2 * x + 3 * y) % 5)] = KROT[i] === 0 ? v : (((v << KROTB[i]) | (v >> KROTI[i])) & M64);
      }
      for (let y = 0; y < 25; y += 5) for (let x = 0; x < 5; x++) {
        A[x + y] = B[x + y] ^ ((~B[((x + 1) % 5) + y] & M64) & B[((x + 2) % 5) + y]);
      }
      A[0] ^= KRC[r];
    }
  }
  function keccak256(bytes) {
    const rate = 136, len = bytes.length;
    const padded = new Uint8Array((Math.floor(len / rate) + 1) * rate);
    padded.set(bytes);
    padded[len] ^= 0x01;
    padded[padded.length - 1] ^= 0x80;
    const A = new Array(25).fill(0n);
    for (let off = 0; off < padded.length; off += rate) {
      for (let i = 0; i < rate / 8; i++) {
        let v = 0n;
        for (let b = 7; b >= 0; b--) v = (v << 8n) | BigInt(padded[off + i * 8 + b]);
        A[i] ^= v;
      }
      keccakF(A);
    }
    const out = new Uint8Array(32);
    for (let i = 0; i < 4; i++) {
      let v = A[i];
      for (let b = 0; b < 8; b++) { out[i * 8 + b] = Number(v & 0xFFn); v >>= 8n; }
    }
    return out;
  }
  const utf8 = (s) => (typeof TextEncoder !== 'undefined' ? new TextEncoder().encode(s)
    : Uint8Array.from(Buffer.from(s, 'utf8')));
  const toHex = (b) => '0x' + Array.from(b, x => x.toString(16).padStart(2, '0')).join('');
  const bytesToBig = (b) => { let v = 0n; for (const x of b) v = (v << 8n) | BigInt(x); return v; };
  const be32 = (v) => [(v >>> 24) & 0xFF, (v >>> 16) & 0xFF, (v >>> 8) & 0xFF, v & 0xFF];
  const be256 = (v) => { v = BigInt(v); const o = new Array(32); for (let i = 31; i >= 0; i--) { o[i] = Number(v & 0xFFn); v >>= 8n; } return o; };
  const keccakU256 = (arr) => bytesToBig(keccak256(Uint8Array.from(arr)));
  /** keccak256(abi.encode(bytes a, bytes b)) — LastRace.replayHash */
  function replayHash(pbp, rps) {
    const pad = (n) => Math.ceil(n / 32) * 32;
    const out = [];
    const push256 = (v) => { for (const x of be256(v)) out.push(x); };
    push256(64);
    push256(64 + 32 + pad(pbp.length));
    push256(pbp.length);
    for (let i = 0; i < pad(pbp.length); i++) out.push(i < pbp.length ? pbp[i] : 0);
    push256(rps.length);
    for (let i = 0; i < pad(rps.length); i++) out.push(i < rps.length ? rps[i] : 0);
    return toHex(keccak256(Uint8Array.from(out)));
  }

  // ------------------------------------------------ EVM integer helpers
  const u32 = (x) => x >>> 0;
  const idKey = (id) => BigInt(id).toString();
  /** Solidity signed division: truncates toward zero (BigInt already does). */
  const bdiv = (a, b) => a / b;
  /** exact trunc(a/b) for Number integers (|a| < 2^53, b > 0) */
  function idiv(a, b) {
    let q = Math.trunc(a / b);
    const r = a - q * b;
    if (a >= 0) { if (r < 0) q -= 1; else if (r >= b) q += 1; }
    else { if (r > 0) q += 1; else if (r <= -b) q -= 1; }
    return q;
  }
  const sar = (a, n) => Math.floor(a / Math.pow(2, n)); // int256 >> n, |a| < 2^53

  // RNG (QRaceEngine.pseudoRandom / mixSeed — exact u32 wrapping)
  function pseudoRandom(seed, modulus) {
    modulus = modulus >>> 0;
    if (modulus === 0) throw new Error('panic 0x12 (division by zero)');
    return ((Math.imul(1103515245, seed >>> 0) + 12345) >>> 0) % modulus;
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

  // -------------------------------------------------- TileTable (rows)
  const CRATE = 0xF0, NOVA_CRATE = 0xF1, HURDLE = 0xE0, PLOT = 0xD0;
  const PICKUP_ITEM = 0x90, BELT = 0xA0, BOULDER = 0x50, HAZARD = 0xC0;
  const TT = {
    fireable: (b) => b === CRATE || b === NOVA_CRATE,
    traversable: (b) => b === HURDLE,
    isPlot: (b) => b === PLOT,
    isPickupItem: (b) => b === PICKUP_ITEM,
    isDeposit: (b) => b === BELT,
    reservedClass: (b) => (b & 0x0F) === 0 && b >= BOULDER && b <= HAZARD,
    registerableClass: (b) => TT.fireable(b) || TT.traversable(b) || TT.isPlot(b) || TT.reservedClass(b),
    movementBlocking: (b) => ((b & 1) !== 0 && !TT.fireable(b)) || TT.traversable(b),
    isWall: (b) => (b & 1) !== 0,
    isSticky: (b) => (b & 2) !== 0,
    isFinish: (b) => (b & 4) !== 0,
    isStart: (b) => (b & 8) !== 0,
    speed: (b) => {
      if (TT.isPlot(b)) return 1;
      if (TT.reservedClass(b)) return 1;
      const s = b >> 4;
      return s === 0 ? 1 : s;
    },
    isPaint: (b) => (b >> 4) === 0,
  };
  const isCrate = TT.fireable, isHurdle = TT.traversable;

  // ---------------------------------------------- TrackManager.addTrack
  const MAX_TRACK_CELLS = 4096;
  function buildTrackBytes(w, h, tilesIn) {
    const tiles = Uint8Array.from(tilesIn);
    const n = w * h;
    if (w < 3 || h < 3 || tiles.length !== n) throw new Error('BadTrack: dims');
    if (n > MAX_TRACK_CELLS) throw new Error('BadTrack: track too large');
    const INF = 0xFFFF;
    const dist = new Uint16Array(n), queue = new Uint16Array(n);
    let head = 0, tail = 0;
    for (let i = 0; i < n; i++) {
      dist[i] = INF;
      if (TT.isFinish(tiles[i])) { dist[i] = 0; queue[tail++] = i; }
    }
    if (tail === 0) throw new Error('BadTrack: no finish');
    while (head < tail) {
      const cur = queue[head++];
      const cx = cur % w, cy = Math.floor(cur / w);
      const nd = (dist[cur] + 1) & 0xFFFF;
      for (let k = 0; k < 4; k++) {
        let dx = 0, dy = 0;
        if (k === 0) dy = -1; else if (k === 1) dy = 1; else if (k === 2) dx = -1; else dx = 1;
        const nx = cx + dx, ny = cy + dy;
        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
        const ni = ny * w + nx;
        const nb = tiles[ni];
        if (isHurdle(nb)) {
          const jx = cx + dx * 2, jy = cy + dy * 2;
          if (jx < 0 || jy < 0 || jx >= w || jy >= h) continue;
          const ji = jy * w + jx;
          if (TT.movementBlocking(tiles[ji]) || dist[ji] !== INF) continue;
          dist[ji] = nd; queue[tail++] = ji;
          continue;
        }
        if (TT.movementBlocking(nb) || dist[ni] !== INF) continue;
        dist[ni] = nd; queue[tail++] = ni;
      }
    }
    const starts = [];
    let minStart = INF, maxStart = 0;
    for (let i = 0; i < n; i++) {
      if (!TT.isStart(tiles[i])) continue;
      if (dist[i] === INF) throw new Error('BadTrack: start unreachable');
      if (dist[i] < minStart) minStart = dist[i];
      if (dist[i] > maxStart) maxStart = dist[i];
      starts.push(i % w, Math.floor(i / w));
    }
    if (!starts.length) throw new Error('BadTrack: no start');
    const progress = new Uint8Array(n);
    for (let i = 0; i < n; i++) {
      const p = (dist[i] === INF || dist[i] > minStart) ? 0 : minStart - dist[i];
      progress[i] = p > 255 ? 255 : p;
    }
    return { w, h, fastest: minStart, tiles, progress, starts: Uint8Array.from(starts),
             equidistantStarts: maxStart === minStart, ext: new Uint8Array(0), isRealm: false };
  }

  // ---------------------------------------------------------- QBrainLib
  const N_IN = 72, HID = 16;
  const LAYOUT = {
    1: { nParams: 292, nWords: 10, lanes: 32 },
    2: { nParams: 1236, nWords: 78, lanes: 16, out: 4, b1: 1152, w2: 1168, b2: 1232 },
    3: { nParams: 1321, nWords: 83, lanes: 16, out: 9, b1: 1152, w2: 1168, b2: 1312 },
    4: { nParams: 1338, nWords: 84, lanes: 16, out: 10, b1: 1152, w2: 1168, b2: 1328 },
  };
  const OFF_LB = 288, SUB = 256, STEP_CLAMP = 4, QSCALE_MLP = 16;
  const W1_VERB_LO = 28, W1_VERB_HI = 32, W1_DODGE_COL = 56;
  const EXT_TIERA = 1 << 26, EXT_TIERC = 1 << 27, EXT_DMTHREAT = 1 << 28;
  function paramsOf(kind) { const L = LAYOUT[kind]; if (!L) throw new Error('kind'); return L; }

  // word-lane helpers (packed brains are BigInt words, exactly as stored)
  function laneSet(words, p, bits, v) {
    const per = 256 / bits, wi = Math.floor(p / per), sh = BigInt((p % per) * bits);
    const mask = (1n << BigInt(bits)) - 1n;
    words[wi] = (words[wi] & ~(mask << sh)) | ((BigInt.asUintN(bits, BigInt(v))) << sh);
  }
  function initModel(words, kind, seed) {
    const L = paramsOf(kind);
    seed = seed >>> 0;
    while (words.length > L.nWords) words.pop();
    while (words.length < L.nWords) words.push(0n);
    for (let i = 0; i < L.nWords; i++) {
      const r = keccakU256([...be32(seed), kind & 0xFF, ...be256(i)]);
      let word = 0n;
      if (kind === 1) {
        for (let k = 0; k < 32; k++) {
          const v = Number((r >> BigInt(k * 8)) & 0x0Fn) - 8;
          word |= BigInt(v & 0xFF) << BigInt(k * 8);
        }
      } else {
        for (let k = 0; k < 16; k++) {
          const v = (Number((r >> BigInt(k * 8)) & 0x0Fn) - 8) * SUB;
          word |= BigInt(v & 0xFFFF) << BigInt(k * 16);
        }
      }
      words[i] = word;
    }
    if (kind === 1) {
      for (let p = OFF_LB; p < 292; p++) laneSet(words, p, 8, 0);
    } else {
      for (let p = L.b1; p < L.w2; p++) laneSet(words, p, 16, 0);
      for (let p = L.b2; p < L.nParams; p++) laneSet(words, p, 16, 0);
      for (let j = 0; j < HID; j++) {
        const dir = j % 4;
        const rr = keccakU256([...be32(seed), kind & 0xFF, 0xD1, ...be256(j)]);
        for (let f = 0; f < 7; f++) {
          const p = (dir * 7 + f) * HID + j;
          const v = ((Number((rr >> BigInt(f * 8)) & 0xFFn) % 32) - 16) * SUB;
          laneSet(words, p, 16, v);
        }
      }
      if (kind >= 3) {
        for (let j = 0; j < HID; j++) for (let a = 4; a < L.out; a++) laneSet(words, L.w2 + j * L.out + a, 16, 0);
      }
    }
    return words;
  }
  function loadModel(words, kind) {
    const L = paramsOf(kind);
    if (!words || words.length !== L.nWords) throw new Error('brain uninit');
    const bits = 256 / L.lanes;
    const m = new Array(L.nParams);
    let p = 0;
    for (let i = 0; i < L.nWords && p < L.nParams; i++) {
      let w = words[i];
      for (let k = 0; k < L.lanes && p < L.nParams; k++) {
        m[p++] = Number(BigInt.asIntN(bits, w));
        w >>= BigInt(bits);
      }
    }
    return m;
  }
  function flushModel(words, m, kind) {
    const L = paramsOf(kind);
    if (!words || words.length !== L.nWords) throw new Error('brain uninit');
    const bits = 256 / L.lanes, hi = 2 ** (bits - 1) - 1, lo = -(2 ** (bits - 1));
    let p = 0;
    for (let i = 0; i < L.nWords; i++) {
      let word = 0n;
      for (let k = 0; k < L.lanes && p < L.nParams; k++) {
        let v = m[p++];
        if (v > hi) v = hi;
        if (v < lo) v = lo;
        word |= BigInt.asUintN(bits, BigInt(v)) << BigInt(k * bits);
      }
      words[i] = word;
    }
  }
  // WORK / HOLD senses (QBrainLib.activeFromHash, 2026-09-30): route flag 7
  // decodes to the direction's Normal column + COL_WORK + d*4; hash bit 16
  // (the carry holding bit) lights W1_HOLD_COL.
  const FLAG_WORK = 7, COL_WORK = 59, W1_HOLD_COL = 57, HOLD_BIT = 1 << 16;
  function activeFromHash(hash) {
    const a = [];
    for (let d = 0; d < 4; d++) {
      const flag = (hash >>> (d * 4)) & 0xF;
      if (flag === FLAG_WORK) { a.push(d * 7 + 4); a.push(COL_WORK + d * 4); } else a.push(d * 7 + flag);
    }
    if ((hash & HOLD_BIT) !== 0) a.push(W1_HOLD_COL);
    return a;
  }
  function activeFrom(hash, ext) {
    ext = ext >>> 0;
    if (ext === 0) return activeFromHash(hash);
    const a = [];
    for (let d = 0; d < 4; d++) {
      const flag = (hash >>> (d * 4)) & 0xF;
      if (flag === FLAG_WORK) { a.push(d * 7 + 4); a.push(COL_WORK + d * 4); } else a.push(d * 7 + flag);
      if ((ext & EXT_TIERA) !== 0 && flag !== 0) a.push(36 + d * 4 + ((ext >>> (d * 2)) & 3));
      if ((ext & (1 << (10 + d * 2))) !== 0) a.push(28 + d * 2);
      if ((ext & (1 << (11 + d * 2))) !== 0) a.push(28 + d * 2 + 1);
      if ((ext & EXT_TIERC) !== 0 && flag === 5) a.push(56 + d * 4 + ((ext >>> (18 + d * 2)) & 3));
    }
    if ((ext & EXT_TIERA) !== 0) a.push(52 + ((ext >>> 8) & 3));
    if ((ext & EXT_DMTHREAT) !== 0) a.push(W1_DODGE_COL);
    if ((hash & HOLD_BIT) !== 0) {
      const dup = (ext & EXT_TIERC) !== 0 && (hash & 0xF) === 5 && ((ext >>> 18) & 3) === 1;
      if (!dup) a.push(W1_HOLD_COL);
    }
    return a;
  }
  function forwardLinear(m, active) {
    const q = [m[OFF_LB], m[OFF_LB + 1], m[OFF_LB + 2], m[OFF_LB + 3]];
    for (const c of active) { const r = c * 4; q[0] += m[r]; q[1] += m[r + 1]; q[2] += m[r + 2]; q[3] += m[r + 3]; }
    return q;
  }
  /** forwardMLP / forwardMLP9 / forwardMLP10 (identical Q8.8 math, kind layout) */
  function forwardMLPk(m, active, kind) {
    const L = LAYOUT[kind];
    const h = new Array(HID);
    for (let j = 0; j < HID; j++) h[j] = m[L.b1 + j];
    for (const c of active) { const r = c * HID; for (let j = 0; j < HID; j++) h[j] += m[r + j]; }
    for (let j = 0; j < HID; j++) if (h[j] < 0) h[j] = Math.trunc(h[j] / 8);
    const q = new Array(L.out);
    for (let a = 0; a < L.out; a++) {
      let acc = 0;
      for (let j = 0; j < HID; j++) acc += m[L.w2 + j * L.out + a] * h[j];
      q[a] = sar(acc, 15) + m[L.b2 + a];
    }
    return { q, h };
  }
  /** toQRow / toQRow9 / toQRow10: adaptive relative quantization over legal cols */
  function toQRow(qu, legal) {
    const n = qu.length;
    let mx = -Infinity, mn = Infinity;
    for (let a = 0; a < n; a++) {
      if ((legal & (1 << a)) === 0) continue;
      if (qu[a] > mx) mx = qu[a];
      if (qu[a] < mn) mn = qu[a];
    }
    const span = mx - mn;
    const step = span > 255 ? idiv(span + 254, 255) : 1;
    const q = new Array(n);
    for (let a = 0; a < n; a++) {
      if ((legal & (1 << a)) === 0) { q[a] = -128; continue; }
      const d = idiv(mx - qu[a], step);
      q[a] = 127 - (d > 255 ? 255 : d);
    }
    return q;
  }
  function bump(m, idx, step) {               // linear int8 lanes
    if (step > 4n) step = 4n; else if (step < -4n) step = -4n;
    let v = m[idx] + Number(step);
    if (v > 127) v = 127; else if (v < -128) v = -128;
    m[idx] = v;
  }
  function bump16c(m, idx, step, clampQ) {    // Q8.8 lanes (clampQ BigInt)
    if (step > clampQ) step = clampQ; else if (step < -clampQ) step = -clampQ;
    let v = m[idx] + Number(step);
    if (v > 32767) v = 32767; else if (v < -32768) v = -32768;
    m[idx] = v;
  }
  const GAMMA = 900000n, PPM = 1000000n;
  function trainStepLinear(m, active, action, reward, terminal, nextActive, alphaPpm) {
    let target = BigInt(reward);
    if (!terminal) {
      const qn = forwardLinear(m, nextActive);
      let mx = qn[0];
      for (let a = 1; a < 4; a++) if (qn[a] > mx) mx = qn[a];
      target += bdiv(GAMMA * BigInt(mx), PPM);
    }
    const q = forwardLinear(m, active);
    const upd = bdiv(BigInt(alphaPpm) * (target - BigInt(q[action])), PPM);
    for (const c of active) bump(m, c * 4 + action, upd);
  }
  /** QBrainLib.returnStep: the realised return's reverse-pass step at the TD target's scale */
  function returnStep(reward, terminal, retNext) {
    const r = BigInt(reward) * BigInt(QSCALE_MLP * SUB);
    return terminal ? r : r + bdiv(GAMMA * retNext, PPM);
  }
  /** trainStepMLP (kind 2) / trainStepMLP9 (kind 3) / trainStepMLP10 (kind 4).
   *  `ret` (kind 3 only): the realised return — a masked-in JUMP step's target is
   *  max(TD target, ret) (QBrainLib.trainStepMLP9 LOWER-BOUND JUMP TARGET, 2026-10-03). */
  function trainStepMLPk(m, active, action, reward, terminal, nextActive, alphaPpm, mask, kind, ret) {
    const L = LAYOUT[kind];
    let target = BigInt(reward) * BigInt(QSCALE_MLP * SUB);
    if (!terminal) {
      const { q } = forwardMLPk(m, nextActive, kind);
      let mx = q[0];
      for (let a = 1; a < L.out; a++) if (q[a] > mx) mx = q[a];
      target += bdiv(GAMMA * BigInt(mx), PPM);
    }
    const { q, h } = forwardMLPk(m, active, kind);
    if (mask !== 0 && (mask & (1 << action)) === 0) {
      // QBrainLib._senseRowsOnly (kind 3, 2026-09-30): a frozen action's TD error
      // trains ONLY the verb-sense W1 rows (active only at verb states)
      if (kind === 3 && active.some(c => c >= W1_VERB_LO && c <= W1_VERB_HI)) {
        const alpha = BigInt(alphaPpm), delta = target - BigInt(q[action]), clampQ = BigInt(4 * STEP_CLAMP * SUB);
        for (let j = 0; j < HID; j++) {
          const w2 = BigInt(m[L.w2 + j * L.out + action]);
          let vupd = bdiv(8n * (alpha * ((delta * w2) >> 11n)), PPM);
          if (h[j] <= 0) vupd = bdiv(vupd, 8n);
          if (vupd === 0n) continue;
          for (const c of active) if (c >= W1_VERB_LO && c <= W1_VERB_HI) bump16c(m, c * HID + j, vupd, clampQ);
        }
      }
      return;
    }
    const frozen = mask !== 0;
    if (kind === 3 && frozen && action === 8 && ret > target) target = ret;   // lower-bound JUMP target
    const alpha = BigInt(alphaPpm);
    const delta = target - BigInt(q[action]);
    let upd = bdiv(alpha * delta, PPM);
    const legacyClamp = BigInt(STEP_CLAMP * SUB);
    let clampQ = legacyClamp;
    if (kind >= 3) {
      if (frozen) upd *= 8n;
      clampQ = frozen ? BigInt(4 * STEP_CLAMP * SUB) : legacyClamp;
    }
    for (let j = 0; j < HID; j++) {
      const w2Idx = L.w2 + j * L.out + action;
      const w2 = BigInt(m[w2Idx]);
      const hj = BigInt(h[j]);
      bump16c(m, w2Idx, (upd * hj) >> 15n, clampQ);
      if (frozen) {
        if (kind === 2) continue;
        let vupd = bdiv(8n * (alpha * ((delta * w2) >> 11n)), PPM);
        if (h[j] <= 0) vupd = bdiv(vupd, 8n);
        if (vupd === 0n) continue;
        for (const c of active) {
          if ((c >= W1_VERB_LO && c <= W1_VERB_HI) || (kind === 4 && c === W1_DODGE_COL)) {
            bump16c(m, c * HID + j, vupd, clampQ);
          }
        }
        continue;
      }
      let hupd = bdiv(alpha * ((delta * w2) >> 11n), PPM);
      if (h[j] <= 0) hupd = bdiv(hupd, 8n);
      if (hupd === 0n) continue;
      for (const c of active) bump16c(m, c * HID + j, hupd, legacyClamp);
    }
  }
  function kRoll(seed, salt, n) {
    const r = keccakU256([...be32(seed >>> 0), ...be32(salt >>> 0)]);
    return Number(r & 0xFFFFFFFFn) % n;
  }
  function kMutate(m, base, span, seed, salt, mutatePct, sub) {
    if (mutatePct === 0) return;
    const ms = Number(keccakU256([...be32((seed ^ 0xBEEF) >>> 0), ...be32(salt >>> 0)]) & 0xFFFFFFFFn);
    if (ms % 100 >= mutatePct) return;
    const idx = base + ((ms >>> 8) % span);
    let v = m[idx] + (((ms >>> 16) % 21) - 10) * sub;
    const hi = sub === 1 ? 127 : 32767, lo = sub === 1 ? -128 : -32768;
    if (v > hi) v = hi; else if (v < lo) v = lo;
    m[idx] = v;
  }
  function nnBreed(a, b, kind, seed, mutatePct) {
    seed = seed >>> 0;
    if (kind === 1) {
      const child = new Array(292).fill(0);
      for (let i = 0; i < N_IN; i++) {
        const src = kRoll(seed, i, 2) === 0 ? a : b;
        for (let k = 0; k < 4; k++) child[i * 4 + k] = src[i * 4 + k];
        kMutate(child, i * 4, 4, seed, i, mutatePct, 1);
      }
      for (let k = 0; k < 4; k++) child[OFF_LB + k] = (kRoll(seed, 1000 + k, 2) === 0 ? a : b)[OFF_LB + k];
      return child;
    }
    const L = LAYOUT[kind];
    const child = new Array(L.nParams).fill(0);
    for (let j = 0; j < HID; j++) {
      const src = kRoll(seed, j, 2) === 0 ? a : b;
      for (let i = 0; i < N_IN; i++) child[i * HID + j] = src[i * HID + j];
      child[L.b1 + j] = src[L.b1 + j];
      for (let k = 0; k < L.out; k++) child[L.w2 + j * L.out + k] = src[L.w2 + j * L.out + k];
      kMutate(child, L.w2 + j * L.out, L.out, seed, 100 + j, mutatePct, SUB);
    }
    for (let k = 0; k < L.out; k++) child[L.b2 + k] = (kRoll(seed, 2000 + k, 2) === 0 ? a : b)[L.b2 + k];
    return child;
  }
  function promoteModel(src, fromKind) {
    const S = LAYOUT[fromKind], D = LAYOUT[fromKind + 1];
    const dst = new Array(D.nParams).fill(0);
    for (let i = 0; i < S.b1; i++) dst[i] = src[i];
    for (let j = 0; j < HID; j++) for (let a = 0; a < S.out; a++) dst[D.w2 + j * D.out + a] = src[S.w2 + j * S.out + a];
    return dst;
  }

  // ------------------------------------------------ ModeSpec / RaceCfg
  const WIN_FINISH_ORDER = 0, WIN_ELIMINATION = 1, WIN_EVENT_COUNT = 2;
  const EV_SMASH = 0, EV_HIT = 1, EV_HARVEST = 2, EV_DELIVER = 3;
  const PAYEE_ACTOR = 0, PAYEE_TEAM = 1;
  const DEFAULT_RIPEN_TICKS = 3, MAX_TICKS = 100, MAX_RACE_TICKS_BOUND = 100, DEFAULT_ALPHA_PPM = 100000;
  const SHOOT_RANGE = 3;
  const CARRY_HOLD_BIT = 1 << 16;
  const P_UNTENDED = 0, P_TENDED = 1, P_RIPE = 2, P_HARVESTED = 3;
  const CFG_DEFAULTS = {
    training: false, epsPct: 0, decay: false, raceEps: [], maxTicks: 0, seed: 0, alphaPpm: 0,
    tierTag: 0, opponentSense: false, contentionMode: 0, noContactTiles: 0, bo3Duels: false,
    duelGame: 0, meritTrace: false, noLearnMask: 0, nnExtInputs: false, nnTrainMask: 0,
    crateReward: 0, crateRewardTeam: false, dmHp: 0, hitReward: 0, hitPenalty: 0, dmStunNoHist: false,
    harvestReward: 0, harvestRewardTeam: false, ripenTicks: 0, winCond: 0, winEventClass: 0,
    winEventTeam: false, ramEnabled: false, carryEnabled: false, deliverReward: 0,
    deliverRewardTeam: false, draftEnabled: false,
  };
  function normCfg(c) {
    const o = Object.assign({}, CFG_DEFAULTS, c || {});
    o.raceEps = Array.from(o.raceEps || []);
    o.seed = o.seed >>> 0;
    return o;
  }
  /** WorldRegistry ModeCfgLib.applyMode — a creator ModeSpec onto a RaceCfg */
  function applyMode(cfg, m) {
    cfg = normCfg(cfg);
    m = m || {};
    if ((m.winCondition | 0) === 1) cfg.dmHp = m.carHp | 0;
    else if ((m.winCondition | 0) === 2) {
      cfg.winCond = 2; cfg.winEventClass = m.winEventClass | 0; cfg.winEventTeam = !!m.winEventTeam;
    }
    cfg.crateReward = m.smashReward | 0; cfg.crateRewardTeam = !!m.smashTeam;
    cfg.hitReward = m.hitReward | 0; cfg.hitPenalty = m.hitPenalty | 0;
    cfg.harvestReward = m.harvestReward | 0; cfg.harvestRewardTeam = !!m.harvestTeam;
    cfg.ripenTicks = m.ripenTicks | 0;
    cfg.carryEnabled = !!m.carryEnabled; cfg.deliverReward = m.deliverReward | 0;
    cfg.deliverRewardTeam = !!m.deliverTeam;
    return cfg;
  }
  function buildMode(cfg) {
    const dm = cfg.dmHp > 0;
    const m = { winCondition: 0, winEventClass: 0, winTeamSum: false };
    if (cfg.winCond === WIN_EVENT_COUNT) {
      m.winCondition = WIN_EVENT_COUNT; m.winEventClass = cfg.winEventClass; m.winTeamSum = !!cfg.winEventTeam;
    } else m.winCondition = dm ? WIN_ELIMINATION : WIN_FINISH_ORDER;
    m.carHp = cfg.dmHp;
    m.entityFireRow = dm;
    m.smashReward = cfg.crateReward; m.smashPayee = cfg.crateRewardTeam ? PAYEE_TEAM : PAYEE_ACTOR;
    m.hitReward = cfg.hitReward; m.hitPayee = PAYEE_ACTOR; m.hitPenalty = cfg.hitPenalty;
    m.ripenTicks = cfg.ripenTicks === 0 ? DEFAULT_RIPEN_TICKS : cfg.ripenTicks;
    m.harvestReward = cfg.harvestReward; m.harvestPayee = cfg.harvestRewardTeam ? PAYEE_TEAM : PAYEE_ACTOR;
    m.ramEnabled = !!cfg.ramEnabled;
    m.carryEnabled = !!cfg.carryEnabled; m.deliverReward = cfg.deliverReward;
    m.deliverPayee = cfg.deliverRewardTeam ? PAYEE_TEAM : PAYEE_ACTOR;
    m.draftEnabled = !!cfg.draftEnabled;
    return m;
  }
  const replayModeFlags = (m) => (m.carryEnabled ? 1 : 0) | (m.ramEnabled ? 2 : 0) | (m.draftEnabled ? 4 : 0);

  // ------------------------------------------------------ track helpers
  function dirDelta(k) {
    if (k === 0) return [0, -1];
    if (k === 1) return [0, 1];
    if (k === 2) return [-1, 0];
    if (k === 3) return [1, 0];
    return [0, 0];
  }
  const inBounds = (t, x, y) => x >= 0 && y >= 0 && x < t.w && y < t.h;
  const tileByte = (t, x, y) => t.tiles[y * t.w + x];
  const progressAt = (t, x, y) => t.progress[y * t.w + x];
  const leftOf = (hd) => (hd === 0 ? 2 : hd === 1 ? 3 : hd === 2 ? 1 : 0);
  const rightOf = (hd) => (hd === 0 ? 3 : hd === 1 ? 2 : hd === 2 ? 0 : 1);

  /** QRaceEngine.stateHash — the position-only canonical observation */
  function stateHash(t, x, y, speed) {
    let key = 0;
    for (let i = 0; i < 4; i++) {
      const [dx, dy] = dirDelta(i);
      const tx = x + dx * speed, ty = y + dy * speed;
      let flag;
      if (!inBounds(t, tx, ty)) flag = 0;
      else {
        const b = tileByte(t, tx, ty);
        if (isCrate(b)) flag = 0;
        else if (isHurdle(b)) flag = 0;
        else if (TT.isWall(b)) flag = 0;
        else if (TT.isSticky(b)) flag = 1;
        else if (TT.speed(b) >= 3) flag = 2;
        else if (TT.isFinish(b)) flag = 3;
        else if (TT.isPaint(b)) flag = 6;
        else flag = 4;
      }
      key |= flag << (i * 4);
    }
    return key >>> 0;
  }
  const setNib = (key, i, v) => ((key & ~(0xF << (i * 4))) | (v << (i * 4))) >>> 0;

  // --------------------------------------------------------- the engine
  const SCRIPTED_KIND = 255;   // QRaceBase.SCRIPTED_KIND
  const SCRIPT_SEP = 0xFF;     // script moves | 0xFF | per-round duel stream
  function createEngine() {
    const E = {
      tracks: [],
      qTables: new Map(),   // idKey -> Map(hash -> int8[4]); insertion order == qStates
      rpsQ: new Map(), blotQ: new Map(),
      rpsWins: new Map(), rpsLosses: new Map(), rpsDraws: new Map(),
      brainKind: new Map(), nnW: new Map(), nnSeed: new Map(),
      lastRace: new Map(),
      events: [],           // RaceReplay logs, newest last
      scripts: new Map(),   // SCRIPTED cars (kind 255): idKey -> Uint8Array script
    };
    const qTableOf = (id) => {
      const k = idKey(id);
      let t = E.qTables.get(k);
      if (!t) { t = new Map(); E.qTables.set(k, t); }
      return t;
    };
    const kindOf = (id) => E.brainKind.get(idKey(id)) || 0;
    const cnt = (map, id) => { const k = idKey(id); map.set(k, (map.get(k) || 0) + 1); };
    function rpsRow(id, state) {
      const k = idKey(id);
      let t = E.rpsQ.get(k);
      if (!t) { t = new Map(); E.rpsQ.set(k, t); }
      if (!t.has(state)) t.set(state, [0, 0, 0]);
      return t.get(state);
    }
    function blotRow(id, state) {
      const k = idKey(id);
      let t = E.blotQ.get(k);
      if (!t) { t = new Map(); E.blotQ.set(k, t); }
      if (!t.has(state)) t.set(state, [0, 0, 0, 0, 0, 0, 0, 0]);
      return t.get(state);
    }

    // ---------------- tracks
    E.addTrack = (w, h, tiles) => { const t = buildTrackBytes(w, h, tiles); E.tracks.push(t); return E.tracks.length - 1; };
    E.addRealmTrack = (w, h, tiles, extPlane) => {
      if (extPlane.length !== w * h * 2) throw new Error('BadTrack: ext plane dims');
      const id = E.addTrack(w, h, tiles);
      E.tracks[id].ext = Uint8Array.from(extPlane);
      E.tracks[id].isRealm = true;
      return id;
    };
    E.getTrack = (id) => { const t = E.tracks[id]; if (!t) throw new Error('no track'); return t; };

    // ---------------- observation
    function raceStateHash(s, ci) {
      const car = s.cars[ci];
      let key = stateHash(s.trk, car.x, car.y, car.speed);
      if (s.crateIntact.length !== 0) {
        for (let i = 0; i < 4; i++) {
          const [dx, dy] = dirDelta(i);
          const tx = car.x + dx * car.speed, ty = car.y + dy * car.speed;
          if (!inBounds(s.trk, tx, ty)) continue;
          const cell = ty * s.trk.w + tx;
          if (isCrate(s.trk.tiles[cell]) && s.crateIntact[cell] === 0) key = setNib(key, i, 4);
        }
      }
      if (s.plotState.length !== 0) {
        for (let i = 0; i < 4; i++) {
          const [dx, dy] = dirDelta(i);
          const tx = car.x + dx * car.speed, ty = car.y + dy * car.speed;
          if (!inBounds(s.trk, tx, ty)) continue;
          const cell = ty * s.trk.w + tx;
          if (TT.isPlot(s.trk.tiles[cell])) {
            const st = plotStateAt(s, cell);
            if (st === P_UNTENDED || st === P_RIPE) key = setNib(key, i, 7);
          }
        }
      }
      if (s.mode.carryEnabled) {
        const holding = car.carrying;
        const layer = itemLayer(s, ci);
        for (let i = 0; i < 4; i++) {
          const [dx, dy] = dirDelta(i);
          const tx = car.x + dx * car.speed, ty = car.y + dy * car.speed;
          if (!inBounds(s.trk, tx, ty)) continue;
          const cell = ty * s.trk.w + tx;
          const cb = s.trk.tiles[cell];
          const target = holding ? TT.isDeposit(cb)
            : (TT.isPickupItem(cb) && s.itemPresent.length !== 0 && s.itemPresent[layer + cell] !== 0);
          if (target) key = setNib(key, i, 7);
        }
        if (holding) key = (key | CARRY_HOLD_BIT) >>> 0;
      }
      if (!s.cfg.opponentSense) return key;
      for (let i = 0; i < 4; i++) {
        if (((key >>> (i * 4)) & 0xF) === 0) continue;
        const [dx, dy] = dirDelta(i);
        const tx = car.x + dx * car.speed, ty = car.y + dy * car.speed;
        for (let j = 0; j < s.cars.length; j++) {
          if (j === ci || s.cars[j].finished) continue;
          if (s.cars[j].x === tx && s.cars[j].y === ty) { key = setNib(key, i, 5); break; }
        }
      }
      return key >>> 0;
    }
    function plotStateAt(s, cell) {
      const raw = s.plotState[cell];
      if (raw === P_TENDED && s.tick >= s.plotTendTick[cell] + s.mode.ripenTicks) return P_RIPE;
      return raw;
    }
    /** QRulesV1.itemLayer: car ci's layer offset in a per-car item overlay */
    function itemLayer(s, ci) {
      const tn = s.trk.tiles.length;
      return s.itemPresent.length > tn ? ci * tn : 0;
    }
    /** QRulesV1.fieldDone (2026-10-03): every plot of the (shared) field harvested */
    function fieldDone(s) {
      const tn = s.trk.tiles.length;
      for (let c = 0; c < tn; c++) if (TT.isPlot(s.trk.tiles[c]) && s.plotState[c] !== P_HARVESTED) return false;
      return true;
    }
    /** QRulesV1.itemsLeft: un-picked items in car ci's layer */
    function itemsLeft(s, ci) {
      const tn = s.trk.tiles.length, off = itemLayer(s, ci);
      let k = 0;
      for (let c = 0; c < tn; c++) if (s.itemPresent[off + c] !== 0) k++;
      return k;
    }
    function nnObserve(s, ci) {
      const car = s.cars[ci];
      const tierA = s.cfg.nnExtInputs, tierC = s.cfg.nnExtInputs && s.cfg.opponentSense;
      const world = s.trk.ext.length !== 0;
      if (!tierA && !tierC && !world) return 0;
      let ext = 0;
      for (let i = 0; i < 4; i++) {
        const [dx, dy] = dirDelta(i);
        const sx = car.x + dx * car.speed, sy = car.y + dy * car.speed;
        if (!inBounds(s.trk, sx, sy)) continue;
        const cell = sy * s.trk.w + sx;
        if (tierA) {
          const b = s.trk.tiles[cell];
          if (!isCrate(b) && !isHurdle(b) && !TT.isPlot(b) && !TT.isWall(b)) {
            const sp = TT.speed(b);
            ext |= (sp >= 4 ? 3 : sp - 1) << (i * 2);
          }
        }
        if (world) {
          if (s.trk.ext[cell * 2] !== 0) ext |= 1 << (10 + i * 2);
          if (s.trk.ext[cell * 2 + 1] !== 0) ext |= 1 << (11 + i * 2);
        }
        if (tierC) {
          for (let j = 0; j < s.cars.length; j++) {
            if (j === ci || s.cars[j].finished) continue;
            if (s.cars[j].x === sx && s.cars[j].y === sy) {
              const osp = s.cars[j].speed;
              ext |= (osp >= 4 ? 3 : osp - 1) << (18 + i * 2);
              break;
            }
          }
        }
      }
      if (tierA) {
        const mysp = car.speed;
        ext |= (mysp >= 4 ? 3 : mysp - 1) << 8;
        ext |= EXT_TIERA;
      }
      if (tierC) ext |= EXT_TIERC;
      if (tierA && !world && (car.kind === 3 || car.kind === 4)) {
        if (car.kind === 4 && s.mode.entityFireRow && threatened(s, ci)) ext |= EXT_DMTHREAT;
        if (s.mode.entityFireRow) {
          const cd = coneTargetDm(s, ci);
          if (cd.found) ext |= 1 << (9 + cd.range);
          else if (s.crateIntact.length !== 0) {
            const ct = coneTarget(s, car.x, car.y, car.heading);
            if (ct.found) ext |= 1 << (9 + ct.range);
          }
        } else if (s.crateIntact.length !== 0) {
          const ct = coneTarget(s, car.x, car.y, car.heading);
          if (ct.found) ext |= 1 << (9 + ct.range);
        }
        const [hdx, hdy] = dirDelta(car.heading);
        const h1x = car.x + hdx, h1y = car.y + hdy;
        if (inBounds(s.trk, h1x, h1y) && isHurdle(s.trk.tiles[h1y * s.trk.w + h1x])) ext |= 1 << 13;
        const h2x = car.x + hdx * 2, h2y = car.y + hdy * 2;
        if (inBounds(s.trk, h2x, h2y) && isHurdle(s.trk.tiles[h2y * s.trk.w + h2x])) ext |= 1 << 14;
      }
      return ext >>> 0;
    }

    // ---------------- action choice
    function cacheFind(car, hash) {
      for (let i = 0; i < car.cacheLen; i++) if (car.cacheHash[i] === hash) return i;
      return -1;
    }
    function cacheFindNN(car, hash, ext) {
      for (let i = 0; i < car.cacheLen; i++) if (car.cacheHash[i] === hash && car.cacheExt[i] === ext) return i;
      return -1;
    }
    function cachePush(car, hash, q, ext) {
      if (car.cacheLen >= car.cacheCap) throw new Error('panic 0x32 (cache overflow)');
      car.cacheHash[car.cacheLen] = hash;
      car.cacheQ[car.cacheLen] = q;
      if (ext !== undefined) car.cacheExt[car.cacheLen] = ext;
      car.cacheLen++;
    }
    function bestTie(q, seed) {
      const ties = [0, 0, 0, 0];
      let count = 1, best = q[0];
      for (let i = 1; i < 4; i++) {
        if (q[i] > best) { best = q[i]; ties[0] = i; count = 1; }
        else if (q[i] === best) ties[count++] = i;
      }
      if (count === 1) return ties[0];
      return ties[pseudoRandom(seed, count)];
    }
    function epsPick(q, seed, threshold, tieOff) {
      if (pseudoRandom(seed, 100) < threshold) return pseudoRandom(u32(seed + 1), 4);
      return bestTie(q, u32(seed + tieOff));
    }
    function bestTieN(q, seed, legal, n) {
      const ties = new Array(n).fill(0);
      let count = 0, best = 0;
      for (let i = 0; i < n; i++) {
        if ((legal & (1 << i)) === 0) continue;
        if (count === 0 || q[i] > best) { best = q[i]; ties[0] = i; count = 1; }
        else if (q[i] === best) ties[count++] = i;
      }
      if (count === 1) return ties[0];
      return ties[pseudoRandom(seed, count)];
    }
    function epsPickN(q, seed, threshold, tieOff, legal, focus, n) {
      if (pseudoRandom(seed, 100) < threshold) {
        let pool = legal, drawSeed = u32(seed + 1);
        if (focus !== 0) { pool = focus; drawSeed = u32(seed + 5); }
        let cntp = 0;
        for (let i = 0; i < n; i++) if ((pool & (1 << i)) !== 0) cntp++;
        let r = pseudoRandom(drawSeed, cntp);
        for (let i = 0; i < n; i++) {
          if ((pool & (1 << i)) === 0) continue;
          if (r === 0) return i;
          r--;
        }
      }
      return bestTieN(q, u32(seed + tieOff), legal, n);
    }
    function decayThreshold(s) {
      return s.cfg.epsPct - Math.floor(((s.cfg.epsPct - 1) * s.tick) / s.cfg.maxTicks);
    }
    function chooseAction(s, ci) {
      const car = s.cars[ci];
      if (car.kind === SCRIPTED_KIND) {
        // QRulesV1.chooseAction: action t is script[t] (no epsilon, no brain,
        // no seed); the first action outside this tick's legal set is recorded
        // for validateScript and still executes deterministically.
        const a = car.script[s.tick];
        if (s.scriptBad === 0 && (a > 9 || ((legalMask10(s, ci) >> a) & 1) === 0)) s.scriptBad = s.tick + 1;
        return a;
      }
      const carIdU32 = Number(car.id % 0xFFFFFFFFn);
      const baseSeed = Math.imul(s.cfg.seed, u32(carIdU32 + s.tick)) >>> 0;
      const hash = raceStateHash(s, ci);
      const seed = mixSeed(baseSeed, hash);
      if (car.kind === 3 || car.kind === 4) {
        const n = car.kind === 3 ? 9 : 10;
        const legal = car.kind === 3 ? legalMask9(s, ci) : legalMask10(s, ci);
        const extN = nnObserve(s, ci);
        const { q: qu } = forwardMLPk(car.model, activeFrom(hash, extN), car.kind);
        const q = toQRow(qu, legal);
        if (s.cfg.training) {
          const focus = s.cfg.nnTrainMask & legal;
          if (s.cfg.epsPct === 0) return bestTieN(q, seed, legal, n);
          if (s.cfg.decay && s.tick > 0 && s.cfg.maxTicks > 0) return epsPickN(q, seed, decayThreshold(s), 3, legal, focus, n);
          return epsPickN(q, seed, s.cfg.epsPct, 2, legal, focus, n);
        }
        const e = ci < s.cfg.raceEps.length ? s.cfg.raceEps[ci] : 0;
        if (e > 0) return epsPickN(q, seed, e, 2, legal, 0, n);
        return bestTieN(q, seed, legal, n);
      }
      let q;
      const ext = car.kind !== 0 ? nnObserve(s, ci) : 0;
      const idx = car.kind !== 0 ? cacheFindNN(car, hash, ext) : cacheFind(car, hash);
      if (idx !== -1) q = car.cacheQ[idx];
      else {
        if (car.kind !== 0) {
          const active = activeFrom(hash, ext);
          const qu = car.kind === 1 ? forwardLinear(car.model, active) : forwardMLPk(car.model, active, 2).q;
          q = toQRow(qu, 0xF);
          cachePush(car, hash, q, ext);
        } else {
          const stored = qTableOf(car.id).get(hash);
          if (stored) q = stored.slice();
          else q = [pseudoRandom(seed, 5), pseudoRandom(u32(seed + 1), 5), pseudoRandom(u32(seed + 2), 5), pseudoRandom(u32(seed + 3), 5)];
          cachePush(car, hash, q);
        }
      }
      if (s.cfg.training) {
        if (s.cfg.epsPct === 0) return bestTie(q, seed);
        if (s.cfg.decay && s.tick > 0 && s.cfg.maxTicks > 0) return epsPick(q, seed, decayThreshold(s), 3);
        return epsPick(q, seed, s.cfg.epsPct, 2);
      }
      const e = ci < s.cfg.raceEps.length ? s.cfg.raceEps[ci] : 0;
      if (e > 0) return epsPick(q, seed, e, 2);
      return bestTie(q, seed);
    }

    // ---------------- fire / jump geometry
    function coneTarget(s, x, y, heading) {
      if (s.crateIntact.length === 0) return { found: false, cell: 0, range: 0 };
      const axes = [heading, leftOf(heading), rightOf(heading)];
      let bestRng = Infinity, found = false, cell = 0;
      for (let a = 0; a < 3; a++) {
        const [dx, dy] = dirDelta(axes[a]);
        for (let rng = 1; rng <= SHOOT_RANGE && rng < bestRng; rng++) {
          const tx = x + dx * rng, ty = y + dy * rng;
          if (!inBounds(s.trk, tx, ty)) break;
          const c = ty * s.trk.w + tx;
          const b = s.trk.tiles[c];
          if (isCrate(b)) {
            if (s.crateIntact[c] !== 0) { found = true; cell = c; bestRng = rng; break; }
          } else if (TT.movementBlocking(b)) break;
        }
      }
      return { found, cell, range: found ? bestRng : 0 };
    }
    function coneTargetDm(s, shooter) {
      const sc = s.cars[shooter];
      const axes = [sc.heading, leftOf(sc.heading), rightOf(sc.heading)];
      let bestRng = Infinity, found = false, targetIdx = 0;
      for (let a = 0; a < 3; a++) {
        const [dx, dy] = dirDelta(axes[a]);
        for (let rng = 1; rng <= SHOOT_RANGE && rng < bestRng; rng++) {
          const tx = sc.x + dx * rng, ty = sc.y + dy * rng;
          if (!inBounds(s.trk, tx, ty)) break;
          let carHere = false, ti = 0;
          for (let j = 0; j < s.cars.length; j++) {
            if (j === shooter) continue;
            const oc = s.cars[j];
            if (oc.finished || oc.dmOut) continue;
            if (oc.x === tx && oc.y === ty) { carHere = true; ti = j; break; }
          }
          if (carHere) { found = true; targetIdx = ti; bestRng = rng; break; }
          const c = ty * s.trk.w + tx;
          const b = s.trk.tiles[c];
          if (isCrate(b)) {
            if (s.crateIntact.length !== 0 && s.crateIntact[c] !== 0) break;
          } else if (TT.movementBlocking(b)) break;
        }
      }
      return { found, targetIdx, range: found ? bestRng : 0 };
    }
    function legalMask9(s, ci) {
      const car = s.cars[ci];
      let mask = 0x000F;
      let fireable;
      if (s.mode.entityFireRow) {
        if (coneTargetDm(s, ci).found) fireable = true;
        else fireable = coneTarget(s, car.x, car.y, car.heading).found;
      } else fireable = coneTarget(s, car.x, car.y, car.heading).found;
      if (fireable) mask |= 0x00F0;
      const [dx, dy] = dirDelta(car.heading);
      const jx = car.x + dx * 2, jy = car.y + dy * 2;
      if (inBounds(s.trk, jx, jy)) {
        const icell = (car.y + dy) * s.trk.w + (car.x + dx);
        if (isHurdle(s.trk.tiles[icell])) {
          const jcell = jy * s.trk.w + jx;
          const jb = s.trk.tiles[jcell];
          const intactCrate = isCrate(jb) && s.crateIntact.length !== 0 && s.crateIntact[jcell] !== 0;
          if (!TT.movementBlocking(jb) && !intactCrate) mask |= 0x0100;
        }
      }
      return mask;
    }
    function threatened(s, i) {
      const c = s.cars[i];
      if (c.finished || c.dmOut) return false;
      for (let j = 0; j < s.cars.length; j++) {
        if (j === i) continue;
        const oc = s.cars[j];
        if (oc.finished || oc.dmOut) continue;
        const r = coneTargetDm(s, j);
        if (r.found && r.targetIdx === i) return true;
      }
      return false;
    }
    function legalMask10(s, ci) {
      let mask = legalMask9(s, ci);
      if (s.mode.entityFireRow && threatened(s, ci)) mask |= 0x0200;
      return mask;
    }

    // ---------------- movement
    function calcNewPos(t, x, y, action, moved) {
      const [dx, dy] = dirDelta(action);
      let nx = x + dx * moved, ny = y + dy * moved, hitWall = false;
      if (!inBounds(t, nx, ny)) {
        hitWall = true;
        if (action === 0) ny = 0;
        else if (action === 1) ny = t.h - 1;
        else if (action === 2) nx = 0;
        else if (action === 3) nx = t.w - 1;
        if (nx < 0) nx = 0; if (ny < 0) ny = 0;
        if (nx >= t.w) nx = t.w - 1; if (ny >= t.h) ny = t.h - 1;
        if (TT.movementBlocking(tileByte(t, nx, ny))) { nx = x; ny = y; }
      } else if (TT.movementBlocking(tileByte(t, nx, ny))) { hitWall = true; nx = x; ny = y; }
      return [nx, ny, hitWall];
    }
    function applyTileEffects(car, t, nx, ny, noFinish) {
      const b = tileByte(t, nx, ny);
      car.x = nx; car.y = ny;
      car.steps = (car.steps + 1) & 0xFFFF;
      car.speed = isCrate(b) ? 1 : TT.speed(b);
      if (!noFinish && TT.isFinish(b)) car.finished = true;
      if (TT.isSticky(b)) car.stuck = true;
    }
    function cellFreeForShove(s, bx, by, nxA, nyA) {
      if (!inBounds(s.trk, bx, by)) return false;
      const cell = by * s.trk.w + bx;
      const b = s.trk.tiles[cell];
      if (TT.movementBlocking(b)) return false;
      if (isCrate(b) && s.crateIntact.length !== 0 && s.crateIntact[cell] !== 0) return false;
      for (let c = 0; c < s.cars.length; c++) {
        const cc = s.cars[c];
        if (cc.finished || cc.dmOut) continue;
        if (cc.x === bx && cc.y === by) return false;
        if (nxA[c] === bx && nyA[c] === by) return false;
      }
      return true;
    }

    // ---------------- duels (RPS bandit / Lane Blotto)
    const learns = (s, idx) => s.duelForce[idx] === 0 && s.cars[idx].kind !== SCRIPTED_KIND
      && (((s.duelRandomMask | s.duelFreezeMask | s.duelNoLearnMask) >> idx) & 1) === 0;
    /// QRulesV1._scriptDuel: a SCRIPTED car plays round k (k = rounds already
    /// played this race + round in this duel) = its duel stream[k] (the bytes
    /// after 0xFF) mod the action count; past the stream the default ROTATES.
    function scriptPick(s, idx, a) {
      const c = s.cars[idx];
      const k = c.duelRounds + (s.duelRnd || 0);
      const base = c.scriptMoves + 1, n = c.script.length > base ? c.script.length - base : 0;
      return (k < n ? c.script[base + k] : k) % a;
    }
    function rpsBest(id, state, seed) {
      const q = rpsRow(id, state);
      let best = 0;
      for (let i = 1; i < 3; i++) if (q[i] > q[best]) best = i;
      const ties = []; for (let i = 0; i < 3; i++) if (q[i] === q[best]) ties.push(i);
      return ties.length === 1 ? best : ties[pseudoRandom(u32(seed + 2), ties.length)];
    }
    function rpsPick(s, idx, id, state, seed) {
      if (s.duelForce[idx] !== 0) return s.duelForce[idx] - 1;
      if (s.cars[idx].kind === SCRIPTED_KIND) return scriptPick(s, idx, 3);
      if (((s.duelRandomMask >> idx) & 1) === 1) return pseudoRandom(u32(seed + 1), 3);
      if (((s.duelFreezeMask >> idx) & 1) === 1) return rpsBest(id, state, seed);
      if (pseudoRandom(seed, 100) < 20) return pseudoRandom(u32(seed + 1), 3);
      return rpsBest(id, state, seed);
    }
    function tdRow(q, action, reward) {
      const old = q[action];
      let v = old + idiv(250000 * (reward * 100 - old), 1000000);
      if (v > 127) v = 127; if (v < -128) v = -128;
      q[action] = v;
    }
    function rpsRound(s, i, j, seed) {
      const A = s.cars[i], B = s.cars[j];
      const ta = rpsPick(s, i, A.id, A.rpsLastOpp, seed);
      const tb = rpsPick(s, j, B.id, B.rpsLastOpp, mixSeed(seed, 0x9e37));
      let ra, rb, outcome = 0;
      if (ta === tb) { ra = 0; rb = 0; cnt(E.rpsDraws, A.id); cnt(E.rpsDraws, B.id); }
      else if ((ta + 3 - tb) % 3 === 1) { ra = 1; rb = -1; outcome = 1; cnt(E.rpsWins, A.id); cnt(E.rpsLosses, B.id); }
      else { ra = -1; rb = 1; outcome = 2; cnt(E.rpsWins, B.id); cnt(E.rpsLosses, A.id); }
      if (learns(s, i)) tdRow(rpsRow(A.id, A.rpsLastOpp), ta, ra);
      if (learns(s, j)) tdRow(rpsRow(B.id, B.rpsLastOpp), tb, rb);
      s.cars[i].rpsLastOpp = tb;
      s.cars[j].rpsLastOpp = ta;
      return outcome;
    }
    const BLOT = [[0, 6, 0], [1, 4, 1], [1, 5, 0], [2, 0, 4], [2, 4, 0], [3, 1, 2], [4, 2, 0], [6, 0, 0]];
    function blotBest(id, state, seed) {
      const q = blotRow(id, state);
      let best = 0;
      for (let i = 1; i < 8; i++) if (q[i] > q[best]) best = i;
      const ties = []; for (let i = 0; i < 8; i++) if (q[i] === q[best]) ties.push(i);
      return ties.length === 1 ? best : ties[pseudoRandom(u32(seed + 2), ties.length)];
    }
    function blotPick(s, idx, id, state, seed) {
      if (s.duelForce[idx] !== 0) return s.duelForce[idx] - 1;
      if (s.cars[idx].kind === SCRIPTED_KIND) return scriptPick(s, idx, 8);
      if (((s.duelRandomMask >> idx) & 1) === 1) return pseudoRandom(u32(seed + 1), 8);
      if (((s.duelFreezeMask >> idx) & 1) === 1) return blotBest(id, state, seed);
      if (pseudoRandom(seed, 100) < 15) return pseudoRandom(u32(seed + 1), 8);
      return blotBest(id, state, seed);
    }
    function blotRound(s, i, j, seed) {
      const A = s.cars[i], B = s.cars[j];
      const ta = blotPick(s, i, A.id, A.rpsLastOpp, seed);
      const tb = blotPick(s, j, B.id, B.rpsLastOpp, mixSeed(seed, 0x9e37));
      let wa = 0, wb = 0;
      for (let l = 0; l < 3; l++) {
        const la = BLOT[ta][l], lb = BLOT[tb][l];
        if (la > lb) wa++; else if (lb > la) wb++;
      }
      let ra = 0, outcome = 0;
      if (wa > wb) { ra = 1; outcome = 1; cnt(E.rpsWins, A.id); cnt(E.rpsLosses, B.id); }
      else if (wb > wa) { ra = -1; outcome = 2; cnt(E.rpsWins, B.id); cnt(E.rpsLosses, A.id); }
      else { cnt(E.rpsDraws, A.id); cnt(E.rpsDraws, B.id); }
      if (learns(s, i)) tdRow(blotRow(A.id, A.rpsLastOpp), ta, ra);
      if (learns(s, j)) tdRow(blotRow(B.id, B.rpsLastOpp), tb, -ra);
      s.cars[i].rpsLastOpp = tb;
      s.cars[j].rpsLastOpp = ta;
      return outcome;
    }
    function rpsDuel(s, i, j, seed) {
      // rounds played this duel feed the scripted cars' round counters
      // (QRulesV1._duel: duelRounds += res >> 24 for both sides)
      let rounds = 0, res;
      if (s.cfg.duelGame === 1) {
        let wa = 0, wb = 0;
        for (let rnd = 0; rnd < 15 && wa < 3 && wb < 3; rnd++) {
          s.duelRnd = rnd;
          const o = blotRound(s, i, j, mixSeed(seed, u32(rnd * 0x51ed + 1)));
          rounds++;
          if (o === 1) wa++; else if (o === 2) wb++;
        }
        res = wa === wb ? pseudoRandom(seed, 2) === 0 : wa > wb;
      } else if (!s.cfg.bo3Duels) {
        s.duelRnd = 0;
        const o = rpsRound(s, i, j, seed);
        rounds = 1;
        res = o === 0 ? pseudoRandom(seed, 2) === 0 : o === 1;
      } else {
        let wa = 0, wb = 0;
        for (let rnd = 0; rnd < 7 && wa < 2 && wb < 2; rnd++) {
          s.duelRnd = rnd;
          const o = rpsRound(s, i, j, mixSeed(seed, u32(rnd * 0x51ed + 1)));
          rounds++;
          if (o === 1) wa++; else if (o === 2) wb++;
        }
        res = wa === wb ? pseudoRandom(seed, 2) === 0 : wa > wb;
      }
      s.duelRnd = 0;
      if (s.cars[i].duelRounds !== undefined) s.cars[i].duelRounds += rounds;
      if (s.cars[j].duelRounds !== undefined) s.cars[j].duelRounds += rounds;
      return res;
    }

    // ---------------- one tick
    function rpsPush(s, b) {
      if (s.rpsLen >= s.rps.length) throw new Error('panic 0x32 (rps buffer)');
      s.rps[s.rpsLen++] = b & 0xFF;
    }
    function simulateTick(s) {
      const n = s.cars.length;
      const wasStuck = new Array(n).fill(false), actions = new Array(n).fill(0);
      const nxA = new Array(n).fill(0), nyA = new Array(n).fill(0), hwA = new Array(n).fill(false);
      const obsA = new Array(n).fill(0), extA = new Array(n).fill(0);
      const smashCells = [];
      const firedDm = new Array(n).fill(false), fireTarget = new Array(n).fill(0), stunnedTick = new Array(n).fill(false);
      for (let i = 0; i < n; i++) {
        const car = s.cars[i];
        car.hitWall = false; car.crateSmash = false; car.harvested = false; car.delivered = false;
        car.hitDealt = false; car.dmDodge = false; car.defTick = 0;
        wasStuck[i] = car.stuck;
        if (car.finished || car.dmOut) { nxA[i] = car.x; nyA[i] = car.y; continue; }
        obsA[i] = raceStateHash(s, i);
        if (car.kind !== 0) extA[i] = nnObserve(s, i);
        if (car.stuck) { nxA[i] = car.x; nyA[i] = car.y; continue; }
        if (s.mode.entityFireRow && car.dmStun) {
          nxA[i] = car.x; nyA[i] = car.y; car.dmStun = false; stunnedTick[i] = true; continue;
        }
        // SCRIPTED car past the end of its script: it HOLDS its cell
        if (car.kind === SCRIPTED_KIND && s.tick >= car.scriptMoves) { nxA[i] = car.x; nyA[i] = car.y; continue; }
        const act = chooseAction(s, i);
        actions[i] = act;
        car.lastAction = act;
        if (act === 8) {
          nxA[i] = car.x; nyA[i] = car.y;
          const [hdx, hdy] = dirDelta(car.heading);
          const jx = car.x + hdx * 2, jy = car.y + hdy * 2;
          let ok = inBounds(s.trk, jx, jy);
          if (ok) {
            const icell = (car.y + hdy) * s.trk.w + (car.x + hdx);
            if (!isHurdle(s.trk.tiles[icell])) ok = false;
          }
          if (ok) {
            const cell = jy * s.trk.w + jx;
            const b = s.trk.tiles[cell];
            const intactCrate = isCrate(b) && s.crateIntact.length !== 0 && s.crateIntact[cell] !== 0;
            if (TT.movementBlocking(b) || intactCrate) ok = false;
          }
          if (ok) { nxA[i] = jx; nyA[i] = jy; } else hwA[i] = true;
        } else if (act === 9) {
          nxA[i] = car.x; nyA[i] = car.y;
          car.dmDodge = true; car.dmStun = true;
        } else {
          if (act >= 4) {
            let deferredDm = false;
            if (s.mode.entityFireRow) {
              const r = coneTargetDm(s, i);
              if (r.found) { firedDm[i] = true; fireTarget[i] = r.targetIdx; deferredDm = true; }
            }
            if (!deferredDm) {
              const r = coneTarget(s, car.x, car.y, car.heading);
              if (r.found) { car.crateSmash = true; smashCells.push(r.cell); }
            }
          }
          const d = act < 4 ? act : act - 4;
          car.heading = d;
          [nxA[i], nyA[i], hwA[i]] = calcNewPos(s.trk, car.x, car.y, d, car.speed);
          if (s.crateIntact.length !== 0 && (nxA[i] !== car.x || nyA[i] !== car.y)) {
            const dcell = nyA[i] * s.trk.w + nxA[i];
            if (isCrate(s.trk.tiles[dcell]) && s.crateIntact[dcell] !== 0) {
              nxA[i] = car.x; nyA[i] = car.y; hwA[i] = false;
              car.crateSmash = true; smashCells.push(dcell);
            }
          }
        }
      }
      for (const c of smashCells) s.crateIntact[c] = 0;
      if (s.smashPerTick.length !== 0) s.smashPerTick[s.tick] = smashCells.length & 0xFFFF;

      if (s.mode.entityFireRow && n > 0) {
        const off = mixSeed(s.cfg.seed, s.tick) % n;
        for (let kk = 0; kk < n; kk++) {
          const si = (kk + off) % n;
          if (!firedDm[si]) continue;
          const sh = s.cars[si];
          if (sh.dmOut || sh.finished) continue;
          const ti = fireTarget[si];
          const tg = s.cars[ti];
          if (tg.dmOut || tg.finished) continue;
          if (tg.dmDodge) { tg.defTick = 2; continue; }
          sh.crateSmash = true; sh.hitDealt = true; sh.hits = (sh.hits + 1) & 0xFFFF;
          tg.defTick = 1;
          if (tg.hp > 0) {
            tg.hp--;
            if (tg.hp === 0) { tg.dmOut = true; tg.outTick = (s.tick + 1) & 0xFFFF; nxA[ti] = tg.x; nyA[ti] = tg.y; }
          }
        }
      }

      if (s.mode.ramEnabled) {
        const rammed = new Array(n).fill(false);
        for (let a = 0; a < n; a++) {
          const mover = s.cars[a];
          if (mover.finished || mover.dmOut) continue;
          if (actions[a] > 7) continue;
          if (nxA[a] === mover.x && nyA[a] === mover.y) continue;
          for (let b = 0; b < n; b++) {
            if (b === a || rammed[b]) continue;
            const tgt = s.cars[b];
            if (tgt.finished || tgt.dmOut) continue;
            if (tgt.x !== nxA[a] || tgt.y !== nyA[a]) continue;
            if (nxA[b] !== tgt.x || nyA[b] !== tgt.y) break;
            const [hdx, hdy] = dirDelta(mover.heading);
            const bx = tgt.x + hdx, by = tgt.y + hdy;
            if (cellFreeForShove(s, bx, by, nxA, nyA)) {
              nxA[b] = bx; nyA[b] = by; rammed[b] = true;
              s.cars[a].rams = (s.cars[a].rams + 1) & 0xFFFF;
            } else { nxA[a] = mover.x; nyA[a] = mover.y; }
            break;
          }
        }
      }

      if (s.mode.draftEnabled) {
        for (let a = 0; a < n; a++) {
          const mover = s.cars[a];
          if (mover.finished || mover.dmOut) continue;
          if (actions[a] > 7) continue;
          if (nxA[a] === mover.x && nyA[a] === mover.y) continue;
          const [hdx, hdy] = dirDelta(mover.heading);
          const px = mover.x + hdx * mover.speed, py = mover.y + hdy * mover.speed;
          let tucked = false;
          for (let b = 0; b < n; b++) {
            if (b === a) continue;
            const rv = s.cars[b];
            if (rv.finished || rv.dmOut) continue;
            if (rv.x === px && rv.y === py) { tucked = true; break; }
          }
          if (!tucked) continue;
          const ex = nxA[a] + hdx, ey = nyA[a] + hdy;
          if (cellFreeForShove(s, ex, ey, nxA, nyA)) {
            nxA[a] = ex; nyA[a] = ey;
            s.cars[a].drafts = (s.cars[a].drafts + 1) & 0xFFFF;
          }
        }
      }

      const resolved = new Array(n).fill(false);
      for (let i = 0; i < n; i++) {
        if (s.cars[i].finished || s.cars[i].dmOut || resolved[i]) continue;
        for (let j = i + 1; j < n; j++) {
          if (s.cars[j].finished || s.cars[j].dmOut || resolved[j]) continue;
          if (nxA[i] === nxA[j] && nyA[i] === nyA[j]) {
            if (s.cfg.noContactTiles !== 0
                && s.trk.fastest - progressAt(s.trk, nxA[i], nyA[i]) < s.cfg.noContactTiles) continue;
            const pi = progressAt(s.trk, s.cars[i].x, s.cars[i].y);
            const pj = progressAt(s.trk, s.cars[j].x, s.cars[j].y);
            let firstWins;
            if (s.cfg.contentionMode === 1 && pi !== pj) firstWins = pi > pj;
            else {
              const duelSeed = mixSeed(s.cfg.seed, u32(s.tick * 131 + i * 17 + j));
              firstWins = rpsDuel(s, i, j, duelSeed);
            }
            const loser = firstWins ? j : i;
            nxA[loser] = s.cars[loser].x; nyA[loser] = s.cars[loser].y;
            resolved[i] = true; resolved[j] = true;
            let wByte = firstWins ? i : j, lByte = loser;
            if (s.cfg.meritTrace && pi !== pj) {
              wByte |= 0x80;
              if (firstWins === (pi > pj)) lByte |= 0x80;
            }
            rpsPush(s, s.tick); rpsPush(s, wByte); rpsPush(s, lByte);
          }
        }
      }

      for (let i = 0; i < n; i++) {
        const car = s.cars[i];
        if (car.finished || car.dmOut) continue;
        const hitWall = !wasStuck[i] && hwA[i];
        if (s.plotState.length !== 0 && (nxA[i] !== car.x || nyA[i] !== car.y)) {
          const pcell = nyA[i] * s.trk.w + nxA[i];
          if (TT.isPlot(s.trk.tiles[pcell])) {
            const pst = plotStateAt(s, pcell);
            if (pst === P_UNTENDED) { s.plotState[pcell] = P_TENDED; s.plotTendTick[pcell] = s.tick; }
            else if (pst === P_RIPE) {
              s.plotState[pcell] = P_HARVESTED;
              car.harvested = true; car.harvests = (car.harvests + 1) & 0xFFFF;
              if (s.crateIntact.length === 0) car.crateSmash = true;
              if (s.harvestPerTick.length !== 0) s.harvestPerTick[s.tick]++;
              // HARVEST WORK DONE (QRulesV1, 2026-10-03): an EVENT_COUNT car that empties the field is done
              if (s.mode.winCondition === WIN_EVENT_COUNT && fieldDone(s)) car.finished = true;
            }
          }
        }
        if (s.mode.carryEnabled && (nxA[i] !== car.x || nyA[i] !== car.y)) {
          const ccell = nyA[i] * s.trk.w + nxA[i];
          const cb = s.trk.tiles[ccell];
          const li = itemLayer(s, i) + ccell;
          if (!car.carrying && TT.isPickupItem(cb) && s.itemPresent.length !== 0 && s.itemPresent[li] !== 0) {
            car.carrying = true; s.itemPresent[li] = 0; car.pickups = (car.pickups + 1) & 0xFFFF;
          } else if (car.carrying && TT.isDeposit(cb)) {
            car.carrying = false; car.delivered = true; car.delivers = (car.delivers + 1) & 0xFFFF;
            if (s.crateIntact.length === 0 && s.plotState.length === 0) car.crateSmash = true;
            if (itemsLeft(s, i) === 0) car.finished = true;   // WORK DONE (QRulesV1, 2026-09-30)
            if (s.deliverPerTick.length !== 0) s.deliverPerTick[s.tick]++;
          }
        }
        if (s.cfg.training && !(s.cfg.dmStunNoHist && stunnedTick[i])) {
          const L = car.histLen;
          if (L >= s.cfg.maxTicks) throw new Error('panic 0x32 (history overflow)');
          car.histHash[L] = obsA[i];
          if (car.kind !== 0) car.histExt[L] = extA[i];
          car.histAct[L] = car.kind >= 3 ? (car.lastAction | (hitWall ? 0x80 : 0)) : car.lastAction;
          car.histTile[L] = car.y * s.trk.w + car.x;
          if (car.histCrate) car.histCrate[L] = car.crateSmash ? 1 : 0;
          if (car.histHit) car.histHit[L] = car.hitDealt ? 1 : 0;
          if (car.histDef) car.histDef[L] = car.defTick;
          if (car.histHarvest) car.histHarvest[L] = car.harvested ? 1 : 0;
          if (car.histDeliver) car.histDeliver[L] = car.delivered ? 1 : 0;
          car.histLen++;
        }
        car.hitWall = hitWall;
        applyTileEffects(car, s.trk, nxA[i], nyA[i], s.mode.winCondition === WIN_EVENT_COUNT);
        if (wasStuck[i]) car.stuck = false;
      }
    }

    // ---------------- ranking
    function rankCars(s) {
      const n = s.cars.length;
      const order = new Array(n).fill(0);
      const tie = s.cars.map(c => pseudoRandom(mixSeed(s.cfg.seed, Number(BigInt.asUintN(32, c.id))), 1024));
      if (s.mode.winCondition === WIN_EVENT_COUNT) {
        const deliverWin = s.mode.winEventClass === EV_DELIVER;
        const tally = s.cars.map(c => (deliverWin ? c.delivers : c.harvests));
        // DELIVERY tie-break (2026-09-30): equal deliveries -> the car DONE first (fewer steps)
        const k2 = s.cars.map(c => (deliverWin && c.finished ? c.steps : 0xFFFFFFFF));
        let f = 0;
        for (let i = 0; i < n; i++) {
          let p = f;
          while (p > 0) {
            const q = order[p - 1];
            const goesAfter = tally[q] < tally[i] || (tally[q] === tally[i] && (k2[q] > k2[i] || (k2[q] === k2[i] && tie[q] > tie[i])));
            if (!goesAfter) break;
            order[p] = order[p - 1]; p--;
          }
          order[p] = i; f++;
        }
        return order;
      }
      let filled = 0;
      for (let i = 0; i < n; i++) {
        if (!s.cars[i].finished) continue;
        let p = filled;
        while (p > 0) {
          const q = order[p - 1];
          const goesAfter = s.cars[q].steps > s.cars[i].steps
            || (s.cars[q].steps === s.cars[i].steps && tie[q] > tie[i]);
          if (!goesAfter) break;
          order[p] = order[p - 1]; p--;
        }
        order[p] = i; filled++;
      }
      const finCount = filled;
      for (let i = 0; i < n; i++) {
        if (s.cars[i].finished) continue;
        const pi = progressAt(s.trk, s.cars[i].x, s.cars[i].y);
        let p = filled;
        while (p > finCount) {
          const q = order[p - 1];
          const pq = progressAt(s.trk, s.cars[q].x, s.cars[q].y);
          const goesAfter = pq < pi || (pq === pi && tie[q] > tie[i]);
          if (!goesAfter) break;
          order[p] = order[p - 1]; p--;
        }
        order[p] = i; filled++;
      }
      return order;
    }

    // ---------------- rewards + Q-update
    function actionReward(s, car, rank, lastTileIdx, tileIdx, hitWall, actionIndex, totalActions) {
      let reward = 0;
      if (car.finished && actionIndex + 1 === totalActions) {
        if (rank === 0) reward += 100; else if (rank === 1) reward += 50; else if (rank === 2) reward += 25;
        reward += Math.floor((100 * s.trk.fastest) / totalActions);
      }
      if (hitWall) reward += -8;
      if (TT.isSticky(s.trk.tiles[tileIdx])) reward += -5;
      const delta = s.trk.progress[tileIdx] - s.trk.progress[lastTileIdx];
      if (delta === 0) reward += -1;
      else if (delta < 0) {
        let p = s.trk.progress[lastTileIdx];
        if (p < 1) p = 1;
        reward += -1 * p;
      } else reward += s.trk.progress[tileIdx];
      return reward;
    }
    function eventReward(s, car, i, ev) {
      let amt, payee, hist, team;
      if (ev === EV_SMASH) { amt = s.mode.smashReward; payee = s.mode.smashPayee; hist = car.histCrate; team = s.smashPerTick; }
      else if (ev === EV_HIT) { amt = s.mode.hitReward; payee = s.mode.hitPayee; hist = car.histHit; team = []; }
      else if (ev === EV_HARVEST) { amt = s.mode.harvestReward; payee = s.mode.harvestPayee; hist = car.histHarvest; team = s.harvestPerTick; }
      else { amt = s.mode.deliverReward; payee = s.mode.deliverPayee; hist = car.histDeliver; team = s.deliverPerTick; }
      hist = hist || [];
      if (amt === 0) return 0;
      if (payee === PAYEE_TEAM) return i < team.length ? amt * team[i] : 0;
      return (i < hist.length && hist[i] !== 0) ? amt : 0;
    }
    /** BrainLearner.pickupCredit: a delivered item credits its pickup step with deliverReward/2 (ACTOR) */
    function pickupCredit(s, car, len) {
      const amt = Math.trunc(s.mode.deliverReward / 2), hd = car.histDeliver || [];
      if (amt === 0 || s.mode.deliverPayee === PAYEE_TEAM || hd.length === 0) return [];
      const c = new Array(len).fill(0);
      for (let i = 1; i < len; i++) {
        if (hd[i] === 0) continue;
        for (let j = i; j > 0; j--) {
          if ((car.histHash[j - 1] & 0x10000) === 0 && (car.histHash[j] & 0x10000) !== 0) { c[j - 1] += amt; break; }
        }
      }
      return c;
    }
    function defCredit(car, mode, i) {
      const hd = car.histDef || [];
      if (mode.hitPenalty === 0 || i >= hd.length) return 0;
      const d = hd[i];
      if (d === 1) return -mode.hitPenalty;
      if (d === 2) return mode.hitPenalty;
      return 0;
    }
    function applyQUpdates(s, order) {
      const n = s.cars.length;
      for (let c = 0; c < n; c++) {
        const car = s.cars[c];
        let rank = 0;
        for (let r = 0; r < n; r++) if (order[r] === c) { rank = r; break; }
        const len = car.histLen;
        const pc = pickupCredit(s, car, len);
        const finalTile = car.y * s.trk.w + car.x;
        if (car.kind === SCRIPTED_KIND) continue;   // scripts never learn
        if (car.kind !== 0) {
          let ret = 0n;   // realised return (kind 3: the lower-bound JUMP target)
          for (let ii = len; ii > 0; ii--) {
            const i = ii - 1;
            const terminal = i + 1 >= len;
            let reward;
            if (car.kind >= 3) {
              const toTile = terminal ? finalTile : car.histTile[i + 1];
              reward = actionReward(s, car, rank, car.histTile[i], toTile, (car.histAct[i] & 0x80) !== 0, i, len);
            } else {
              const lastTileIdx = i === 0 ? finalTile : car.histTile[i - 1];
              reward = actionReward(s, car, rank, lastTileIdx, car.histTile[i], car.hitWall && s.mode.winCondition !== WIN_EVENT_COUNT, i, len);
            }
            reward += eventReward(s, car, i, EV_SMASH);
            reward += eventReward(s, car, i, EV_HIT);
            reward += eventReward(s, car, i, EV_HARVEST);
            reward += eventReward(s, car, i, EV_DELIVER);
            if (pc.length !== 0) reward += pc[i];
            reward += defCredit(car, s.mode, i);
            const active = activeFrom(car.histHash[i], car.histExt[i]);
            const nextActive = terminal ? [] : activeFrom(car.histHash[i + 1], car.histExt[i + 1]);
            if (car.kind === 1) trainStepLinear(car.model, active, car.histAct[i], reward, terminal, nextActive, s.cfg.alphaPpm);
            else if (car.kind === 2) trainStepMLPk(car.model, active, car.histAct[i], reward, terminal, nextActive, s.cfg.alphaPpm, s.cfg.nnTrainMask, 2);
            else {
              if (car.kind === 3) ret = returnStep(reward, terminal, ret);
              trainStepMLPk(car.model, active, car.histAct[i] & 0x0F, reward, terminal, nextActive, s.cfg.alphaPpm, s.cfg.nnTrainMask, car.kind, ret);
            }
          }
          flushModel(E.nnW.get(idKey(car.id)), car.model, car.kind);
          continue;
        }
        const table = qTableOf(car.id);
        for (let ii = len; ii > 0; ii--) {
          const i = ii - 1;
          const hash = car.histHash[i];
          const action = car.histAct[i];
          const lastTileIdx = i === 0 ? finalTile : car.histTile[i - 1];
          let reward = actionReward(s, car, rank, lastTileIdx, car.histTile[i], car.hitWall && s.mode.winCondition !== WIN_EVENT_COUNT, i, len);
          reward += eventReward(s, car, i, EV_SMASH);
          reward += eventReward(s, car, i, EV_HIT);
          reward += eventReward(s, car, i, EV_HARVEST);
          reward += eventReward(s, car, i, EV_DELIVER);
          if (pc.length !== 0) reward += pc[i];
          const cur = table.get(hash);
          const q = cur ? cur.slice() : [0, 0, 0, 0];
          const oldValue = BigInt(q[action]);
          let nextMax = 0;
          if (i + 1 < len) {
            const nh = car.histHash[i + 1];
            let nq = [0, 0, 0, 0];
            const wn = table.get(nh);
            if (wn) nq = wn;
            else { const ci = cacheFind(car, nh); if (ci !== -1) nq = car.cacheQ[ci]; }
            nextMax = nq[0];
            for (let k = 1; k < 4; k++) if (nq[k] > nextMax) nextMax = nq[k];
          }
          const alpha = BigInt(s.cfg.alphaPpm);
          const new1e6 = oldValue * PPM
            + bdiv(alpha * (BigInt(reward) * PPM + GAMMA * BigInt(nextMax) - oldValue * PPM), PPM);
          let rounded = bdiv(new1e6 + (new1e6 >= 0n ? 500000n : -500000n), PPM);
          if (rounded > 127n) rounded = 127n;
          if (rounded < -128n) rounded = -128n;
          q[action] = Number(rounded);
          table.set(hash, q.slice());
          const ci2 = cacheFind(car, hash);
          if (ci2 !== -1) car.cacheQ[ci2] = q;
          else cachePush(car, hash, q);
        }
      }
    }

    // ---------------- snapshot
    function writeSnapshot(s) {
      for (const car of s.cars) {
        let f = car.finished ? 1 : 0;
        if (car.stuck) f |= 2;
        if (car.hitWall) f |= 4;
        if (car.crateSmash) f |= 8;
        f |= car.lastAction << 4;
        s.pbp[s.pbpLen++] = car.x & 0xFF;
        s.pbp[s.pbpLen++] = car.y & 0xFF;
        s.pbp[s.pbpLen++] = f & 0xFF;
      }
    }

    // ---------------- runRace
    function runRace(player, carIds, trackId, cfgIn, probe) {
      const s = { tick: 0, duelRandomMask: 0, duelFreezeMask: 0, duelForce: [0, 0, 0, 0, 0, 0, 0, 0], scriptBad: 0 };
      s.cfg = normCfg(cfgIn);
      s.duelNoLearnMask = s.cfg.noLearnMask;
      if (s.cfg.maxTicks === 0) s.cfg.maxTicks = MAX_TICKS;
      else if (s.cfg.maxTicks > MAX_RACE_TICKS_BOUND) s.cfg.maxTicks = MAX_RACE_TICKS_BOUND;
      if (s.cfg.alphaPpm === 0) s.cfg.alphaPpm = DEFAULT_ALPHA_PPM;
      s.mode = buildMode(s.cfg);
      s.trk = E.getTrack(trackId);
      const tiles = s.trk.tiles, tn = tiles.length;
      let hasCrate = false, hasPlot = false, hasItem = false;
      for (let i = 0; i < tn; i++) {
        const b = tiles[i];
        if (isCrate(b)) hasCrate = true;
        else if (TT.isPlot(b)) hasPlot = true;
        else if (s.mode.carryEnabled && TT.isPickupItem(b)) hasItem = true;
      }
      s.crateIntact = hasCrate ? Uint8Array.from(tiles, b => (isCrate(b) ? 1 : 0)) : new Uint8Array(0);
      s.plotState = hasPlot ? new Uint8Array(tn) : new Uint8Array(0);
      s.plotTendTick = hasPlot ? new Array(tn).fill(0) : [];
      // PER-CAR ITEMS (QRaceRunner._build, 2026-09-30): one layer per car under
      // ACTOR deliver credit, one shared layer under TEAM credit.
      if (hasItem) {
        const layers = s.cfg.deliverRewardTeam ? 1 : carIds.length;
        s.itemPresent = new Uint8Array(tn * layers);
        for (let i = 0; i < tn; i++) if (TT.isPickupItem(tiles[i])) for (let l = 0; l < layers; l++) s.itemPresent[l * tn + i] = 1;
      } else s.itemPresent = new Uint8Array(0);

      const n = carIds.length;
      if (!(n >= 1 && n <= 8)) throw new Error('cars');
      const numStarts = s.trk.starts.length / 2;
      const perm = Array.from({ length: n }, (_, i) => i);
      for (let i = n - 1; i > 0; i--) {
        const j = pseudoRandom(mixSeed(s.cfg.seed, u32(0x51075 + i)), i + 1);
        [perm[i], perm[j]] = [perm[j], perm[i]];
      }
      let startOff = 0;
      if (s.cfg.training && numStarts > 1 && s.trk.equidistantStarts) startOff = s.cfg.seed % numStarts;
      const mt = s.cfg.maxTicks;
      s.cars = [];
      for (let i = 0; i < n; i++) {
        const id = BigInt(carIds[i]);
        const si = (perm[i] + startOff) % numStarts;
        const x = s.trk.starts[si * 2], y = s.trk.starts[si * 2 + 1];
        const car = {
          id, x, y, stuck: false, finished: false, hitWall: false, steps: 0, lastAction: 0,
          speed: TT.speed(tileByte(s.trk, x, y)),
          histLen: 0, histHash: new Array(mt).fill(0), histAct: new Array(mt).fill(0), histTile: new Array(mt).fill(0),
          cacheLen: 0, cacheCap: mt * 2, cacheHash: [], cacheQ: [], cacheExt: [],
          rpsLastOpp: s.cfg.duelGame === 1 ? 8 : 3, kind: 0, model: null, histExt: [],
          crateSmash: false, heading: 1, histCrate: null,
          hp: 0, dmOut: false, hitDealt: false, hits: 0, outTick: 0, histHit: null,
          dmDodge: false, dmStun: false, defTick: 0, histDef: null,
          harvested: false, harvests: 0, histHarvest: null, rams: 0,
          carrying: false, delivered: false, pickups: 0, delivers: 0, histDeliver: null, drafts: 0,
        };
        if (s.mode.smashReward !== 0) car.histCrate = new Array(mt).fill(0);
        if (s.mode.harvestReward !== 0) car.histHarvest = new Array(mt).fill(0);
        if (s.mode.deliverReward !== 0) car.histDeliver = new Array(mt).fill(0);
        if (s.mode.carHp > 0) {
          car.hp = s.mode.carHp;
          if (s.mode.hitReward !== 0) car.histHit = new Array(mt).fill(0);
          if (s.mode.hitPenalty !== 0) car.histDef = new Array(mt).fill(0);
        }
        car.kind = (probe && i === 0) ? SCRIPTED_KIND : kindOf(id);
        if (car.kind === SCRIPTED_KIND) {
          car.script = (probe && i === 0) ? probe : (E.scripts.get(idKey(id)) || new Uint8Array(0));
          let m = 0; while (m < car.script.length && car.script[m] !== SCRIPT_SEP) m++;
          car.scriptMoves = m; car.duelRounds = 0;
          car.histExt = new Array(mt).fill(0);
        } else if (car.kind !== 0) {
          car.model = loadModel(E.nnW.get(idKey(id)), car.kind);
          car.histExt = new Array(mt).fill(0);
        }
        s.cars.push(car);
      }
      s.pbp = new Uint8Array((mt + 1) * n * 3); s.pbpLen = 0;
      s.rps = new Uint8Array(mt * 3 * (n < 2 ? 1 : n - 1)); s.rpsLen = 0;
      s.smashPerTick = (s.mode.smashReward !== 0 && s.mode.smashPayee === PAYEE_TEAM) ? new Array(mt + 1).fill(0) : [];
      s.harvestPerTick = (s.mode.harvestReward !== 0 && s.mode.harvestPayee === PAYEE_TEAM) ? new Array(mt + 1).fill(0) : [];
      s.deliverPerTick = (s.mode.deliverReward !== 0 && s.mode.deliverPayee === PAYEE_TEAM) ? new Array(mt + 1).fill(0) : [];
      writeSnapshot(s);
      const elim = s.mode.winCondition === WIN_ELIMINATION;
      while (s.tick < s.cfg.maxTicks) {
        let allDone = true;
        for (let i = 0; i < n; i++) if (!s.cars[i].finished && !(elim && s.cars[i].dmOut)) { allDone = false; break; }
        if (allDone) break;   // EVENT_COUNT: only WORK DONE (carry / harvest, 2026-10-03) finishes a car
        simulateTick(s);
        s.tick++;
        writeSnapshot(s);
      }
      const order = rankCars(s);
      if (s.cfg.training) applyQUpdates(s, order);
      const pbp = s.pbp.slice(0, s.pbpLen), rps = s.rps.slice(0, s.rpsLen);
      let subjectRank = 0;
      for (let r = 0; r < n; r++) if (order[r] === 0) { subjectRank = r; break; }
      // LastRace is a STORAGE slot per player: the per-mode readouts below are
      // only (re)written when their mode ran, so a race that does not arm a mode
      // leaves the PREVIOUS race's readout in place (getLastRaceRams etc. read
      // stale data) — mirrored exactly, the harness compares those getters.
      const prev = E.lastRace.get(String(player).toLowerCase());
      const lr = {
        tierTag: s.cfg.tierTag, training: s.cfg.training, ticks: s.tick, numCars: n, subjectRank,
        replayHash: replayHash(pbp, rps),
        rankIdx: order.slice(), steps: s.cars.map(c => c.steps), finishedFlags: s.cars.map(c => (c.finished ? 1 : 0)),
        dmHits: [], dmAlive: [], dmOutTick: [], harvests: [], rams: [], pickups: [], delivers: [], drafts: [],
      };
      if (prev) for (const k of ['dmHits', 'dmAlive', 'dmOutTick', 'harvests', 'rams', 'pickups', 'delivers', 'drafts']) lr[k] = prev[k];
      if (s.mode.winCondition === WIN_ELIMINATION) {
        lr.dmHits = s.cars.map(c => c.hits); lr.dmAlive = s.cars.map(c => (c.dmOut ? 0 : 1)); lr.dmOutTick = s.cars.map(c => c.outTick);
      }
      if (s.mode.winCondition === WIN_EVENT_COUNT) lr.harvests = s.cars.map(c => c.harvests);
      if (s.mode.ramEnabled) lr.rams = s.cars.map(c => c.rams);
      if (s.mode.carryEnabled) { lr.pickups = s.cars.map(c => c.pickups); lr.delivers = s.cars.map(c => c.delivers); }
      if (s.mode.draftEnabled) lr.drafts = s.cars.map(c => c.drafts);
      const replay = {
        player, ticks: s.tick, numCars: n, pbp, rps,
        modeFlags: replayModeFlags(s.mode), ripenTicks: s.mode.ripenTicks,
      };
      E.lastRace.set(String(player).toLowerCase(), Object.assign({ replay }, lr));
      E.events.push(replay);
      return {
        subjectRank, subjectFinished: s.cars[0].finished, subjectSteps: s.cars[0].steps,
        replay, lastRace: lr, order, scriptBad: s.scriptBad, maxTicks: s.cfg.maxTicks,
        cars: s.cars.map(c => ({ id: c.id, x: c.x, y: c.y, finished: c.finished, steps: c.steps, kind: c.kind, scriptMoves: c.scriptMoves })),
      };
    }
    E.runRace = runRace;
    E.getLastRace = (player) => E.lastRace.get(String(player).toLowerCase()) || null;

    // ---------------- brain management (QRaceEngine external surface)
    E.tabular = qTableOf;
    E.setTabular = (id, map) => { E.qTables.set(idKey(id), map); };
    E.getBrain = (id) => {
      const t = E.qTables.get(idKey(id)) || new Map();
      const hashes = [], packed = [];
      for (const [h, q] of t) {
        hashes.push(h >>> 0);
        packed.push(((q[0] & 0xFF) | ((q[1] & 0xFF) << 8) | ((q[2] & 0xFF) << 16) | ((q[3] & 0xFF) << 24)) >>> 0);
      }
      return { hashes, packed };
    };
    E.brainStats = (id) => {
      const t = E.qTables.get(idKey(id)) || new Map();
      const statesSeen = t.size;
      if (statesSeen === 0) return { statesSeen: 0, avgConfPct: 0, wallStates: 0 };
      let confSum = 0, wallStates = 0;
      for (const [h, q] of t) {
        let best = 0, bv = q[0];
        for (let k = 1; k < 4; k++) if (q[k] > bv) { bv = q[k]; best = k; }
        if (bv > 0) confSum += Math.floor(bv * 100 / 127);
        if (((h >>> (best * 4)) & 0xF) === 0) wallStates++;
      }
      return { statesSeen, avgConfPct: Math.floor(confSum / statesSeen), wallStates };
    };
    E.resetBrain = (id) => {
      const k = idKey(id), kind = kindOf(id);
      if (kind !== 0) { initModel(E.nnW.get(k), kind, E.nnSeed.get(k) || 0); return; }
      E.qTables.delete(k);
    };
    E.setBrainKind = (id, kind, seed) => {
      if (kind > 4) throw new Error('kind');
      const k = idKey(id);
      E.qTables.delete(k);
      E.brainKind.set(k, kind);
      if (kind === 0) { E.nnW.delete(k); E.nnSeed.delete(k); return; }
      E.nnSeed.set(k, seed >>> 0);
      const w = E.nnW.get(k) || [];
      initModel(w, kind, seed);
      E.nnW.set(k, w);
    };
    E.getNNBrain = (id) => ({ kind: kindOf(id), words: (E.nnW.get(idKey(id)) || []).slice() });
    E.setNNBrainWeights = (id, words) => {
      const kind = kindOf(id);
      if (kind === 0) throw new Error('not nn');
      if (words.length !== paramsOf(kind).nWords) throw new Error('len');
      E.nnW.set(idKey(id), words.map(w => BigInt(w)));
    };
    function promoteGeneric(parentId, childId, seed, fromKind) {
      if (kindOf(parentId) !== fromKind) throw new Error('parent kind');
      const dst = promoteModel(loadModel(E.nnW.get(idKey(parentId)), fromKind), fromKind);
      const k = idKey(childId), toKind = fromKind + 1;
      E.qTables.delete(k);
      E.brainKind.set(k, toKind);
      E.nnSeed.set(k, seed >>> 0);
      const w = E.nnW.get(k) || [];
      initModel(w, toKind, seed);
      flushModel(w, dst, toKind);
      E.nnW.set(k, w);
    }
    E.promoteBrain = (p, c, seed) => promoteGeneric(p, c, seed, 2);
    E.promoteToDodge = (p, c, seed) => promoteGeneric(p, c, seed, 3);
    E.breedBrains = (parentA, parentB, childId, seed, mutatePct, inheritPct) => {
      seed = seed >>> 0;
      // DUEL brains are inherited too (owner ruling 2026-09-28), before the
      // movement brain — mirror of BrainStore._inheritDuel: per duel row r
      // (RPS 0..3, Blotto 4..12) a seeded A/B coin, the inheritPct row drop,
      // then the movement brain's mutation (one action nudged -10..+10); an
      // exact clone (inheritPct 100, mutatePct 0) copies exactly.
      for (let r = 0; r < 13; r++) {
        const src = pseudoRandom(mixSeed((seed ^ 0xD0E1) >>> 0, r), 2) === 0 ? parentA : parentB;
        const ms = mixSeed((seed ^ 0xD0E2) >>> 0, r);
        const n = r < 4 ? 3 : 8;
        // young-brain row discount (owner ruling 2026-09-29): keep row r with
        // p = inheritPct/100 (salt 0xD0E3); a dropped row is BLANK, unmutated
        const keep = inheritPct >= 100 || pseudoRandom(mixSeed((seed ^ 0xD0E3) >>> 0, r), 100) < inheritPct;
        const q = keep ? (r < 4 ? rpsRow(src, r) : blotRow(src, r - 4)).slice() : new Array(n).fill(0);
        if (keep && mutatePct > 0 && pseudoRandom(ms, 100) < mutatePct) {
          const a = pseudoRandom(ms >>> 8, n);
          let v = q[a] + pseudoRandom(ms >>> 16, 21) - 10;
          if (v > 127) v = 127; if (v < -128) v = -128;
          q[a] = v;
        }
        const dst = r < 4 ? rpsRow(childId, r) : blotRow(childId, r - 4);
        for (let k = 0; k < n; k++) dst[k] = q[k];
      }
      const ka = kindOf(parentA);
      if (ka !== 0 || kindOf(parentB) !== 0) {
        if (!(ka === kindOf(parentB) && ka === kindOf(childId))) throw new Error('brain kind mismatch');
        const child = nnBreed(loadModel(E.nnW.get(idKey(parentA)), ka), loadModel(E.nnW.get(idKey(parentB)), ka), ka, seed, mutatePct);
        flushModel(E.nnW.get(idKey(childId)), child, ka);
        return;
      }
      if (kindOf(childId) !== 0) throw new Error('brain kind mismatch');
      // wipe the child FIRST (as the contract does), then read the parents'
      // tables LIVE: a parent that IS the child therefore reads the (growing)
      // child table, exactly like qStates/qTable storage reads in Solidity.
      E.qTables.delete(idKey(childId));
      const child = qTableOf(childId);
      const tbl = (id) => E.qTables.get(idKey(id)) || new Map();
      const A = tbl(parentA), B = tbl(parentB);
      const inherit = (from, other, flip) => {
        for (const [h, qFrom] of from) {             // live iteration == live st.length
          if (!flip && other.has(h)) continue;
          if (inheritPct < 100 && pseudoRandom(mixSeed((seed ^ 0xA11CE) >>> 0, h), 100) >= inheritPct) continue;
          let q;
          if (flip && other.has(h)) q = (pseudoRandom(mixSeed(seed, h), 2) === 0 ? qFrom : other.get(h)).slice();
          else q = qFrom.slice();
          const ms = mixSeed((seed ^ 0xBEEF) >>> 0, h);
          if (mutatePct > 0 && pseudoRandom(ms, 100) < mutatePct) {
            const a = pseudoRandom(ms >>> 8, 4);
            let v = q[a] + pseudoRandom(ms >>> 16, 21) - 10;
            if (v > 127) v = 127; if (v < -128) v = -128;
            q[a] = v;
          }
          child.set(h, q);
        }
      };
      inherit(A, B, true);    // A's states (coin-flip vs B)
      inherit(B, A, false);   // B-only states
    };
    E.getRpsBrain = (id) => {
      const table = [0, 1, 2, 3].map(st => rpsRow(id, st).slice());
      const k = idKey(id);
      return { table, wins: E.rpsWins.get(k) || 0, losses: E.rpsLosses.get(k) || 0, draws: E.rpsDraws.get(k) || 0 };
    };
    E.getBlotBrain = (id) => {
      const table = [0, 1, 2, 3, 4, 5, 6, 7, 8].map(st => blotRow(id, st).slice());
      const k = idKey(id);
      return { table, wins: E.rpsWins.get(k) || 0, losses: E.rpsLosses.get(k) || 0, draws: E.rpsDraws.get(k) || 0 };
    };
    E.nnQRow = (id, hash) => {
      const kind = kindOf(id);
      if (!(kind === 1 || kind === 2)) throw new Error('use nnQRow9');
      const m = loadModel(E.nnW.get(idKey(id)), kind), active = activeFromHash(hash);
      return toQRow(kind === 1 ? forwardLinear(m, active) : forwardMLPk(m, active, 2).q, 0xF);
    };
    E.nnQRow9 = (id, hash) => {
      if (kindOf(id) !== 3) throw new Error('not kind3');
      return toQRow(forwardMLPk(loadModel(E.nnW.get(idKey(id)), 3), activeFromHash(hash), 3).q, 0x1FF);
    };
    E.nnQRow10 = (id, hash) => {
      if (kindOf(id) !== 4) throw new Error('not kind4');
      return toQRow(forwardMLPk(loadModel(E.nnW.get(idKey(id)), 4), activeFromHash(hash), 4).q, 0x3FF);
    };
    E.duelOnce = (idA, idB, seed, duelGame, bo3, randomMask, freezeMask, noLearnMask, forceA, forceB) => {
      const s = {
        cfg: normCfg({ duelGame, bo3Duels: bo3 }), duelRandomMask: randomMask, duelFreezeMask: freezeMask,
        duelNoLearnMask: noLearnMask, duelForce: [forceA, forceB, 0, 0, 0, 0, 0, 0],
      };
      const init = duelGame === 1 ? 8 : 3;
      s.cars = [{ id: BigInt(idA), rpsLastOpp: init }, { id: BigInt(idB), rpsLastOpp: init }];
      return rpsDuel(s, 0, 1, seed >>> 0);
    };
    E.stateHash = (trackId, x, y, speed) => stateHash(E.getTrack(trackId), x, y, speed);
    // ---------------- SCRIPTED brain kind (QRaceEngine.registerScriptedCar /
    // scriptOf / validateScript; research/rules-modules.md §6)
    E.registerScriptedCar = (id, script) => {
      const k = idKey(id);
      if (E.scripts.has(k)) throw new Error('AlreadyScripted');
      const b = Uint8Array.from(script);
      let m = 0; while (m < b.length && b[m] !== SCRIPT_SEP) m++;
      if (m === 0 || m > 100 || b.length - m - 1 > 128) throw new Error('BadScript');
      E.qTables.delete(k); E.nnW.delete(k);
      E.brainKind.set(k, SCRIPTED_KIND);
      E.scripts.set(k, b);
    };
    E.scriptOf = (id) => E.scripts.get(idKey(id)) || new Uint8Array(0);
    /// QRaceRunner.validate: simulate `script` ALONE on `trackId` under the
    /// mode cfg (training forced off). Writes nothing: the race's LastRace and
    /// replay event are discarded (the replay is returned for the UI preview).
    E.validateScript = (trackId, script, modeCfg) => {
      const probe = Uint8Array.from(script);
      const PLAYER = '0x00000000000000000000000000000000000000ff';
      const prevLr = E.lastRace.get(PLAYER), nEv = E.events.length;
      const res = runRace(PLAYER, [0n], trackId, Object.assign({}, modeCfg || {}, { training: false }), probe);
      if (prevLr === undefined) E.lastRace.delete(PLAYER); else E.lastRace.set(PLAYER, prevLr);
      E.events.length = nEv;
      const moves = res.cars[0].scriptMoves;
      const illegalAt = res.scriptBad;
      const legal = illegalAt === 0 && moves !== 0 && moves <= res.maxTicks;
      const finishes = res.cars[0].finished;
      return { legal, finishes, finishTicks: finishes ? res.cars[0].steps : 0, illegalAt, replay: res.replay, lastRace: res.lastRace };
    };
    return E;
  }

  const RACE_REPLAY_SIG = 'RaceReplay(address,uint16,uint8,bytes,bytes,uint8,uint8)';
  const RACE_REPLAY_SIG_V1 = 'RaceReplay(address,uint16,uint8,bytes,bytes)';
  return {
    createEngine, buildTrackBytes, applyMode, buildMode, stateHash, TileTable: TT,
    keccak256, toHex, replayHash, pseudoRandom, mixSeed,
    topic: (sig) => toHex(keccak256(utf8(sig))),
    RACE_REPLAY_SIG, RACE_REPLAY_SIG_V1,
    nn: { initModel, loadModel, flushModel, activeFrom, activeFromHash, forwardLinear, forwardMLPk, toQRow,
          trainStepLinear, trainStepMLPk, nnBreed, promoteModel, LAYOUT },
    constants: { WIN_FINISH_ORDER, WIN_ELIMINATION, WIN_EVENT_COUNT, EV_SMASH, EV_HIT, EV_HARVEST, EV_DELIVER,
                 DEFAULT_RIPEN_TICKS, MAX_TICKS, CRATE, NOVA_CRATE, HURDLE, PLOT, PICKUP_ITEM, BELT },
  };
})();
/* ---------------------------------------------------------------------------
   WORLD DAILY MAZE (dailies v2, 2026-09-28) — byte-exact port of
   src/MazeGen.sol (carve / braid / openUp / starts / finish passes),
   src/WorldMazeGen.sol (the world's own classes on / beside the driving line),
   ClassMaze.analyze (addTrack BFS solvability + class-aware aliasing) and
   src/WorldDailyMaze.sol roll (seeds from (space, world, day, attempt), best
   of MAX_ROLL_ATTEMPTS, early stop at MAX_ALIAS_PCT). Pinned against Solidity
   by test/demo-parity.js (the "world daily maze" scenario dumps).
   ------------------------------------------------------------------------- */
const WORLD_MAZE = (() => {
  const C = QRACE_CHAIN, TT = C.TileTable;
  const F_WALL = 1, F_STICKY = 2, F_FINISH = 4, F_START = 8;
  const BOOST = 0x30, NONE = 0xFFFF;
  const C_ITEM = 1, C_DEPOSIT = 2, C_CRATE = 3, C_HURDLE = 4;
  const MAX_ALIAS_PCT = 25, MAX_ROLL_ATTEMPTS = 6;

  const rnd = (c, n) => { c.rng = (Math.imul(1103515245, c.rng) + 12345) >>> 0; return c.rng % n; };
  const at = (c, x, y) => c.tiles[y * c.w + x];
  const set = (c, x, y, v) => { c.tiles[y * c.w + x] = v; };
  function step(c, x, y, d, k) {
    let nx, ny;
    if (d === 0) { if (y < k + 1) return [false, 0, 0]; ny = y - k; nx = x; }
    else if (d === 1) { ny = y + k; nx = x; if (ny + 1 >= c.h) return [false, 0, 0]; }
    else if (d === 2) { if (x < k + 1) return [false, 0, 0]; nx = x - k; ny = y; }
    else { nx = x + k; ny = y; if (nx + 1 >= c.w) return [false, 0, 0]; }
    return [true, nx, ny];
  }
  function carve(c) {
    const stack = []; set(c, 1, c.h - 2, 0); stack.push((c.h - 2) * c.w + 1);
    while (stack.length) {
      const cur = stack[stack.length - 1], cx = cur % c.w, cy = Math.floor(cur / c.w);
      const opts = [];
      for (let d = 0; d < 4; d++) {
        const [ok, nx, ny] = step(c, cx, cy, d, 2);
        if (!ok || nx === 0 || ny === 0) continue;
        if ((at(c, nx, ny) & F_WALL) === 0) continue;
        opts.push(d);
      }
      if (!opts.length) { stack.pop(); continue; }
      const dir = opts[rnd(c, opts.length)];
      const [, wx, wy] = step(c, cx, cy, dir, 1), [, tx, ty] = step(c, cx, cy, dir, 2);
      set(c, wx, wy, 0); set(c, tx, ty, 0);
      stack.push(ty * c.w + tx);
    }
  }
  function wallCount(c, x, y) {
    let n = 0;
    for (let d = 0; d < 4; d++) { const [ok, nx, ny] = step(c, x, y, d, 1); if (!ok || (at(c, nx, ny) & F_WALL)) n++; }
    return n;
  }
  function braid(c) {
    for (let y = 1; y + 1 < c.h; y++) for (let x = 1; x + 1 < c.w; x++) {
      if (at(c, x, y) & F_WALL) continue;
      if (wallCount(c, x, y) !== 3) continue;
      for (let k = 0; k < 4; k++) {
        const d = (rnd(c, 4) + k) % 4;
        const [ok1, nx, ny] = step(c, x, y, d, 1), [ok2, fx, fy] = step(c, x, y, d, 2);
        if (!ok1 || !ok2 || nx === 0 || ny === 0 || fx === 0 || fy === 0) continue;
        if ((at(c, nx, ny) & F_WALL) === 0) continue;
        if (at(c, fx, fy) & F_WALL) continue;
        set(c, nx, ny, 0); break;
      }
    }
  }
  function openUp(c, pct) {
    for (let y = 1; y + 1 < c.h; y++) for (let x = 1; x + 1 < c.w; x++) {
      if ((at(c, x, y) & F_WALL) === 0) continue;
      if (rnd(c, 100) < pct) set(c, x, y, 0);
    }
  }
  function placeStarts(c) {
    let placed = 0, y = c.h - 2;
    while (placed < 4) {
      for (let x = 1; x + 1 < c.w && placed < 4; x++) { if (at(c, x, y) !== 0) continue; set(c, x, y, F_START); placed++; }
      if (y === 1) break; y--;
    }
    if (placed !== 4) throw new Error('starts');
  }
  function placeFinish(c) {
    for (let y = 1; y + 1 < c.h; y++) {
      for (let x = c.w - 2; x >= 1; x--) if (at(c, x, y) === 0) { set(c, x, y, F_FINISH); return; }
    }
    throw new Error('finish');
  }
  function bfs(c) {
    const n = c.w * c.h, dist = new Array(n).fill(NONE), q = [];
    for (let i = 0; i < n; i++) if (c.tiles[i] & F_FINISH) { dist[i] = 0; q.push(i); }
    for (let h = 0; h < q.length; h++) {
      const cur = q[h];
      for (let d = 0; d < 4; d++) {
        const [ok, nx, ny] = step(c, cur % c.w, Math.floor(cur / c.w), d, 1);
        if (!ok) continue;
        const ni = ny * c.w + nx;
        if ((c.tiles[ni] & F_WALL) || dist[ni] !== NONE) continue;
        dist[ni] = dist[cur] + 1; q.push(ni);
      }
    }
    return dist;
  }
  function line(c) {
    const n = c.w * c.h, dist = bfs(c);
    let s0 = n, s1 = n;
    for (let i = 0; i < n; i++) { if ((c.tiles[i] & F_START) === 0) continue; if (s0 === n) s0 = i; else { s1 = i; break; } }
    const st = (s1 !== n && dist[s1] < dist[s0]) ? s1 : s0;
    const L = { pos: new Array(n).fill(0), cells: new Array(n).fill(0), dirOut: new Array(n).fill(0), n: 0, startCell: st };
    if (st === n || dist[st] === NONE) return L;
    let cur = st, p = 0; L.cells[0] = st;
    while (dist[cur] !== 0) {
      const cx = cur % c.w, cy = Math.floor(cur / c.w);
      for (let d = 0; d < 4; d++) {
        const [ok, nx, ny] = step(c, cx, cy, d, 1);
        if (!ok) continue;
        const ni = ny * c.w + nx;
        if (dist[ni] === dist[cur] - 1) { L.dirOut[p] = d; cur = ni; break; }
      }
      if (dist[cur] === 0) break;
      p++; L.cells[p] = cur; L.pos[cur] = p;
    }
    L.n = p;
    return L;
  }
  const straight = (L, p) => L.dirOut[p - 1] === L.dirOut[p];
  const tileAt = (c, L, p) => c.tiles[L.cells[p]];
  function corridor(c, L, p) {
    const i = L.cells[p], x = i % c.w, y = Math.floor(i / c.w), d = L.dirOut[p];
    const [a, b] = d < 2 ? [2, 3] : [0, 1];
    const [oka, ax, ay] = step(c, x, y, a, 1), [okb, bx, by] = step(c, x, y, b, 1);
    const wa = !oka || (c.tiles[ay * c.w + ax] & F_WALL) !== 0;
    const wb = !okb || (c.tiles[by * c.w + bx] & F_WALL) !== 0;
    return wa && wb;
  }
  function fits(c, L, p, cls) {
    if (tileAt(c, L, p) !== 0) return false;
    if (cls === C_CRATE) return straight(L, p);
    if (cls === C_HURDLE) return straight(L, p) && corridor(c, L, p) && tileAt(c, L, p - 1) === 0 && tileAt(c, L, p + 1) === 0;
    return true;
  }
  function placeOnLine(c, L, s) {
    const k = s.items + s.deposits + s.crates + s.hurdles;
    if (k === 0) return true;
    const left = [s.items, s.deposits, s.crates, s.hurdles];
    let last = 0, rr = 0;
    for (let j = 0; j < k; j++) {
      let cls = 0;
      while (cls === 0) { if (left[rr % 4] !== 0) { left[rr % 4]--; cls = (rr % 4) + 1; } rr++; }
      let p = Math.floor((j + 1) * L.n / (k + 1));
      if (p < 2) p = 2;
      if (last !== 0 && p < last + 3) p = last + 3;
      let placed = false;
      for (; p + 1 <= L.n; p++) {
        if (!fits(c, L, p, cls)) continue;
        c.tiles[L.cells[p]] = cls === C_ITEM ? 0x90 : cls === C_DEPOSIT ? 0xA0 : cls === C_CRATE ? 0xF0 : 0xE0;
        last = p; placed = true; break;
      }
      if (!placed) return false;
    }
    return true;
  }
  function clearOfBarriers(c, L, p) {
    const lo = p > 2 ? p - 2 : 1, hi = p + 2 > L.n ? L.n : p + 2;
    for (let q = lo; q <= hi; q++) { const b = tileAt(c, L, q); if (b === 0xF0 || b === 0xE0) return false; }
    return true;
  }
  function placeBoosts(c, L, want) {
    let placed = 0, lastDir = 5, runLen = 0;
    for (let p = 1; p <= L.n && placed < want; p++) {
      const d = L.dirOut[p];
      runLen = d === lastDir ? runLen + 1 : 0;
      lastDir = d;
      if (runLen === 2 && tileAt(c, L, p) === 0 && clearOfBarriers(c, L, p)) { c.tiles[L.cells[p]] = BOOST; placed++; runLen = 0; }
    }
  }
  function beside(c, L, i) {
    if (c.tiles[i] !== 0 || L.pos[i] !== 0) return false;
    const x = i % c.w, y = Math.floor(i / c.w);
    for (let d = 0; d < 4; d++) {
      const [ok, nx, ny] = step(c, x, y, d, 1);
      if (!ok) continue;
      const ni = ny * c.w + nx;
      if (L.pos[ni] !== 0 && c.tiles[ni] !== 0xE0) return true;
    }
    return false;
  }
  function placeBeside(c, L, want, b, mustPlace) {
    if (want === 0) return true;
    let placed = 0, guard = 0;
    while (placed < want && guard++ < 200) {
      const i = (1 + rnd(c, c.h - 2)) * c.w + 1 + rnd(c, c.w - 2);
      if (!beside(c, L, i)) continue;
      c.tiles[i] = b; placed++;
    }
    for (let i = 0; i < c.tiles.length && placed < want; i++) { if (!beside(c, L, i)) continue; c.tiles[i] = b; placed++; }
    return !mustPlace || placed === want;
  }
  function placeGoo(c, L, want, offLine) {
    let placed = 0, guard = 0;
    while (placed < want && guard++ < 400) {
      const i = (1 + rnd(c, c.h - 2)) * c.w + 1 + rnd(c, c.w - 2);
      if (c.tiles[i] !== 0) continue;
      const p = L.pos[i];
      if (p !== 0 && (offLine || !clearOfBarriers(c, L, p))) continue;
      c.tiles[i] = F_STICKY; placed++;
    }
  }
  /// spec: {w,h,openPct,goo,gooOffLine,boosts,crates,hurdles,items,deposits,plots,reservedClass,reservedCount,maxTicks}
  // ---- WorldFamilyGen (family-draw dailies, 2026-09-30): byte-exact port.
  const FAM_MAX = 6;
  function familyGen(family, seed) {
    const pre = enc.encode('wfam');
    const hb = C.keccak256(Uint8Array.from([...pre, family & 255, (seed >>> 24) & 255, (seed >>> 16) & 255, (seed >>> 8) & 255, seed & 255]));
    let R = 0n; for (const b of hb) R = (R << 8n) | BigInt(b);
    let g;
    if (family === 1) g = flowTiles(FLOW.TRIAL, R);
    else if (family === 2) g = flowTiles(FLOW.SDAILY, R);    // W2 speed daily (STRIAL, 13-stride boost lanes west; 2026-10-04)
    else if (family === 3) g = flowTiles(FLOW.HTRIAL2, R);   // W3 v2
    else if (family === 4) g = flowTiles(FLOW.CTRIAL2, R);   // W4 v2
    else if (family === 5) g = flowTiles(FLOW.DMIX2, R);    // W5 two-delivery daily (2026-10-04)
    else if (family === 6) g = flowTiles(FLOW.FTRIAL, R);   // W6 flow farm Trial family (2026-10-03)
    else return { tiles: new Uint8Array(0), w: 0, h: 0, ok: false };
    g.ok = true;
    return g;
  }
  /// WorldBuilder.venturiTiles (byte-exact)
  function venturiTiles(gooMask, sy) {
    const t = new Uint8Array(169).fill(0x11), S_ = (x, y, b) => { t[y * 13 + x] = b; };
    for (let x = 1; x <= 11; x++) { S_(x, 1, 0x10); S_(x, 11, 0x10); }
    for (let y = 1; y <= 11; y++) { S_(1, y, 0x10); S_(11, y, 0x10); }
    for (let y = 2; y <= 10; y++) S_(2, y, 0x12);
    for (let k = 0; k < 9; k++) if ((gooMask >> k) & 1) S_(10, 2 + k, 0x12);
    S_(1, sy, 0x18); S_(11, 6, 0x14);
    return t;
  }
  // ---- FlowTracks (script/FlowTracks.sol) byte-exact port: program() + paint()
  const FLOW = { TURNS: 0, J1: 1, J3: 2, GOO: 3, TRIAL: 4, HJ1: 5, HJ2: 6, HTRIAL: 7, CJ1: 8, CW: 9, CTRIAL: 10,
    // 2026-10-02: W2 speed, W3 / W4 v2 verb families (FlowTracks._program2)
    SBOOST: 11, SSLICK: 12, STRIAL: 13, HRUN: 14, HJUNC: 15, HJOG: 16, HTRIAL2: 17, CRUN: 18, CJUNC: 19, CJOG: 20, CTRIAL2: 21,
    // 2026-10-03: W5 carry / W6 field on the flow convention (FlowTracks._workProgram)
    DSLOW: 22, DLANE: 23, DTRIAL: 24, FFIELD: 25, FTRIAL: 26,
    // 2026-10-04 (lane ghosts-dailies): the W2 / W5 DAILY families (dailies-difficulty §7)
    SDAILY: 27, DMIX2: 28 };
  const FLOW_NAMES = ['turns', 'j1', 'j3', 'goo', 'trial', 'hj1', 'hj2', 'htrial', 'cj1', 'cw', 'ctrial',
    'sboost', 'sslick', 'strial', 'hrun', 'hjunc', 'hjog', 'htrial2', 'crun', 'cjunc', 'cjog', 'ctrial2',
    'dslow', 'dlane', 'dtrial', 'fe5', 'ft6', 'sdaily', 'dmix2'];
  function flowProgram(kind, seed) {
    const pre = enc.encode('w1flow.' + FLOW_NAMES[kind]);
    const sb = []; let sv = BigInt.asUintN(256, BigInt(seed));
    for (let i = 31; i >= 0; i--) sb[i] = Number((sv >> BigInt(8 * (31 - i))) & 255n);
    const hb = C.keccak256(Uint8Array.from([...pre, ...sb]));
    let r = 0n; for (const b of hb) r = (r << 8n) | BigInt(b);
    const take = (n) => { const v = Number(r % BigInt(n)); r /= BigInt(n); return v; };
    const p = { lead: 0, ops: [], leadOb: 0, obByte: 0 };
    const push = (op, a, b, c) => p.ops.push({ op, a, b, c });
    if (kind >= FLOW.SBOOST) return flowProgram2(kind, take, p, push);
    if (kind === FLOW.TURNS) {
      p.lead = 2 + take(5);
      const m = 2 + take(2);
      for (let i = 0; i < m; i++) { push(3, 2 + take(4), 0, 0); push(2, 2 + take(4), 0, 0); }
      return p;
    }
    let nJ, jm = 0, vm = 0;
    if (kind === FLOW.TRIAL) {
      p.lead = 2 + take(5);
      nJ = 3 + take(2);
      const nj = 1 + take(2);
      for (let i = 0; i < nj; i++) jm |= 1 << (1 + take(nJ - 1));
    } else if (kind === FLOW.HTRIAL || kind === FLOW.CTRIAL) {
      p.lead = 2 + take(3); nJ = 1; vm = 1;
    } else if (kind === FLOW.J1 || kind === FLOW.HJ1 || kind === FLOW.CJ1) nJ = 1;
    else if (kind === FLOW.J3) nJ = 3;
    else if (kind === FLOW.CW || kind === FLOW.HJ2) nJ = 2;
    else nJ = 2 + take(2);
    for (let j = 0; j < nJ; j++) {
      if ((jm >> j) & 1) { push(2, 2 + take(4), 0, 0); push(3, 1, 0, 0); }
      else if (j > 0) push(3, 1, 0, 0);
      let tex = 0;
      if (kind === FLOW.TRIAL) tex = take(2);
      else if (kind === FLOW.GOO) tex = 1;
      else if (kind === FLOW.HJ1 || kind === FLOW.HJ2) tex = 2;
      else if (kind === FLOW.CJ1) tex = 3;
      else if (kind === FLOW.CW) tex = 4;
      else if (kind === FLOW.HTRIAL) { if ((vm >> j) & 1) tex = 2; }
      else if (kind === FLOW.CTRIAL) { if ((vm >> j) & 1) tex = 3 + take(2); }
      const s = 5 + 2 * take(3);
      const f = take(2);
      push(1, s, f, tex);
    }
    return p;
  }
  /** FlowTracks._program2 (the 2026-10-02 kinds; the ORDER of takes is the format) */
  /** FlowTracks._workProgram (2026-10-03: W5 carry; the ORDER of takes is the format) */
  function workProgram(kind, take, p, push) {
    const carryJ = (deposit, laneMode) => {
      const s = 5 + 2 * take(2), f = take(2), onFast = laneMode === 2 ? take(2) : laneMode;
      push(1, s, f, 20 + (deposit ? 2 : 0) + (onFast === 1 ? 0 : 1));
      return onFast;
    };
    p.lead = 2 + take(5);
    if (kind === FLOW.DMIX2) {   // W5 daily: item / deposit / item / deposit, each pair on OPPOSITE lane types
      const nj = 1 + take(2);
      let jm = 0;
      for (let i = 0; i < nj; i++) jm |= 1 << (1 + take(3));
      let itemFast = 0;
      for (let j = 0; j < 4; j++) {
        if ((jm >> j) & 1) { push(2, 2 + take(4), 0, 0); push(3, 1, 0, 0); }
        else if (j > 0) push(3, 1, 0, 0);
        if (j % 2 === 0) itemFast = carryJ(false, 2);
        else carryJ(true, 1 - itemFast);
      }
      return p;
    }
    if (kind >= FLOW.FFIELD) {   // W6: plot pockets EAST of down runs (op 4)
      const w1j = () => { const s = 5 + 2 * take(2), f = take(2); push(1, s, f, take(2)); push(3, 1, 0, 0); };
      const pocketRun = () => { const d = 3 + take(3); push(4, d, 2 + take(d - 2), 0); };
      w1j();
      if (kind === FLOW.FFIELD) {
        if (take(2) === 1) push(2, 2 + take(4), 0, 0);
        const d = 5 + take(3);
        push(4, d, 2, 4 + take(d - 4));
      } else { pocketRun(); push(2, 2 + take(4), 0, 0); pocketRun(); }
      return p;
    }
    if (kind !== FLOW.DTRIAL) {
      const lane = kind === FLOW.DSLOW ? 0 : 2;   // DLANE: fast or slow head at random
      carryJ(false, lane);
      if (take(2) === 0) push(2, 2 + take(4), 0, 0);
      push(3, 1, 0, 0);
      carryJ(true, lane);
      return p;
    }
    const nj = 1 + take(2);
    let jm = 0;
    for (let i = 0; i < nj; i++) jm |= 1 << (1 + take(2));
    const wpos = take(3);
    let deposit = false;
    for (let j = 0; j < 3; j++) {
      if ((jm >> j) & 1) { push(2, 2 + take(4), 0, 0); push(3, 1, 0, 0); }
      else if (j > 0) push(3, 1, 0, 0);
      if (j === wpos) { const tex = take(2), s = 5 + 2 * take(3); push(1, s, take(2), tex); }
      else { carryJ(deposit, 2); deposit = true; }
    }
    return p;
  }
  function flowProgram2(kind, take, p, push) {
    if (kind >= FLOW.DSLOW && kind !== FLOW.SDAILY) return workProgram(kind, take, p, push);
    const boostStride = () => (take(2) === 1 ? 13 : 7);
    if (kind <= FLOW.STRIAL || kind === FLOW.SDAILY) {
      if (kind === FLOW.STRIAL || kind === FLOW.SDAILY) {   // SDAILY: every 13-stride boost-vs-road lane WEST
        p.lead = 2 + take(5);
        const nJ = 3 + take(2);
        let jm = 0;
        const nj = 1 + take(2);
        for (let i = 0; i < nj; i++) jm |= 1 << (1 + take(nJ - 1));
        const bpos = take(nJ);
        let gpos = take(nJ - 1); if (gpos >= bpos) gpos++;
        let b2pos = take(nJ - 2);   // the k-th position that is neither bpos nor gpos
        for (let j = 0; j <= b2pos; j++) if (j === bpos || j === gpos) b2pos++;
        for (let j = 0; j < nJ; j++) {
          if ((jm >> j) & 1) { push(2, 2 + take(4), 0, 0); push(3, 1, 0, 0); }
          else if (j > 0) push(3, 1, 0, 0);
          let tex, s;
          if (j === bpos) { tex = 6; s = 13; }
          else if (j === b2pos) { tex = 5 + take(2); s = boostStride(); }
          else if (j === gpos) { tex = 8; s = 5 + 2 * take(3); }
          else { tex = [0, 1, 5, 6, 8][take(5)]; s = tex === 5 || tex === 6 ? boostStride() : 5 + 2 * take(3); }
          let f = take(2);
          if (kind === FLOW.SDAILY && tex === 6 && s === 13) f = 1;
          push(1, s, f, tex);
        }
        return p;
      }
      p.lead = 2 + take(5);
      const jog = take(2) === 1;
      const tex = [0, 0], st = [0, 0];
      let n;
      if (kind === FLOW.SBOOST) { n = 1 + take(2); for (let j = 0; j < n; j++) tex[j] = 5 + take(2); }
      else { n = 2; tex[0] = 8; tex[1] = 8; st[0] = 5 + 2 * take(3); st[1] = 5 + 2 * take(3); }
      for (let j = 0; j < n; j++) {
        if (j === 1 && jog) { push(2, 2 + take(4), 0, 0); push(3, 1, 0, 0); }
        else if (j > 0) push(3, 1, 0, 0);
        const s = st[j] !== 0 ? st[j] : boostStride();
        push(1, s, take(2), tex[j]);
      }
      return p;
    }
    const hurdle = kind <= FLOW.HTRIAL2;
    p.obByte = hurdle ? 0xE0 : 0xF0;
    const fam = hurdle ? kind - FLOW.HRUN : kind - FLOW.CRUN;
    const segRun = () => {
      const d = 3 + take(3), i = hurdle ? 1 + take(d - 1) : 2 + take(d - 1);
      let i2 = 0; if (take(2) === 1 && i + 2 <= (hurdle ? d - 1 : d)) i2 = i + 2;
      push(3, d, i, i2);
    };
    const segJog = () => {
      const k = 3 + take(3), j = hurdle ? 2 + take(k - 2) : 2 + take(k - 1);
      let j2 = 0; if (take(2) === 1 && j + 2 <= (hurdle ? k - 1 : k)) j2 = j + 2;
      push(2, k, j, j2); push(3, 1, 0, 0);
    };
    const segJunc = () => { const s = 5 + 2 * take(3), f = take(2); push(1, s, f, hurdle ? 2 : 10); };
    const leadOb = (L) => (hurdle ? (L >= 4 ? 4 + take(L - 3) : 0) : (L >= 3 ? 4 + take(Math.min(L, 4) - 2) : 0));
    if (fam === 0) segRun();
    else if (fam === 1) {
      const n = 1 + take(2);
      for (let i = 0; i < n; i++) { if (i > 0) push(3, 1, 0, 0); if (take(2) === 1) segJunc(); else segRun(); }
    } else if (fam === 2) {
      p.lead = 3 + take(3); p.leadOb = leadOb(p.lead); segJog(); push(3, 1, 0, 0);
    } else {
      p.lead = 2 + take(4);
      if (take(2) === 1) p.leadOb = leadOb(p.lead);
      const east = p.leadOb === 0 ? true : take(2) === 1;
      const downJunc = take(2) === 1;
      const down = () => (downJunc ? segJunc() : segRun());
      if (east && take(2) === 1) { segJog(); down(); }
      else { down(); if (east) { push(3, 1, 0, 0); segJog(); } }
    }
    return p;
  }
  function flowPaint(p) {
    let c, y, maxX;
    if (p.lead === 0) { c = 3; y = 1; maxX = 3; } else { c = p.lead + 1; y = 2; maxX = c; }
    for (const o of p.ops) {
      if (o.op === 1) { y += o.a; if (c + 1 > maxX) maxX = c + 1; }
      else if (o.op === 2) { c += o.a; y += 2; if (c > maxX) maxX = c; }
      else { if (o.op === 4 && o.b && c + 1 > maxX) maxX = c + 1; y += o.a; }
    }
    const W = maxX + 3, H = y + 3, t = new Uint8Array(W * H).fill(0x01);
    const S_ = (x, yy, b) => { t[yy * W + x] = b; };
    if (p.lead === 0) { c = 3; y = 1; S_(3, 1, 0x18); }
    else {
      S_(1, 1, 0x12); S_(2, 1, 0x18);
      for (let x = 3; x <= p.lead + 1; x++) S_(x, 1, 0x10);
      if (p.leadOb) S_(p.leadOb, 1, p.obByte);
      c = p.lead + 1; S_(c, 2, 0x10); y = 2;
    }
    for (const o of p.ops) {
      if (o.op === 1) {
        const [fast, slow] = o.c === 1 || o.c === 2 || o.c === 10 ? [0x10, 0x12]
          : o.c === 5 ? [0x30, 0x20] : o.c === 6 ? [0x30, 0x10] : o.c === 8 ? [0x20, 0x12] : [0x20, 0x10];
        const S = o.a, R = y + 1;
        S_(c, R, 0x10);
        const [fx, sx] = o.b === 1 ? [c - 1, c + 1] : [c + 1, c - 1];
        for (let rr = R; rr < R + S - 1; rr++) { S_(fx, rr, fast); S_(sx, rr, slow); }
        if (fast === 0x30) S_(fx, R + S - 2, 0x10);   // boost strip ends in road (no speed-3 spacer hop)
        const mid = R + Math.floor(S / 2);
        if (o.c === 2 || o.c === 4 || o.c === 10) { const ob = o.c === 2 ? 0xE0 : 0xF0; S_(c - 1, mid, ob); S_(c, mid, ob); S_(c + 1, mid, ob); }
        else if (o.c === 3) S_(fx, mid, 0xF0);
        else if (o.c >= 20) S_(o.c % 2 === 0 ? fx : sx, R, o.c < 22 ? 0x90 : 0xA0);   // W5 carry head (2026-10-03)
        S_(c - 1, R + S - 1, 0x10); S_(c, R + S - 1, 0x10); S_(c + 1, R + S - 1, 0x10);
        y = R + S - 1;
      } else if (o.op === 2) {
        const k = o.a;
        S_(c, y + 1, 0x10);
        for (let x = c; x <= c + k; x++) S_(x, y + 2, 0x10);
        if (o.b) S_(c + o.b, y + 2, p.obByte);
        if (o.c) S_(c + o.c, y + 2, p.obByte);
        c += k; y += 2;
      } else {
        for (let d = 1; d <= o.a; d++) S_(c, y + d, 0x10);
        const [ox, ob] = o.op === 4 ? [c + 1, 0xD0] : [c, p.obByte];   // op 4: PLOT pockets east of the run
        if (o.b) S_(ox, y + o.b, ob);
        if (o.c) S_(ox, y + o.c, ob);
        y += o.a;
      }
    }
    S_(c, y + 1, 0x14);
    return { tiles: t, w: W, h: H };
  }
  const flowTiles = (kind, seed) => flowPaint(flowProgram(kind, seed));
  /** WorldFamilyGen.laneLadder (W5 lane ladder; fastLeft / onFast as 0/1 arrays) */
  function laneLadder(S, fastLeft, content, onFast) {
    let h = 4; for (const s of S) h += s + 1;
    const t = new Uint8Array(7 * h).fill(0x11), S_ = (x, y, b) => { t[y * 7 + x] = b; };
    S_(3, 1, 0x18);
    let R = 2;
    S.forEach((s, j) => {
      S_(3, R, 0x10);
      const [fx, sx] = fastLeft[j] ? [2, 4] : [4, 2];
      for (let y = R; y <= R + s - 2; y++) { S_(fx, y, 0x20); S_(sx, y, 0x10); }
      if (content[j]) S_(onFast[j] ? fx : sx, R, content[j]);
      S_(2, R + s - 1, 0x10); S_(3, R + s - 1, 0x10); S_(4, R + s - 1, 0x10);
      R += s; S_(3, R, 0x10); R += 1;
    });
    S_(3, R, 0x14);
    return { tiles: t, w: 7, h };
  }

  function generate(s, seed) {
    if (s.w === 1) return familyGen(s.h, seed >>> 0);
    const w = s.w % 2 === 0 ? s.w - 1 : s.w, h = s.h % 2 === 0 ? s.h - 1 : s.h;
    const c = { w, h, rng: (seed >>> 0) === 0 ? 1 : seed >>> 0, tiles: new Uint8Array(w * h).fill(F_WALL) };
    carve(c); braid(c); openUp(c, s.openPct); placeStarts(c); placeFinish(c);
    const L = line(c);
    const out = (ok) => ({ tiles: c.tiles, w, h, ok, line: L });
    if (L.n < 3) return out(false);
    if (!placeOnLine(c, L, s)) return out(false);
    placeBoosts(c, L, s.boosts);
    if (!placeBeside(c, L, s.plots, 0xD0, true)) return out(false);
    placeBeside(c, L, s.reservedCount, s.reservedClass, false);
    placeGoo(c, L, s.goo, !!s.gooOffLine);
    return out(true);
  }

  // ---- ClassMaze
  const blocking = (b) => TT.movementBlocking(b);
  function nb(w, h, x, y, k, d) {
    if (k === 0) { if (y < d) return [false, 0]; y -= d; }
    else if (k === 1) { y += d; if (y >= h) return [false, 0]; }
    else if (k === 2) { if (x < d) return [false, 0]; x -= d; }
    else { x += d; if (x >= w) return [false, 0]; }
    return [true, y * w + x];
  }
  function flag(b) {
    if (TT.fireable(b) || TT.traversable(b) || TT.isWall(b)) return 0;
    if (TT.isSticky(b)) return 1;
    if (TT.speed(b) >= 3) return 2;
    if (TT.isFinish(b)) return 3;
    if (TT.isPaint(b)) return 6;
    return 4;
  }
  function distances(tiles, w, h) {
    const n = w * h, dist = new Array(n).fill(NONE), q = [];
    for (let i = 0; i < n; i++) if (TT.isFinish(tiles[i])) { dist[i] = 0; q.push(i); }
    for (let hd = 0; hd < q.length; hd++) {
      const cur = q[hd], nd = dist[cur] + 1, cx = cur % w, cy = Math.floor(cur / w);
      for (let k = 0; k < 4; k++) {
        const [ok, ni] = nb(w, h, cx, cy, k, 1);
        if (!ok) continue;
        const b = tiles[ni];
        if (TT.traversable(b)) {
          const [okj, ji] = nb(w, h, cx, cy, k, 2);
          if (!okj || blocking(tiles[ji]) || dist[ji] !== NONE) continue;
          dist[ji] = nd; q.push(ji); continue;
        }
        if (blocking(b) || dist[ni] !== NONE) continue;
        dist[ni] = nd; q.push(ni);
      }
    }
    return dist;
  }
  function analyze(tiles, w, h) {
    const n = w * h, dist = distances(tiles, w, h);
    let anyStart = false, solvable = true;
    for (let i = 0; i < n; i++) { if (!TT.isStart(tiles[i])) continue; anyStart = true; if (dist[i] === NONE) solvable = false; }
    solvable = solvable && anyStart;
    const hashes = [], masks = [];
    for (let i = 0; i < n; i++) {
      const b = tiles[i], di = dist[i];
      if (di === NONE || blocking(b) || TT.isFinish(b)) continue;
      const cx = i % w, cy = Math.floor(i / w), tgt = new Array(8).fill(NONE);
      let key = 0, bd = di;
      for (let k = 0; k < 4; k++) {
        const [ok, ni] = nb(w, h, cx, cy, k, 1);
        if (!ok) continue;
        const b2 = tiles[ni];
        key |= flag(b2) << (k * 4);
        let t = NONE, slot = k;
        if (TT.traversable(b2)) { const [okj, ji] = nb(w, h, cx, cy, k, 2); if (okj && !blocking(tiles[ji])) { t = dist[ji]; slot = 4 + k; } }
        else if (!blocking(b2)) t = dist[ni];
        if (t === NONE) continue;
        tgt[slot] = t;
        if (t < bd) bd = t;
      }
      if (bd >= di) continue;
      let mask = 0;
      for (let k = 0; k < 8; k++) if (tgt[k] === bd) mask |= 1 << k;
      hashes.push(key >>> 0); masks.push(mask);
    }
    const m = hashes.length;
    if (m === 0) return { solvable, aliasPct: 100 };
    const groups = new Map();
    for (let i = 0; i < m; i++) { const g = groups.get(hashes[i]) || new Set(); g.add(masks[i]); groups.set(hashes[i], g); }
    let conflicted = 0;
    for (let i = 0; i < m; i++) { for (const v of groups.get(hashes[i])) if ((v & masks[i]) === 0) { conflicted++; break; } }
    return { solvable, aliasPct: Math.floor(conflicted * 100 / m) };
  }

  // ---- WorldDailyMaze
  const enc = new TextEncoder();
  function previewSeed(space, worldId, day, attempt) {
    const pre = enc.encode('maze-runners-world-daily');
    const b = [...pre, space & 0xFF, (worldId >>> 24) & 255, (worldId >>> 16) & 255, (worldId >>> 8) & 255, worldId & 255,
      (day >>> 24) & 255, (day >>> 16) & 255, (day >>> 8) & 255, day & 255, ...new Array(31).fill(0), attempt & 255];
    const hsh = C.keccak256(Uint8Array.from(b));
    return ((hsh[28] << 24) | (hsh[29] << 16) | (hsh[30] << 8) | hsh[31]) >>> 0;
  }
  /// WorldDailyMaze.roll without storage: the day's kept candidate (or ok=false).
  function roll(space, worldId, day, spec) {
    let best = null, bestAlias = 101, bestAttempt = 0;
    for (let a = 0; a < MAX_ROLL_ATTEMPTS; a++) {
      const g = generate(spec, previewSeed(space, worldId, day, a));
      if (!g.ok) continue;
      const an = analyze(g.tiles, g.w, g.h);
      if (!an.solvable) continue;
      if (an.aliasPct < bestAlias) { bestAlias = an.aliasPct; best = g; bestAttempt = a; }
      if (an.aliasPct <= MAX_ALIAS_PCT || spec.w === 1) break;
    }
    if (!best) return { ok: false };
    return { ok: true, tiles: best.tiles, w: best.w, h: best.h, aliasPct: bestAlias, attempt: bestAttempt, maxTicks: spec.maxTicks || 0 };
  }
  /// WorldDailyMaze.drawSeed(k, attempt): uint32(keccak("maze-runners-wager-draw", bytes32 k, uint256 attempt)).
  /// `k` = the settle key (BigInt or 0x-hex): keccak(blockhash, player, world, day).
  function drawSeed(k, attempt) {
    const pre = enc.encode('maze-runners-wager-draw');
    let x = BigInt.asUintN(256, BigInt(k));
    const kb = new Array(32);
    for (let i = 31; i >= 0; i--) { kb[i] = Number(x & 0xFFn); x >>= 8n; }
    const ab = new Array(32).fill(0);
    let y = BigInt(attempt);
    for (let i = 31; i >= 0 && y > 0n; i--) { ab[i] = Number(y & 0xFFn); y >>= 8n; }
    const hsh = C.keccak256(Uint8Array.from([...pre, ...kb, ...ab]));
    return ((hsh[28] << 24) | (hsh[29] << 16) | (hsh[30] << 8) | hsh[31]) >>> 0;
  }
  /// WorldDailyMaze.draw without storage: the daily ghost wager's SETTLE-TIME
  /// track (owner ruling 2026-10-04) — the roll's candidate rule with seeds
  /// drawSeed(k, a). ok=false: no valid candidate (WorldLoops falls back to a rung).
  function draw(spec, k) {
    let best = null, bestAlias = 101;
    for (let a = 0; a < MAX_ROLL_ATTEMPTS; a++) {
      const g = generate(spec, drawSeed(k, a));
      if (!g.ok) continue;
      const an = analyze(g.tiles, g.w, g.h);
      if (!an.solvable) continue;
      if (an.aliasPct < bestAlias) { bestAlias = an.aliasPct; best = g; }
      if (an.aliasPct <= MAX_ALIAS_PCT || spec.w === 1) break;
    }
    if (!best) return { ok: false };
    return { ok: true, tiles: best.tiles, w: best.w, h: best.h, aliasPct: bestAlias, maxTicks: spec.maxTicks || 0 };
  }
  /// CampaignLib.optimalTicks: the time-optimal finish from the SLOWEST start
  /// (BFS over calcNewPos + applyTileEffects: a move covers speed(current) cells,
  /// only the destination is checked, out-of-bounds clamps, a movement-blocking
  /// destination bounces, a sticky landing costs +1 tick, finish ends on
  /// landing; crates count as road, hurdles as walls). 0xFFFF = cannot finish.
  /// `starts` = flat [x0, y0, x1, y1, ...] (TrackManager starts bytes).
  function optimalTicks(w, h, tiles, starts) {
    let best = 0;
    for (let s = 0; s + 1 < starts.length; s += 2) {
      const t = bfsFrom(w, h, tiles, starts[s + 1] * w + starts[s]);
      if (t > best) best = t;
    }
    return best;
  }
  function bfsFrom(w, h, tiles, s0) {
    const n = w * h, dist = new Array(2 * n).fill(NONE), q = [s0];
    dist[s0] = 0;
    for (let qh = 0; qh < q.length; qh++) {
      const c = q[qh], nd = dist[c] + 1;
      if (c >= n) { if (dist[c - n] === NONE) { dist[c - n] = nd; q.push(c - n); } continue; }
      const b = tiles[c], sp = TT.fireable(b) ? 1 : TT.speed(b);
      for (let a = 0; a < 4; a++) {
        let x = c % w, y = Math.floor(c / w);
        if (a === 0) y -= sp; else if (a === 1) y += sp; else if (a === 2) x -= sp; else x += sp;
        if (x < 0) x = 0; if (y < 0) y = 0; if (x >= w) x = w - 1; if (y >= h) y = h - 1;
        let d = y * w + x;
        if (TT.movementBlocking(tiles[d])) d = c;
        const db = tiles[d];
        if (TT.isFinish(db)) return nd;
        if (TT.isSticky(db)) d += n;
        if (dist[d] === NONE) { dist[d] = nd; q.push(d); }
      }
    }
    return NONE;
  }
  /// CurriculumLib.optimalTicks: CampaignLib's BFS PLUS the JUMP verb (a hurdle
  /// one cell away with a passable cell beyond is crossed in one tick) — the
  /// Trial / probe bar function, and WorldLoops' solo time target (2026-10-04).
  /// Equal to optimalTicks on verb-free tracks.
  function curriculumOptimalTicks(w, h, tiles, starts) {
    let best = 0;
    for (let s = 0; s + 1 < starts.length; s += 2) {
      const t = bfsJump(w, h, tiles, starts[s + 1] * w + starts[s]);
      if (t > best) best = t;
    }
    return best;
  }
  function bfsJump(w, h, tiles, s0) {
    const n = w * h, dist = new Array(2 * n).fill(NONE), q = [s0];
    dist[s0] = 0;
    for (let qh = 0; qh < q.length; qh++) {
      const c = q[qh], nd = dist[c] + 1;
      if (c >= n) { if (dist[c - n] === NONE) { dist[c - n] = nd; q.push(c - n); } continue; }
      const b = tiles[c], sp = TT.fireable(b) ? 1 : TT.speed(b);
      const cx = c % w, cy = Math.floor(c / w);
      for (let a = 0; a < 8; a++) {
        let d;
        if (a < 4) {
          let x = cx, y = cy;
          if (a === 0) y -= sp; else if (a === 1) y += sp; else if (a === 2) x -= sp; else x += sp;
          if (x < 0) x = 0; if (y < 0) y = 0; if (x >= w) x = w - 1; if (y >= h) y = h - 1;
          d = y * w + x;
          if (TT.movementBlocking(tiles[d])) d = c;
        } else {
          const k = a - 4, dx = k === 2 ? -1 : k === 3 ? 1 : 0, dy = k === 0 ? -1 : k === 1 ? 1 : 0;
          const jx = cx + 2 * dx, jy = cy + 2 * dy;
          if (jx < 0 || jy < 0 || jx >= w || jy >= h) continue;
          if (!TT.traversable(tiles[(cy + dy) * w + cx + dx])) continue;
          d = jy * w + jx;
          if (TT.movementBlocking(tiles[d])) continue;
        }
        const db = tiles[d];
        if (TT.isFinish(db)) return nd;
        if (TT.isSticky(db)) d += n;
        if (dist[d] === NONE) { dist[d] = nd; q.push(d); }
      }
    }
    return NONE;
  }
  const barTicksOf = (best, multipleBps) => Math.floor((best * multipleBps + 9999) / 10000);
  /// DailyMazeLib.validate (the ONE spec gate; `declared` = ModeSpec.tileClasses bytes)
  function validate(s, winCondition, winEventClass, carryEnabled, declared, requireDeclared) {
    if (s.w === 0) return s.h === 0 && s.openPct === 0 && s.goo === 0 && !s.gooOffLine && s.boosts === 0 && s.crates === 0
      && s.hurdles === 0 && s.items === 0 && s.deposits === 0 && s.plots === 0 && s.reservedClass === 0 && s.reservedCount === 0 && s.maxTicks === 0;
    if (s.w === 1) {   // FAMILY DRAW (w == FAMILY_W, h = family): DailyMazeLib._validFamily
      const f = s.h;
      if (f === 0 || f > FAM_MAX || s.maxTicks > 100) return false;
      if (s.openPct || s.goo || s.gooOffLine || s.boosts || s.crates || s.hurdles || s.items || s.deposits || s.plots
        || s.reservedClass || s.reservedCount) return false;
      if (f === 5 && !carryEnabled) return false;
      if (winCondition === 2) {
        if (winEventClass === 3 && f !== 5) return false;
        if (winEventClass === 2 && f !== 6) return false;
        if (winEventClass === 0 && f !== 4) return false;
      }
      if (requireDeclared) {
        const has = (b) => Array.from(declared || []).includes(b);
        if (f === 3 && !has(0xE0)) return false;
        if (f === 4 && !has(0xF0)) return false;
        if (f === 5 && !(has(0x90) && has(0xA0))) return false;
        if (f === 6 && !has(0xD0)) return false;
      }
      return true;
    }
    if (s.w < 7 || s.h < 7 || s.w > 13 || s.h > 13) return false;
    if (s.openPct < 25 || s.openPct > 60 || s.goo > 6 || s.boosts > 4) return false;
    if (s.hurdles > 3 || s.plots > 8 || s.reservedCount > 6) return false;
    if (s.crates + s.hurdles + s.items + s.deposits > 6) return false;
    if (s.maxTicks > 100) return false;
    if ((s.items === 0) !== (s.deposits === 0)) return false;
    if (s.items !== 0 && !carryEnabled) return false;
    if ((s.reservedClass === 0) !== (s.reservedCount === 0)) return false;
    if (s.reservedClass !== 0) { const r = s.reservedClass; if (!TT.reservedClass(r) || r === 0x90 || r === 0xA0) return false; }
    if (winCondition === 2) {
      if (winEventClass === 3 && s.items === 0) return false;
      if (winEventClass === 2 && s.plots === 0) return false;
      if (winEventClass === 0 && s.crates === 0) return false;
    }
    if (requireDeclared) {
      const has = (b) => Array.from(declared || []).includes(b);
      if (s.crates !== 0 && !has(0xF0)) return false;
      if (s.hurdles !== 0 && !has(0xE0)) return false;
      if (s.items !== 0 && !(has(0x90) && has(0xA0))) return false;
      if (s.plots !== 0 && !has(0xD0)) return false;
      if (s.reservedClass !== 0 && !has(s.reservedClass)) return false;
    }
    return true;
  }
  /// DailyMazeSpec tuple (ABI positional order) <-> object
  const FIELDS = ['w', 'h', 'openPct', 'goo', 'gooOffLine', 'boosts', 'crates', 'hurdles', 'items', 'deposits', 'plots', 'reservedClass', 'reservedCount', 'maxTicks'];
  const specObj = (t) => { const o = {}; FIELDS.forEach((f, i) => { o[f] = f === 'gooOffLine' ? !!t[i] : Number(t[i] || 0); }); return o; };
  const specTuple = (o) => FIELDS.map(f => f === 'gooOffLine' ? !!(o && o[f]) : Number((o && o[f]) || 0));
  return { optimalTicks, curriculumOptimalTicks, barTicksOf, validate, generate, analyze, previewSeed, roll, drawSeed, draw, specObj, specTuple, FIELDS, MAX_ALIAS_PCT, MAX_ROLL_ATTEMPTS, laneLadder, familyGen, flowTiles, venturiTiles, FLOW };
})();
ENGINE.chain = QRACE_CHAIN;
ENGINE.worldMaze = WORLD_MAZE;
ENGINE.optimalTicks = WORLD_MAZE.optimalTicks;
if (typeof module !== 'undefined') module.exports = ENGINE;
