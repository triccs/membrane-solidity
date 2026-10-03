# Ghost wagers: double-or-nothing, and does the house win? (2026-10-03)

Owner rulings 2026-10-03 on the two BYTES ghost wagers in `src/WorldLoops.sol`
(the DAILY wager `commitDailyWager` / `settleDailyWager` on the day's maze, and
the older TRIAL-TRACK wager `challengeWorldGhost` / `settleWorldGhost`):

1. One model for both: stake 1..dailyReward (the max stake IS the world's
   daily reward), burned at commit, a future-blockhash seed, ONE attempt per
   wallet per world per day, no retries (the trial-track wager's decaying
   multiplier and retries go).
2. Double-or-nothing: a WIN mints `stake + dailyReward x stake / maxStake`
   (= 2 x stake, since maxStake == dailyReward; a max-stake win pays 2x the
   daily reward in total, not 3x); a LOSS mints nothing (the stake stays
   burned). The solo daily already pays for free, so the wager is a pure bet.
   EV per wager = stake x (2p - 1); the house wins iff the betting
   population's win rate p < 50%.
3. The per-world daily DOUBLE budget is removed (uncapped). PROVE the house
   wins with a simulation over the measured ghost-beat rates; flag any
   world/ghost whose certified win rate is >= 50% (that ghost must be
   re-picked; lane/ghosts-dailies is re-picking ghosts in a 20-40% band, so
   the simulation must be re-runnable on their picks).

Status tags: MEASURED (a number from a run named here), READ FROM CODE,
ASSUMED.

## 0. Pre-registration (written BEFORE any measurement run)

What had run when this was written:
- A timing pilot only (`pilot.js`, scratch): one held-out W1 certified bud
  vs the W1 ghost, 5 days x 8 seeds, 3.5 ms per race. That bud won 25 of 40.
  This one number is known before the predictions below.
- Nothing else: no population rates, no economics run, no PoC.

### 0.1 Facts read from code that shape the design

- READ FROM CODE (base commit fcd1be20): the daily wager's seed is
  `keccak(blockhash(target), player, world, day)`; `target = commit block +
  4`. The day's maze, the ghost and the bud's frozen clone are ALL public at
  commit. Only the seed is unknown. So the bettor cannot know the outcome,
  but CAN compute their win PROBABILITY for today's matchup off-chain (run
  the public race under many seeds) before deciding whether to commit.
- READ FROM CODE: both wagers RE-ARM an aged-out target (`blockhash == 0`
  after 256 blocks) to a fresh future block. Once the target block is mined,
  the outcome is computable off-chain. A player who sees a LOSING seed can
  simply not settle, wait 256 blocks, and settle then: the re-arm draws a
  fresh seed. The trial-track settle needs the player's reveal (only the
  player can settle); the daily settle is permissionless but nobody is paid
  to settle someone else's loss. Hypothesis H-REROLL: re-arm is a free
  reroll, so a patient player's effective win rate is 1 - (1 - p)^k after k
  rerolls (-> 1), and no p < 50% protects the house.
