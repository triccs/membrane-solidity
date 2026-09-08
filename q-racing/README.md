# Maze Runners: Pocket GP — on-chain Q-racing

A hands-off "Tamagotchi racer": you never steer. You hatch a pet race-car, feed
it, train it, and upgrade it — and a tiny Q-learning brain **living entirely
on-chain** does the driving. Races are pure spectacle: the UI replays the
play-by-play bytes the engine records, with commentary, a position tower,
RPS corner duels, and a policy overlay that draws what the brain believes on
every tile.

This is the Rust → **Solidity** port of membrane-core's q-racing stack
(`race-engine`, `track-manager`, plus the car/byte-minter roles), closing the
gap noted in membrane-app (`useGenerateMaze.ts`: *"the Racing mini-game …
has NO equivalent in the Solidity port"*). State is on-chain; the JS is only a
viewer/controller.

## Run it

**Demo (no chain, no wallet)** — the fastest way to feel the loop:

```sh
cd q-racing && python3 -m http.server 8933
# open http://127.0.0.1:8933/demo/
```

The demo swaps `ui/rpc.js` for `demo/net-local.js`, which exposes the *identical*
RPC surface backed by a local JS mirror of the contracts (localStorage save).
`ui/app.js` is loaded **unmodified** — the demo and the on-chain game are the
same UI and the same engine, so anything you feel in the demo is real. A demo
toolbar adds time-warp, instant ×40 training, a Bytes grant, and save-wipe so
you can traverse the whole progression in minutes.

**On-chain build:**

```sh
cd q-racing
./run.sh              # anvil :8547 + deploy + train rivals, serves both builds on :8933
# demo:     http://127.0.0.1:8933/demo/
# on-chain: http://127.0.0.1:8933/ui/
REDEPLOY=1 ./run.sh   # force a fresh world
```

`run.sh` verifies the addresses in `ui/deployment.json` still have code before
reusing them — a restarted anvil silently invalidates a previous deployment.

The UI talks raw JSON-RPC to anvil's unlocked account 0 — no wallet, no
dependencies (hand-rolled ABI codec, selectors precomputed with `cast sig`).

## Architecture

```
ui/  index.html + app.js + rpc.js     (viewer: replay animator, pet, shop, boards)
demo/ index.html + net-local.js       (same UI, local engine instead of a chain)
        │  eth_call / eth_sendTransaction
        ▼
PocketGP.sol      pet, hunger/mood, tiers, trophies, leaderboards,
        │         The Ghost, the daily maze
        ├─────────▶ Bytes.sol       BYTES ERC-20 — minted on payout, burned on spend
        │  runRace(player, carIds, trackId, cfg)
        ▼
QRaceEngine.sol   state hash, ε-greedy/decay, tick sim, RPS duels,
        │         reverse-pass Q-update, per-car Q-tables, last-race play-by-play
        ▼
TrackManager.sol  tile grids + multi-source BFS progress
        ▲
MazeGen.sol       on-chain maze author for the daily track
```

### Tournaments — ported with the Rust's defects fixed

`Tournament.sol` is a single-elimination bracket. The CosmWasm original was
ported deliberately *unfaithfully*, because four of its behaviours are bugs:

| Rust behaviour | what this port does |
|---|---|
| queried the engine for `tournament_match_<id>`, but the engine keys results `race_<track>_<time>` — the lookup can never hit, and no test covers it | each match is a real scheduled race in `Wagers`, resolved on-chain |
| `len/2` pairing silently **eliminated** the unpaired racer, with no bye logic despite 2–32 entrants | an odd racer gets a **bye** and advances |
| `criteria` (Random/TopTrained/AllCars) stored but never used to select anyone | not ported |
| `TokenfactoryPassthrough` forwarded **arbitrary** messages to the minter | prize is minted from the entry pool only |

Prizes come out of entry fees rather than thin air: entries are burned, the
champion is minted the pool minus a rake that is never minted at all. A
tournament is therefore a **net BYTES sink** — asserted in the tests, which
check total supply *falls* by exactly the rake.

### Betting — PvP, spectators, and brackets

`Wagers.sol` hosts head-to-head matches and parimutuel spectator betting. Two
properties make it honest:

1. **The result cannot exist while money is going in.** A race is not run on the
   transaction that creates it — accepting fixes a future `settleBlock`, and the
   seed is `blockhash(settleBlock)`. The base game seeds from
   `blockhash(n-1) ^ timestamp`, which is fine solo but grindable by a block
   producer once stakes ride on it.
2. **Nobody has discretion.** `settle()` is permissionless and reads the result
   out of the engine; there is no privileged reporter who could stall or lie. If
   the seed block ages out of the EVM's 256-block blockhash window, the match
   **re-arms** to a fresh future block (still `Locked`, betting reopens) rather
   than voiding — a void refund would hand whichever side expects to lose a
   reason to hope nobody settles, and `blockhash()` past the window returns 0,
   which would turn every stale race into the same farmable seed.

The same commit-then-reveal seeding covers the **staked Ghost challenge**
(`PocketGP.challengeGhost` → `settleGhost`, two transactions): commit burns the
stake and charges one step of multiplier decay; settle (permissionless) races
on `blockhash(targetBlock)` mixed with the player address. Under the old
single-tx flow the seed was computable before submitting, so a player could
simulate off-chain and submit only winning tries — a guaranteed
stake × 1.8 first-win-of-day faucet on which the decay never bit. While a
commit is pending, the committer's `train`/`trainBatch`/`clearHead` are frozen:
once the seed block is mined its hash is public, and a mutable Q-table would
let the player perturb-and-resimulate until the known seed wins. Free flows
(training, solo ladder `race`, the daily) stay single-tx on `mix()`: no
counterparty money rides on them, a circuit purse pays only once ever, and the
daily wager pays on *finishing*, which for a certified-healthy pet is
near-certain regardless of seed — pre-simulation buys ~nothing there.

Payouts are pull-based, so no loop ever walks the bettor list, and integer
division rounds *down* — dust stays unminted rather than becoming a shortfall.
Tournament matches are ordinary `Wagers` markets, so a bracket is bettable like
any other pre-planned race.

### The Workshop — player-built tracks, curated by data

Anyone may publish a track. **No fee, no curator.** What keeps the list honest:

1. **The chain refuses bad tracks.** `TrackManager.addTrack` proves it is
   solvable; `Learnability.aliasPct` rejects mazes a 4-neighbour learner
   provably cannot represent a policy for. An unplayable track cannot be
   published at all — the same bar the daily maze holds itself to.
2. **Usage decides the rest.** Every attempt records attempts, finishers,
   unique racers and best time, so the BUILD tab's chart filters and sorts on
   real play (min attempts / min finishers / min finish rate). A track nobody
   finishes never surfaces. Curation is the sort order, not a gatekeeper.

The builder shows par, start count and the aliasing score live as you paint, so
you know whether a layout is publishable before spending gas.

### RPS duels are now a skill, not a coin flip

Corner collisions used to resolve from a seeded hash — nothing to learn and
nothing to show. Each car now carries a small bandit over throws, keyed by what
its last opponent threw (state 3 = never duelled), trained on every duel with
±1 reward. Measured: 1,186 duels across 40 races moved the table off zero.

### The Ghost pack — an endgame boss that evolves

The Ghost is no longer one frozen brain. It is a **pack of four** (`GhostPack.sol`)
that absorbs community training round-robin, and **molts** permissionlessly once
its cadence is reached: every member is eval-raced, the least reliable is culled,
and a child bred from the two best takes its slot — probation-tested first
(17–25% of bred children are broken; a failing child is replaced by a
mutation-free clone of the champion). Challenges always fight the current
**champion**. Every constant is measured, not guessed (`demo/analysis/molt.js`,
`breed.js`): cadence 50 races/member keeps pack health ~99% and clears an
injected dud in one molt; absorption at the cooled schedule does NOT corrupt
converged brains (the molt is a safety net for duds formed on new tracks, not a
treadmill); crossover children of converged parents are viable 28/28 at 15%
mutation. Breeding lives in the engine (`breedBrains`) and is the same primitive
a future player-pet breeding system would use. The daily maze — not the Ghost —
is the participation floor: the pack is allowed to become near-unbeatable,
because that is what an endgame boss is for.

### Start-slot fairness (D10)

Multi-car races previously mapped entrant order straight onto start tiles — and
measurement showed start geometry deciding races outright (one slot winning
90–100% between four EQUAL brains, even with all starts exactly equidistant;
merge order and the corner RPS dominate, not distance). Every multi-car race now
shuffles start slots with a seed-derived permutation: fair per race,
deterministic for replays. Groundwork for multi-start track design is in
`research/multi-start-tracks-notes.md`.

### The Ghost, the daily maze, and BYTES

- **BYTES is a real ERC-20 with `decimals() = 0`** (`Bytes.sol`) — an arcade
  currency in whole units. This is deliberate: contracts, tests, UI and demo
  all speak the same plain integers, after an audit found the layers disagreed
  (ether-scaled contracts vs integer UI, so a staked "5" burned 5 wei and a
  spectator bet reverted on MIN_BET). Only the game and contracts it grants may
  mint or burn; supply is exactly what races have paid out minus what has been
  spent or staked and lost. No owner mint, no pause.
- **The Ghost** is a single *global* brain that trains on **every training race
  any player runs**, on that same track — so it improves while the community
  plays, instead of sitting frozen like the league field. You stake BYTES to
  race it head-to-head; a win pays 1.8×.
  **Paid at most once per day**: at a 1.8× payout, any pet above a ~56%
  win rate has positive expected value and could farm it indefinitely with
  repeated small stakes.
  **Two transactions since the seed hardening** — `challengeGhost` commits the
  stake against a future block, `settleGhost` (anyone may call, ≥5 blocks
  later) races on that block's hash. See "Betting" above for why. The demo's
  JS mirror (`demo/net-local.js`) still plays the old single-tx flow locally —
  known drift, constants still match.
- **The daily maze** is generated on-chain by `MazeGen.sol` from the day index,
  so it is identical for every player and reproducible off-chain. The first
  caller each day pays the gas; everyone races the same maze, once. Finishing
  pays 40 BYTES, beating the Ghost on it pays double.
  **The daily maze is verified on-chain, twice.** `TrackManager.addTrack`
  proves it is structurally solvable (a start reaches a finish). On top of that,
  `Learnability.aliasPct` measures the state aliasing that makes a maze
  unlearnable for a 4-neighbour learner, and the roll takes the **best of 6
  seeds**, keeping the most learnable candidate. See below.
- **Anti-farm.** A circuit pays its purse **once** — beating it is a milestone,
  not an income stream. Hatching a pet costs **3 CDT — a spam deterrent, not a
  revenue play**: identity is free on-chain, so a free mint would let bots farm
  BYTES with throwaway pets. The fee is forwarded to Membrane's
  **RevenueDistributor** (`setRevDistributor` / `REV_DISTRIBUTOR` env at
  deploy), joining ordinary protocol revenue rather than accruing to the game;
  the hatch dialog says exactly this to the player. Ghost and Daily may be
  retried as often as you like, but each pays at most once a day and only on a
  win, so "keep trying until you win" is the intended loop with bounded income.
- **Leaderboards** are on-chain per tier (best steps, one row per player,
  top 10), written only when a player actually improves.

- **Player brain**: `mapping(carId => mapping(stateHash uint32 => int8[4]))`,
  carId = uint160(player address). Every `train()` tx runs a full training race
  and applies TD(0) updates on-chain.
- **Rivals** are trained fully on-chain through the exact same engine path —
  zero cross-engine drift. Training is ~8,000 races, so it lives in
  `scripts/train-rivals.sh` (small retried, resumable txs) rather than inside
  `Deploy.s.sol`: one giant forge simulation gets killed part-way, and because
  `vm.writeJson` runs during *simulation*, `deployment.json` still appears
  pointing at addresses that have no code.
- **Replays**: the engine stores `(ticks+1) × cars × 3` bytes of positions +
  flags per race (mirrors the Rust `MAX_CAR_RECENT_RACES = 1` recent-race
  storage); the UI decodes and animates them.

## Port fidelity

Source of truth: `membrane-core/contracts/race-engine/src/contract.rs` and
`track-manager/src/contract.rs`. The port was verified by a differential
harness (scratch JS reference engine, bit-exact u32 PRNG semantics): identical
per-tick position traces and identical final Q-tables over 80-race training
sequences, plus Foundry tests (`forge test`) including the load-bearing
`test_learning_improves_finish`.

Documented divergences (also in `QRaceEngine.sol` header):

| ID | What | Why |
|----|------|-----|
| D1 | per-tick arrays keyed by car index | Rust misaligns `new_positions` when a stuck/finished car precedes an active one |
| D2 | finished cars excluded from collisions | Rust lets a parked winner RPS-duel for its finish tile |
| D3 | RPS duel is a learned bandit, not a seeded coin flip | ports the rps-engine's learning; the inlined hash version had nothing to learn |
| D4 | alpha is a parameter | the Tutor Chip upgrade raises the learning rate |
| D5 | non-training races may carry small per-car ε ("nerves") | mood/hunger mechanic; Rust only exposes ε under training_mode |
| D9 | boost pads are VISIBLE to the learner (`>=` not `>`) | the Rust rule hid a speed-3 pad behind a `> 3` test, so pets could not learn to seek one — see below |
| P1 | final-tick `hit_wall` applied to every history step | kept — Rust quirk (history stores no per-step wall flag) |
| F1 | 1e6 fixed-point + half-away rounding replaces f32 | EVM has no floats; matches `f32::round` semantics |
| D7 | backward moves charge the tile **left**, not the tile arrived at | the Rust charges arrival, so forward+back nets **+1** — a positive-reward cycle brains lock onto (see below) |
| D8 | dead heats broken by seeded PRNG | the Rust's stable sort awards every tie to the lowest car index — always the player |

## Balance & correctness findings (all measured, not assumed)

Building the demo turned into a balance pass that surfaced four real defects.
Each was found by measurement and two of my hypotheses were **refuted** by it:

1. **Positive-reward cycle (D7, fixed).** The ported Rust reward pays `+(p+1)`
   to step forward from progress `p` and only `−p` to step back, so an
   oscillation nets **+1 forever**. Consequence: convergence was *non-monotonic*
   — training more made brains **worse** (street 58%→42% from 320→640 races).
   Charging the departed tile makes cycles net zero and restores monotonic
   "train more → race better", which the entire game loop depends on.
   *(Refuted en route: I first blamed `int8` Q-value saturation. Measured only
   2% of values clamp and tied-argmax states* decrease *with training.)*

2. **Ties always went to the player (D8, fixed).** Finishers are sorted by steps
   with a stable sort, so a dead heat silently goes to the lowest car index —
   the player is always index 0. On tracks where every car converges to
   near-optimal this handed the player ~99% of wins. Now broken with the same
   seeded PRNG the engine uses for RPS duels (street: 99% → 76%).

3. **Validated under a seeding regime the game didn't use (fixed).** Track
   selection and all tuning trained with a structured seed walk
   (`base + n*137`); the game used `Math.random()` per race. Measured on the
   rookie track at the intended budget: **structured 15/15 brains converge,
   random only 10/15.** The game now uses the structured walk (which also makes
   a pet's training reproducible from its on-chain `seedBase`).

4. **Collision livelock.** Rival finish rate *rises* with sloppiness
   (33% → 73% as race ε goes 2% → 33%): a car that loses an RPS duel re-picks
   the same deterministic move and retries forever. This is why difficulty is
   dialed with **rival race-epsilon**, not with crippled rival brains — rivals
   train to peer strength (0.6× / 1.0× / 1.4× the player's budget).

### Known-open: ~1 pet in 5 is a dud

Even after D7, roughly **19/24** brains converge at the rookie budget. The rest
lock into a confident wrong loop that more training does not escape.
*(Also refuted by measurement: keeping exploration high for unsuccessful pets
made it* worse *— 16/24 vs 19/24 — so the failure is a locked attractor, not
insufficient exploration.)* Rather than leave a player with a permanently broken
pet, the Garage exposes **🧽 Clear its head** — the port of the Rust
`ResetQ { car_id }` handler — which wipes the Q-table and restarts the
exploration schedule. It self-highlights once a pet has trained a lot, raced a
few times, and still never finished.

Current tier balance (player at the intended budget, 8 brains × 10 races):

| Tier | Track | Par | Rival ε | Player win rate |
|------|-------|-----|---------|-----------------|
| Rookie | 9×9 seed 1 | 10 | 24% | ~66% |
| Street | 11×9 seed 13 | 12 | 17% | ~89% (still too easy) |
| Pro | 11×11 seed 211 | 14 | 2% | ~66% |
| Elite | 13×11 seed 232 | 16 | 5% | ~53% |
| Legend | 13×13 seed 1 | 18 | 24% | ~38% |

Street remains easier than intended; its ladder position is an open balance item.

### Which tiles the learner can actually see

Worth knowing when building a track — the car senses only its 4 neighbours:

| tile | movement | reward | visible to the brain? |
|---|---|---|---|
| wall | bounce, stay put | −8 | ✅ flag 0 |
| goo | **skips one turn** | −5 | ✅ flag 1 |
| finish | ends the race | rank + speed bonus | ✅ flag 3 |
| **boost** | speed 3 (moves 3 tiles, senses 3 ahead) | **none** | ❌ **hashes as plain floor** |

Boost pads are a blind spot: the state-hash flag needs `speed > 3` but pads are
exactly `3`, so a pet cannot learn to *seek* them — it only behaves differently
*while* boosted, because speed changes its sensing range. Kept for Rust parity;
a one-character fix (`>` → `>=`) would make them visible at the cost of a larger
state space, which the transfer measurements suggest should be measured first.

### Verifying the daily maze on-chain

Two different properties, only one of which is expensive:

- **Structurally solvable** — has a start, has a finish, every start reaches a
  finish. Already enforced by `TrackManager.addTrack`'s BFS, which reverts
  otherwise. Cheap.
- **Learnable** — can a 4-neighbour Q-brain converge on it? Running the learner
  to find out costs ~1,280 training races per candidate (~4 billion gas), so
  that cannot go on-chain.

But the *cause* of unlearnability can be measured directly and cheaply. The car
sees only its 4 neighbours, so when two tiles share a state hash yet need
different optimal moves, no memoryless policy can get both right. That aliasing
is O(cells) to compute, and it predicts the outcome sharply — 24 random mazes,
6 independently trained brains each:

| aliasing | mazes | brains that converged |
|---|---|---|
| ≤ 24% | 5 | **87%** |
| 25–37% | 5 | 10% |
| ≥ 64% | 14 | ~2% |

`Learnability.aliasPct` implements exactly that, and `rollDailyMaze` re-rolls up
to 6 seeds and keeps the lowest-aliasing one.

Rejection alone was not enough — only ~37% of raw seeds cleared the bar, so the
generator itself had to produce better mazes. Openness turned out to be the
dominant lever (40 seeds each, on-chain generator):

| interior walls removed | seeds clearing the bar | mean aliasing |
|---|---|---|
| 20% | 37% | 37% |
| 30% | 57% | 26% |
| **40% (shipped)** | **70%** | **18%** |
| 60% | 85% | 8% — but barely a maze |

At 40% openness, best-of-6 clears the bar on **8 of 8** test days. 60% would
score better still and was rejected for feeling like a room rather than a maze.

### Boost pads: measured twice, and the first answer was wrong

The Rust hashes a tile as "boost" only when `speed > DEFAULT_BOOST_SPEED`, but
pads are exactly `3` — so they hashed as plain floor and a pet could not learn
to seek one. Making them visible was measured on the shipped tier maps and it
looked like a clear loss: convergence fell (Legend 92% → 58%) and pets used pads
*less*. Verdict: keep them hidden.

That verdict was an artifact. On those maps the pads sit off the racing line —
Pro recorded **0.00 pad touches per race in every variant**, so the experiment
was measuring maps where boost is irrelevant, not boost. Re-run on maps whose
pads sit *on* the shortest path, visibility clearly wins:

| map | pads hidden | pads visible |
|---|---|---|
| 1 | 80% conv / 12.0 steps | **90% / 9.3** (22% faster laps) |
| 2 | 60% / 13.8 | **90%** / 14.3 |
| 3 | 40% / 30.0 | 30% / 29.7 |
| 4 | 80% / 10.5 | **100%** / 10.7 |

So pads are now visible **and** both track authors (the JS one for tier maps and
`MazeGen._placeBoostsOnLine` for the daily) place them at the head of straight
runs on the shortest path. Rewarding boost directly was also tested and is
strictly worse — it wrecks convergence (Legend 100% → 30%) because the pet
starts chasing pads instead of the finish.

### Race-day weather — variance that costs nothing to learn

Weather is a single number added to **every** car's race epsilon, so it perturbs
execution without touching the state hash or the Q-table. Nothing has to be
re-learned. Measured on the Pro circuit:

| weather | trained pet | under-trained pet | skill gap |
|---|---|---|---|
| calm 0% | 83% | 18% | 65 pts |
| breezy 4% | 64% | 11% | 53 |
| wet 9% | 46% | 8% | 38 |
| squall 15% | 40% | 7% | 33 |
| (22% — rejected) | 36% | 13% | **23** |

Calm is boringly predictable and 22% erases skill, so the band is capped at 15.
It is derived from the day index alone — **not** a randomness vector: anyone can
compute next month's forecast and no block producer can nudge it, which is what
makes it safe to bet on.

### Does learning abstract to new races? (yes — and enriching the state hurt it)

A pet has **one** Q-table across all five mazes, keyed only by the 4-neighbour
state hash. That coarse state is exactly why knowledge transfers: a brain
trained on Rookie/Street/Pro, shown a maze it has **never seen**, finishes
**35% of the time on Elite and 17% on Legend** — versus **0%** untrained. It has
learned generic maze skill, not one track.

Three attempts to enrich the state all made transfer **worse**, because a fixed
training budget spreads thinner over more states (10 brains, zero-shot):

| State representation | States | Unseen ELITE | Unseen LEGEND |
|---|---|---|---|
| neighbours only (**shipped**) | 16 | **35%** | **17%** |
| + goal compass (8 octants) | 26 | 30% | 4% |
| + heading (enables wall-following) | 61 | 9% | 0% |
| + heading + compass | 107 | 11% | 22% |

A straight-line compass is actively misleading in a maze, and heading quadruples
the state space for a rule the agent never gets enough samples to learn. **Coarse
state is the feature, not the bug.**

The real defect was **catastrophic forgetting**: practising tracks *sequentially*
made a pet forget earlier circuits. Fixed in session logic (no contract change) —
a training session now **rotates over every unlocked circuit**. Same number of
races, only the order changes; 10 brains over the full ladder:

| | Rookie | Street | Pro | Elite | avg |
|---|---|---|---|---|---|
| sequential (was) | 64% | 65% | 100% | 100% | 82% |
| **interleaved (now)** | **90%** | **90%** | 100% | 92% | **93%** |

With interleaving a single pet completes the whole ladder
(Rookie → Street → Pro → Elite → Legend); previously it stalled around Elite.

### Can a player wreck their pet by over-training?

Mildly, yes — and it recovers. Rookie finish rate across 14 brains as training
continues past the intended 160 races: **100% → 86% → 79% → 100% → 93%**
(at 160 / 320 / 640 / 1000 / 1600 races). One brain in fourteen that was healthy
at 160 was still worse at 1600. So grinding is not free, but it is not
destructive either, and `Clear its head` is always available as a reset.

### Reward system: the ported reward already wins

Two principled alternatives were implemented and measured against it —
potential-based shaping (Ng et al. 1999, provably policy-invariant, so it cannot
create the reward cycle D7 fixed), with two potentials: exact BFS progress, and
Manhattan distance to the finish (the goal compass used as a *potential* rather
than as a state feature). Convergence at each tier's budget, 14 brains:

| Reward | Rookie | Street | Legend |
|---|---|---|---|
| **ported + D7 fix (shipped)** | **100%** | **100%** | **93%** |
| potential shaping (Φ = progress) | 71% | 71% | 7% |
| compass shaping (Φ = −distance) | 71% | 57% | 21% |

The shipped reward pays `distance × progress`, so the gradient *grows* as the
car nears the finish; a flat ±1 progress delta is a much weaker signal. The
goal compass does not pay off as a state feature *or* as a reward potential.

## Game-design notes (learned the hard way)

- With 4-neighbor sensing (625 states max), state aliasing makes some mazes
  **unlearnable**: a Best policy ping-pongs forever between aliased tiles.
  Convergence across independent training runs — not average performance — is
  the *track-selection criterion*: seeds are searched until ≥7/8 streams
  produce a 10/10-finish brain. Tier tracks and their per-tier training budgets
  (160→560 races) come from that search.
- Training count is a **cliff**, not a dial: on these small mazes a brain either
  solves the track or DNFs, with little middle ground. That is why rival
  difficulty is set with race-epsilon (a continuous knob) instead.
- There is deliberately **no energy meter**: energy is a gacha mechanic with
  bad incentives. Care = hunger/mood only, and it never gates play — a hungry
  runner just drives with shakier paws (higher race ε).

## Tests

```sh
forge test                              # regression suite: parity, BFS, learning, game flow, play-by-play invariants
FOUNDRY_PROFILE=sims forge test         # research-sim harnesses (test/*Sim.t.sol) — run explicitly when doing research
python3 scripts/check-demo-parity.py    # demo JS mirror still matches PocketGP.sol constants
```

The `test/*Sim.t.sol` files are research harnesses, not regression tests (their
headers say so): multi-billion-gas measurement runs (FairnessSim ~14.6B,
LineSpreadVenturi ~9.4B) that answer design questions and assert only loose
sanity bounds. They are excluded from the default `forge test` via
`no_match_path` in `foundry.toml` so the regression run stays fast and
deterministic — the combined parallel run occasionally failed LineSpread
setUp with `BadTrack("no start")` (never reproducible in isolation; resource
pressure from the sims is the suspected cause). The `sims` profile
re-includes exactly those files.

The demo hand-mirrors the game constants, so nothing stops it drifting from the
contracts. `check-demo-parity.py` compares the two and carries a `--self-test`
that injects a mismatch to prove the check can actually go red.

`test_learning_improves_finish` is the load-bearing one: it trains a brain
on-chain and asserts the trained policy finishes strictly more often than the
untrained one.

## Answers to common questions

- **Is there a token mint / daily mazes?** Yes to both. BYTES is a real
  transferable token (`Bytes.sol`), minted by `PocketGP` on race purses, daily
  rewards and settled Ghost/wager wins (`token.mint(...)`); only the game and
  owner-approved `minters` can mint, so it is not open-faucet. Daily mazes are
  generated **on-chain**: `DailyMaze.rollDailyMaze()` rolls a fresh maze once per
  UTC day (`today() = block.timestamp / 1 days`) via `MazeGen.generate(...)`, so
  every player faces the same maze that day. The five ladder tracks are still
  fixed at deploy and `TrackManager.addTrack` is still owner-gated — it is the
  DAILY track that rotates, not the ladder.
- **Are rivals global or per player?** Global. Rival car ids are constants
  (`0xA000 + tier*16 + slot`), trained once at deploy, and shared by every
  player. They never learn from your races — beating them does not make them
  stronger, and a second player faces the identical field.
- **Does EVM storage limit the Q-table?** Not meaningfully — *gas* does. Each
  state is `int8[4]` = 4 bytes in its own slot: ~23.5k gas the first time a
  state is written, ~1.5k to update. Widening the Q-values is essentially free
  (measured: `int8[4]` 23,497 → `int64[4]` 23,651 cold, because all of them fit
  in one 32-byte slot), so the Rust's `[-128, 127]` clamp is a CosmWasm
  compression artifact that buys nothing here. The real ceiling is that a
  training race costs ~2.9-3.4M gas, and a richer state encoding would multiply
  both the state count and the number of cold SSTOREs.