- READ FROM CODE: the trial-track wager (base) races on the world's single
  legacy `trialTrack` (on the gated worlds this is trial-pool draw 0), with
  the engine's default tick budget (not the world's `trialMaxTicks`: 40 on
  W3/W4), and wins on `rank == 0` WITHOUT a finish. The daily wager uses
  DailyRaceLib (`fin && rank 0` on racing worlds, the day's tick budget).
- READ FROM CODE: no deploy or registration script registers a TRIAL-TRACK
  wager ghost (`registerWorldGhost`); `script/RegisterGhosts.s.sol` registers
  only the daily ghosts. `dailyGhostOf` falls back to the wager ghost, so the
  natural configuration is ONE ghost per world for both wagers. ASSUMED for
  the measurement: the trial-track wager ghost of world i is the daily ghost
  in `script/data/daily-ghosts.json` (W1-W4; W5/W6 are mode worlds and
  `registerWorldGhost` refuses them).
- READ FROM CODE: a wallet may hold up to 9 buds per world (`slot < 9`);
  each extra wallet needs its own bud (1 USDC bud fee).

### 0.2 Contract design under test (both wagers, this lane)

- Stake 1..`dailyReward[world]` (the max), burned at commit.
- WIN mints `2 x stake` (the owner's `stake + R x stake / maxStake`,
  maxStake == R). LOSS mints nothing.
- One attempt per wallet per world per day per wager (keyed by the commit
  day); one pending commit per wallet per wager.
- Seed `keccak(blockhash(target), player, world, day)`, permissionless
  settle, for both wagers (the trial-track wager loses its reveal and its
  decay; it becomes the daily wager's model on the trial track).
- The trial-track race uses DailyRaceLib on the trial track: the world's
  `trialMaxTicks`, a WIN = finish ahead of the ghost (as the daily).
- No double budget, no `setWagerTerms`.
- AGED-OUT TARGET: the re-arm question is settled by the H-REROLL PoC
  (§0.5) and declared as a deviation if it changes the ruling's text.

### 0.3 Measurement (the byte-exact JS twin)

Instrument: `demo/engine.js` (DemoParity-pinned to the Solidity engine) via
the 2026-10-02 rigor harness (scratch `w26/lib.js`, `w26/daily.js`), the
same harness and populations as research/dailies-difficulty.md §6.

- Ghosts: `script/data/daily-ghosts.json` as of fcd1be20 (W1.CERT.ladder.1,
  W2.CERT.ladder.2, W3.CERT.balanced.2 (kind 3), W4.CERT.ladder.2 (kind 3),
  W5.CERT.balanced.5, W6.CERT.balanced.1).
- Days: calibration 20800-20809, held-out 20810-20829 (as §6).
- Populations (the §6 `pops.json`, calibration and held-out sets):
  - CERT: every certified bud of the world in the set.
  - UNTR (<= 30): W1 = a Genesis starter; W2-W6 = the W1-certified parent
    budded in untrained (promoted to kind 3 on W3/W4).
  - OFF (<= 30): a certified bud of another world (as §6).
  - BLANK (10): a random kind 2 (kind 3 on W3/W4).
  - PART (9, 3 per line): the UNTR branch-in run through the documented
    player protocol (train 16 + probe per rung) and STOPPED at its first
    graduated rung (or at the 800-race rung cap): partially trained, not
    certified.
  - MEM (9, 3 per line): the UNTR branch-in drilled 2400 training races on
    rung 0 alone (the exp.js memorizer arm).
- Daily wager: every (bud, day) races the ghost under 32 seeds (salt 0 is
  §6's own draw). Salts 0-15 = SELECT half, 16-31 = EVAL half. Cfg =
  DailyRaceLib (eps 4 vs 3, Lane Blotto, noLearnMask 3, the world's mode).
- Trial-track wager (W1-W4): every bud races the ghost on the world's
  on-chain trial track (`campaign-data.js` `trial`, = pool draw 0) under 32
  seeds (16 SELECT / 16 EVAL), and on each other trial-pool draw under 8
  seeds (reported: the pool-drawn variant). Cfg = the new one (§0.2).
  Reported only: the base cfg (default ticks, rank 0 without a finish).

Instrument checks (must hold, else the numbers are not reported as chain
numbers):
- I0: the twin's salt-0 draws reproduce the §6 held-out table exactly
  (CERT / UNTR / OFF / BLANK S and G, every world).
- I1: the twin's trial track tiles == the on-chain trial track tiles
  (`demo/campaign-data.js`).
- I2: on-chain parity (`test/WagerHouseEdgeSim.t.sol`): fixture wagers
  (population bettor brains, days, pinned target hashes) replayed through
  the REAL `WorldLoops` commit/settle give the twin's outcome 100% of the
  time, for both wagers.

### 0.4 The economics model (`scripts/wager-house-edge.py`)

Net BYTES burned per wager = `S x (1 - 2p)` (S burned; a win mints 2S).
Reported in units of R (the world's dailyReward) per wager, and per world
per day per 100 bettors. Populations:

- P1 RATIONAL-CERT (the owner's model): every bettor holds a CERTIFIED bud
  and bets every day; p = the pooled CERT rate over (bud, day, seed).
  Stakes: always-max (S = R) and always-min (S = 1).
- P2 MIXED (everyone bets, no selection): 40% CERT, 20% PART, 15% UNTR,
  10% OFF, 10% MEM, 5% BLANK. Stakes: always-max, always-min, and
  skill-weighted (CERT max, the rest min).
- P3 WORST CASE (the owner's): every bettor is the single BEST certified bud
  (best mean on the SELECT half, scored on the EVAL half), betting max every
  day.
- P4 SELECTIVE (added by this lane, 0.1): a certified bettor who simulates
  today's public matchup off-chain and bets max only when its estimated
  win probability (SELECT half) > 50%; scored on the EVAL half. P4b: a
  wallet with 9 certified buds that bets with its best bud of the day.
  Trial-track: the track never changes, so the estimate is per bud.

### 0.5 Acceptance and predictions

Acceptance (owner), judged on HELD-OUT:
- A1: P1 net burn > 0 per wager on every world, both wagers (pooled CERT
  p < 0.50; reported with a Wilson 95% interval over (bud, day) units,
  dependence ignored). Prediction: daily PASS on W1, W2, W4, W5, W6 (CERT
  near §6's 26 / 32 / 33 / 29 / 44%); FAIL (or marginal) on W3 (§6 50.3%).
  Trial-track: CERT 30-50% on W1-W4 (uncertain: a near-mirror race vs a
  certified ghost at eps 3).
- A2: every world/ghost whose CERT p >= 0.50 is FLAGGED for re-pick.
  Prediction: W3.
- A3 (report): P3's p and net. Prediction: the best bud's p >= 0.50 on at
  least half the worlds (the pilot bud won 25/40), i.e. the house LOSES to a
  population of best buds there.
- A4: P2 net burn > 0 on every world, every stake strategy. Prediction:
  PASS.
- A5: P4 net burn < 0 per selective wager on every world where P4 bets at
  all. Prediction: the house LOSES to selective bettors on every world
  (they bet only on days they expect to win).
- H-REROLL PoC (pass-on-broken, fail-on-fixed): on the base contract, a
  committed wager whose pinned target hash LOSES becomes a WIN after the
  target ages out and a re-armed target is used (for some hash in a small
  scan). On this lane's contract the same sequence cannot win. Prediction:
  confirmed (re-arm is a free reroll), so the aged-out path must not draw a
  fresh seed.
