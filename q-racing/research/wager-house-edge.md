# Ghost wagers: double-or-nothing, and does the house win? (2026-10-03)

> **Current state (2026-10-04, §7):** the trial-track wager is RETIRED and
> the daily ghost wager's track is DRAWN AT SETTLE from the settle key;
> commit -> target delay + 1. §1-§6 describe the 2026-10-03 contract and are
> kept as the measurement history.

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

## 1. Results

Runs (all MEASURED, 2026-10-03): `scripts/wager-rates.js` on the twin for
W1-W6 x {calibration, held-out} (1.12 M twin races, incl. the PART / MEM
raising), merged into
`script/data/wager-rates.json`; `scripts/wager-house-edge.py` (held-out and
`--phase cal`); `test/WagerHouseEdgeSim.t.sol` (sims profile) on the real
contract; the H-REROLL PoC (scratch, base commit fcd1be20).

### 1.1 Instrument checks

- **I0 PASS.** The twin's salt-0 draw reproduces the §6 held-out table of
  research/dailies-difficulty.md EXACTLY on every world (CERT / UNTR / OFF /
  BLANK, S and G: W1 99.9/26.0, 18.5/0.2, 100/49.2, 0/0; ...; W6 99.6/43.7,
  10.7/4.7, 9.7/1.3, 10.5/0).
- **I1 PASS.** The twin's trial track and all 16 trial-pool draws are
  tile-identical to the on-chain ones (`demo/campaign-data.js`), W1-W4.
- **I2 PASS.** 72 / 72 fixture wagers (`test/fixtures/wager-parity.json`:
  48 daily on W1-W6, 24 trial-track on W1-W4; 2 bettors per world including
  the P3 best bud; held-out days; pinned target hashes; stakes across 1..R)
  replayed through the REAL `WorldLoops` commit / settle, on worlds built
  exactly as RegisterWorlds builds them with the shipped ghosts imported by
  GhostImport, give the twin's outcome (`test_twin_parity_on_chain`, 33
  wins). Every payout is 2 x stake or 0 and the flow reconciles with
  totalSupply (1,332 burned, 1,142 minted). The first run matched 59 / 72:
  the engine mixes the low 32 bits of each CAR ID into its RNG (tie-breaks,
  exploration), and the fixture had raced twin ids; replaying with the
  chain's ids (GhostImport's carId, the commit's frozen-clone id) gives
  72 / 72. The measured RATES do not depend on the ids: re-racing every
  held-out CERT bud with chain-like ids under fresh seeds (8 per (bud, day))
  gives daily W1 24.0 vs 24.5, W2 31.7 vs 31.8, W3 48.0 vs 47.9, W4 33.1 vs
  32.5, W5 28.7 vs 28.9, W6 44.9 vs 44.7% (|z| <= 1.42).

### 1.2 H-REROLL (re-arm is a free reroll): CONFIRMED

PoC on the base contract (`WagerRerollPoC`, scratch; the 2026-09-29 daily
wager): an even matchup (the bud vs its own clone), a 40-BYTES commit, the
player reads the mined target hash, finds it LOSES, does not settle, waits
256+ blocks; settle re-arms to a fresh target; a winning draw there pays
**120 BYTES** (2 x 40 + the then-reward 40). Pass-on-broken. On this lane's
contract the same sequence settles as a LOSS (`expired`), clears the commit
and leaves the day's attempt spent:
`test_aged_out_target_forfeits_no_reroll` (WorldDailyWager) and
`test_ghost_aged_out_target_forfeits` (WorldLoops). Fail-on-fixed.

### 1.3 Win rates per arm and the economics (HELD-OUT)

Net BYTES burned per wager = `S x (1 - 2p)`; "x R" = at the max stake
S = R = the world's dailyReward (per 100 such wagers a day, x 100).
CERT p is pooled over (bud, day, 32 seeds), with a bud-cluster bootstrap
95% interval. Controls: 16 seeds per (bud, day).

DAILY wager (the day's family draw vs the daily ghost):

| world | CERT p [95% CI] | P1 net xR | PART | UNTR | OFF | MEM | BLANK | P2 mix p / net xR | P3 best bud p / net | P4 bets / p / net | P4h bets / p |
|---|---|---|---|---|---|---|---|---|---|---|---|
| W1 | 24.5% [22.8, 26.3] | +0.510 | 0.0 | 0.1 | 45.8 | 0.0 | 0 | 14.4% / +0.712 | 45.9% / +0.081 | 9.5% / 53.6% / **-0.072** | 0% / — |
| W2 | 31.8% [30.8, 32.8] | +0.364 | 7.6 | 3.6 | 3.8 | 0.9 | 0 | 15.3% / +0.695 | **54.7%** / -0.094 | 25.3% / 59.8% / **-0.196** | 0.9% / 54.7% |
| W3 | 47.9% [46.9, 48.8] | +0.042 | 0.1 | 1.6 | 0.0 | 8.6 | 0 | 20.3% / +0.595 | **52.8%** / -0.056 | 32.4% / 57.1% / **-0.142** | 45.0% / 49.7% |
| W4 | 32.5% [30.3, 34.8] | +0.349 | 13.2 | 12.5 | 12.9 | 16.2 | 0 | 20.4% / +0.591 | 46.6% / +0.069 | 13.3% / 46.6% / +0.069 | 3.0% / 50.4% |
| W5 | 28.9% [25.7, 32.2] | +0.421 | 3.4 | 5.3 | 0.3 | 0.2 | 0 | 13.1% / +0.738 | **50.3%** / -0.006 | 8.8% / 46.7% / +0.067 | 2.0% / 50.3% |
| W6 | 44.7% [42.8, 46.6] | +0.106 | 40.6 | 4.9 | 2.6 | 29.3 | 0.1 | 29.9% / +0.402 | **52.5%** / -0.050 | 33.8% / 56.6% / **-0.131** | 28.3% / 52.1% |

TRIAL-TRACK wager (W1-W4; the world's on-chain trial track vs the ghost,
the new cfg):

| world | CERT p [95% CI] | P1 net xR | PART | UNTR | OFF | MEM | BLANK | P2 mix p / net xR | P3 best bud p / net | P4 bets / p / net | base cfg p | pool-drawn p (best bud) |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| W1 | 23.5% [19.5, 27.8] | +0.531 | 0.0 | 6.7 | **73.1** | 0.0 | 0 | 17.7% / +0.646 | **93.8%** / -0.875 | 10.9% / 79.8% / **-0.596** | 23.5% | 27.5% (63.2%) |
| W2 | 12.3% [10.2, 14.6] | +0.753 | 7.6 | 3.3 | 4.8 | 1.4 | 0 | 7.6% / +0.848 | **62.5%** / -0.250 | 3.6% / 42.2% / +0.156 | 13.1% | 14.4% (54.6%) |
| W3 | 47.5% [45.8, 49.3] | +0.049 | 0.0 | 0.8 | 0.0 | 12.5 | 0 | 20.4% / +0.592 | 37.5% / +0.250 | 30.0% / 44.3% / +0.115 | 42.1% | 46.6% (56.6%) |
| W4 | 35.5% [32.4, 38.2] | +0.290 | 11.8 | 11.2 | 8.5 | 11.1 | 0 | 20.2% / +0.596 | 37.5% / +0.250 | 15.2% / 41.2% / +0.175 | 34.1% | 34.5% (56.6%) |

Readings:
- P1 (the owner's rational certified bettors) BURNS on every world and both
  wagers. Per 100 max-stake wagers a day: daily W1 51 R, W2 36 R, W3 4.2 R,
  W4 35 R, W5 42 R, W6 10.6 R; trial W1 53 R, W2 75 R, W3 4.9 R, W4 29 R.
  W3 (both wagers) and W6 (daily) are thin: 2-6 points under break-even.
- Always-min vs always-max: the net per wager is `S x (1 - 2p)`, linear in
  S at a fixed p, so the sign never changes with the stake; P2's
  skill-weighted column (CERT at R, everyone else at 1, R = 40) still burns
  (+0.03 to +0.32 x R per wager). P2 burns everywhere (+0.40 to +0.85 x R).
- The certified per-bud spread is wide. Daily per-bud means (EVAL half):
  W1 10-50%, W2 20-55%, W3 32-56%, W4 4-54%, W5 11-53%, W6 25-57%; 36% of W3
  and 33% of W6 certified buds beat their ghost more often than not. On the
  FIXED trial track the tails are extreme: one W1 bud wins 93.8% (and 100%
  on the calibration set's best, W1.CERT.ladder.18).
- P4 (pre-simulating bettors: the day's maze, the ghost and the frozen bud
  are public at commit; only the seed is not) beats the house on daily W1,
  W2, W3, W6 and trial W1. A wager there is a positive-EV bet for whoever
  runs the public race under a few dozen seeds first (about 0.1 s in
  `demo/engine.js`).
- P4h (counterfactual: the race track hidden until settle, so a bettor only
  knows its bud's average): the selective share falls to 0-3% on W1, W2, W4,
  W5 (p 50-55% on the few bets), but stays at 28-45% on W3 and W6, whose
  CERT mean is too close to 50%.
- OFF on W1 = W2-certified brains (W1's `sources` = any, so a W2 bud can be
  budded back into W1): 45.8% daily, **73.1% on the W1 trial track**.
- W6 PART (graduated its single rung, never trialed) 40.6% and MEM (the
  rung drilled 2400 races) 29.3%: on a one-rung world those are trained
  buds. W4's controls win 8-16% (known: W4 is not skill-selective, §6).
- The trial-track cfg change (DailyRaceLib: finish ahead, the world's
  trialMaxTicks) moves CERT p by -1 to +5 points vs the base cfg (W1 23.5 ->
  23.5, W2 13.1 -> 12.3, W3 42.1 -> 47.5, W4 34.1 -> 35.5; mechanism not
  isolated).

Calibration (`--phase cal`, the calibration populations and days) agrees:
CERT p daily W1 25.5, W2 19.7, W3 45.3, W4 34.0, W5 30.8, W6 34.3; trial W1
26.2, W2 12.3, W3 46.1, W4 33.8 (all < 50%); P3 trial W1 100%.

## 2. Scorecard vs the pre-registration (§0.5)

| item | result |
|---|---|
| A1 P1 burns everywhere | **PASS**, all 6 daily + 4 trial (held-out and calibration). W3 marginal PASS (47.9 / 47.5%), not the predicted FAIL |
| A2 flag CERT >= 50% | no world flagged; W3 and W6 flagged as THIN (< 6 points of margin) |
| A3 best bud | house LOSES on daily W2, W3, W5, W6 and trial W1, W2 (6 of 10 wagers): prediction confirmed |
| A4 P2 burns | **PASS** everywhere, every stake strategy |
| A5 P4 loses | house LOSES on daily W1, W2, W3, W6 and trial W1; still BURNS on daily W4, W5 and trial W2-W4: prediction ("every world") REFUTED for 5 of 10 |
| H-REROLL | CONFIRMED (pass-on-broken 120 BYTES; fail-on-fixed tests) |
| I0 / I1 / I2 | PASS / PASS / PASS (72 / 72 on chain after racing the chain's car ids) |

## 3. Declared deviations

1. Owner ruling 1 says "re-arm if aged out". The contract FORFEITS an
   aged-out wager instead (settled as a loss, `expired` in the event), for
   both wagers. Reason: H-REROLL (§1.2) — a re-arm is a free reroll, which
   contradicts "one attempt, no retries" and defeats ruling 3's premise. The
   invariants the re-arm protected hold: never raced on a zero hash, never
   refunded. FLAGGED for the owner.
2. The trial-track wager's settle is now permissionless (no reveal; seed
   `keccak(blockhash, player, world, day, "T")`), and its race is
   DailyRaceLib on the trial track with the world's trialMaxTicks and the
   daily's win criterion. Pre-registered in §0.2 as "the same model".
3. PART / MEM were measured on the held-out sets only (pre-registered for
   both phases).
4. The CERT interval is a bud-cluster bootstrap, not the pre-registered
   Wilson interval (Wilson ignores the within-bud dependence; the bootstrap
   is wider).
5. P3 on the trial track scores one bud on 16 EVAL seeds (coarse: 6/16 =
   37.5%).
6. I2's fixture was regenerated once after the first on-chain run: the
   first fixture raced the twin's sequential car ids (59 / 72); the shipped
   one races the chain's car ids (72 / 72). The rates were not re-measured
   (id-insensitive, §1.1).

## 4. Owner flags

1. **Aged-out = forfeit, not re-arm** (deviation 1). A winner must settle
   within 256 blocks of its seed block (~51 min at 12 s blocks, ~8.5 min at
   2 s). Settle is permissionless and the UI settles right after the seed
   block. If the window is too short on the launch chain, EIP-2935's
   history contract (8191 blocks) can extend it without reopening the reroll.
2. **The house wins only against non-strategic bettors.** Double-or-nothing
   at exactly 2x is EV-neutral for p = 50%, and every (bud, day) whose win
   probability exceeds 50% is a free +EV bet for a player who simulates
   today's public matchup first (P4). Uncapped (ruling 3), the leak scales
   with wallets x buds. Measured mitigation (not built: outside the
   rulings): draw the race track at settle from the seed (P4h closes most
   of the leak where the CERT mean is <= 35%) AND keep every ghost's CERT
   mean well under 50% (lane/ghosts-dailies' 20-40% band). The ghost pick
   should also bound the per-bud TAIL (`budMeans.max`, `P3`), not just the
   mean.
3. **The trial-track wager is the largest leak.** Its track never changes,
   so a bud's win rate is static: W1's best certified bud wins 93.8% (cal
   100%), and W2-certified brains budded back into W1 win 73.1%. A pool draw
   at settle lowers W1's best bud to 63.2%, still > 50%. Recommendation:
   retire the trial-track wager (the pending OPEN-QUESTIONS item), or keep
   it only with a much stronger ghost and a pool draw.
4. W3's ghost (both wagers, 47.9 / 47.5%) and W6's (44.7%) are within 6
   points of break-even: re-pick (lane/ghosts-dailies).
5. A world with dailyReward 0 has no wager of either kind (the max stake is
   the reward); the trial-track wager now needs a registered daily.

## 5. Re-running on new ghosts (lane/ghosts-dailies)

1. Update `script/data/daily-ghosts.json` (the re-picked ghosts).
2. `node scripts/wager-rates.js <w> held` for each world (and `cal`):
   per-world JSON in `cache/`. It needs the 2026-10-02 rigor harness
   (`WAGER_HARNESS`, populations in its `pops.json`).
3. `python3 scripts/wager-house-edge.py --merge 'cache/wager-rates-w*-*.json'`
   then `python3 scripts/wager-house-edge.py` (exit 1 = A1 fails or stale).
   Summary numbers only (no per-bud data): `--means picks.json`.
4. `node scripts/wager-parity-fixture.js` and
   `FOUNDRY_PROFILE=sims forge test --match-path test/WagerHouseEdgeSim.t.sol`:
   the A1 gate (fails on stale rates or any CERT p >= 50%) and I2.

## 6. Re-run on the re-picked ghosts (2026-10-04, lane ghosts-dailies)

Done as §5, with the 2026-10-04 daily-difficulty twin (`WAGER_HARNESS` =
that lane's `gd2/`, which `scripts/wager-rates.js` detects by its `dd.js`
and runs through `scripts/wager-rates-gd.js`): its populations (certified
buds of every world on the current content, held-out seeds 700-739), its
arms and days (calibration 21000-21029, held-out 21100-21129), K = 32.
Results and the gate it fed: research/dailies-difficulty.md §7.14. Held-out
CERT p, daily: W1 29.2, W2 26.6, W3 41.9, W4 33.3, W5 27.3, W6 30.1%;
trial-track W1-W4 24.9 / 9.7 / 41.6 / 34.0%. A1 PASS everywhere (the script
exits 0); the thin W3 / W6 margins of §1.3 widen (net burn +0.161 / +0.399
x R per wager, was +0.042 / +0.106); <= 1.7% of certified buds beat their
ghost > 50% (was 33-36% on W3 / W6). Flags 2-3 above stand: P4 still beats
the house on W1's daily (59% on the 19% of bud-days it bets), and the W1
trial-track wager's best certified bud wins 93.8%.

## 7. Owner rulings 2026-10-04: the track is drawn at settle; the trial-track wager is retired

Rulings: (a) "draw the daily ghost wager's track at settle": with the day's
maze, the ghost and the frozen bud public at commit, a bettor simulates the
matchup offline and bets only when p > 50% (§1.3 arm P4; on the §6 ghosts it
still beats the house on W1's daily: 59.0% on 19.4% of bud-days, P4b 61.3%).
The race track is now a FRESH draw of the world's daily family generator
(WorldFamilyGen via `WorldDailyMaze.draw`), keyed by the settle key
`k = keccak(blockhash(target), player, world, day)`, so the matchup is
unknown at commit. Stake <= dailyReward, double-or-nothing, one attempt per
wallet per world per day and forfeit-when-aged-out are unchanged. (b) Retire
the trial-track wager (§4 flag 3): `challengeWorldGhost` / `settleWorldGhost`
/ `registerWorldGhost` and their state are gone; the daily ghost wager is
the only ghost wager.

### 7.0 Pre-registration (written BEFORE the DRAW-mode measurement)

What had run when this was written: a 2-seed smoke of the new twin mode on
W1 calibration (instrument check only: 11,880 draws, 0 fallbacks, 11,706
distinct layouts; its rates are not used). Nothing else.

**Contract (READ FROM CODE, this lane).** `commitDailyWager` snapshots the
bud clone, the ghost, the world's daily FAMILY id and tick budget (no track,
no roll). `settleDailyWager` computes `k`, races with seed `uint32(k)` (the
same seed formula as before) on `WorldDailyMaze.draw(spec, k)`: the daily
roll's candidate rule (placed + solvable by addTrack's BFS; a family keeps
its first valid candidate) with candidate seeds
`drawSeed(k, a) = uint32(keccak("maze-runners-wager-draw", k, a))`; no
valid candidate (or no daily spec) -> a rung picked by `k`. The drawn track
is registered on the TrackManager and reported in `DailyWagerSettled`.

**Instrument.** `scripts/wager-rates.js` in DRAW mode (default; `DRAW=0`
reproduces §6) on the §6 harness (`WAGER_HARNESS` = the ghosts-dailies
`gd2/`: same populations, arms, days, K = 32 / KC = 16). Per wager the twin
draws `k` uniformly (`keccak("WR.k", bud, day, salt)` stands in for the
blockhash key), the track by `demo/engine.js worldMaze.draw` (the JS port of
`WorldDailyMaze.draw`) and races with seed `uint32(k)`. Checks:
- I1': `test/DemoParity.t.sol` dumps `WorldDailyMaze.draw` for every
  DailySpecs preset x 12 keys; `node test/demo-parity.js` must report every
  draw byte-exact.
- I2': `test/WagerHouseEdgeSim.t.sol` replays a regenerated fixture
  (`scripts/wager-parity-fixture.js`, the settle-drawn track) through the
  REAL WorldLoops: 100% of outcomes equal the twin's.

**Acceptance (owner: "with the track hidden, the selective-betting edge must
vanish; house wins on every world under A1 and A5"), held-out:**
- A1: P1 pooled CERT p < 50% on every world.
- A5 (restated for a hidden track): the pre-simulating bettor knows its bud
  and the ghost (and the day, which no longer selects the track). Its
  selective strategies, each estimated on the SELECT half and scored on the
  EVAL half: P4 (bet on (bud, day) whose SELECT rate > 50%), P4b (a 9-bud
  wallet bets its best bud of the day), P4h (bet a bud iff its SELECT mean
  over all days > 50%). PASS on a world iff every strategy that places any
  bet has EVAL p < 50% (a strategy that places none passes: the edge is gone).

**Predictions.**
- A1 PASS on all six worlds, CERT p within 3 points of §6 (W1 29.2, W2 26.6,
  W3 41.9, W4 33.3, W5 27.3, W6 30.1%): the day's maze was itself one draw of
  the same family, so a race's distribution is unchanged; only the per-day
  correlation goes.
- A5 PASS on all six. P4 / P4b bet shares collapse to binomial noise (a
  (bud, day) cell is now 16 independent draws: its SELECT half says nothing
  about its EVAL half beyond the bud's mean) and their EVAL p falls to about
  the bettors' bud means (< 50%). P4h (bud-level selection) is the only
  information left: PASS where no certified bud's mean exceeds 50% (§6: W2,
  W4, W5, W6); W1 and W3 (§6 tail 1.7% / 0.9% of buds > 50%, P4h EVAL 48.6%
  / 49.6%) are predicted PASS but marginal — a FAIL there would be a
  ghost-tail problem (re-pick), not a draw problem.
- Calibration phase agrees (all < 50%).

### 7.1 The commit -> target delay: + 1 (was + 4)

Owner: racing should feel quick on mainnet. Picked `GHOST_SETTLE_DELAY = 1`
(earliest settle at block N + 2, ~24 s at 12 s blocks; was ~60 s).
Argument (no offline measurement captures validator behaviour; this is the
threat model, READ FROM the EVM / Ethereum PoS rules):
- What a delay buys: the seed must not be computable while the commit
  executes. `blockhash(N + 1)` is unknowable inside block N for any d >= 1.
- Who can bias the seed: only whoever BUILDS the target block (it can grind
  the block hash through block contents: ordering, extraData). Every d >= 1
  hands that power to exactly one block's builder; d changes WHICH block,
  not how much power. A proposer knows its slots an epoch ahead and can
  time its own commit for any d (d = 1: the block before its slot; d = 4:
  four blocks before); missed slots shift block numbers, which makes a
  larger d slightly less predictable, not safer in a way that matters.
- Reorgs: a 1-block reorg of the target re-draws k; the bettor cannot
  trigger one, and the settle reads whatever hash the canonical chain has.
- Bound: stake <= dailyReward, one attempt per wallet per world per day.
  The residual (any d, pre-existing since PocketGP) is a block builder /
  proposer who bets and grinds its own target block: it wins every such
  wager. FLAGGED (owner): the defence is the stake cap and the 1-per-day
  limit, not the delay. A RANDAO-based seed would not remove it (the
  proposer still chooses whether to publish).
- The 256-block forfeit window is unchanged (~51 min at 12 s).

### 7.2 Results (DRAW mode, held-out; run after §7.0 was committed)

`node scripts/wager-rates.js <w> {held,cal}` on the §6 harness (`gd2/`),
merged into `script/data/wager-rates.json`;
`python3 scripts/wager-house-edge.py [--phase cal]`. Every settle drew its
own track: 0 fallbacks in 882,240 held-out draws (W3 1,816 distinct layouts, W1 134,469).

Instruments: I1' `node test/demo-parity.js` after `forge test --match-path
test/DemoParity.t.sol`: "wager draw: 144 draws byte-exact (144 drawn)"
(every DailySpecs preset x 12 keys), the 8 scenarios and the world-maze
candidates byte-exact. I2' `test/WagerHouseEdgeSim.t.sol` on the regenerated
fixture (`node scripts/wager-parity-fixture.js`: the P3 best and the first
certified bud of every world, 3 held-out days x 2 hashes): 72 / 72 settles
match the twin (38 wins), each on the twin's settle-drawn track tile for
tile, and the BYTES flow is exactly double-or-nothing.

| world | CERT p [95% CI] | §6 (day's maze) | P1 net x R | P4 share / EVAL p | P4b share / EVAL p | P4h share / EVAL p | A1 | A5 |
|---|---|---|---|---|---|---|---|---|
| W1 | 32.0% [30.2, 33.9] | 29.2% | +0.359 | 10.3% / 47.8% | 63.0% / 48.3% | 9.2% / 49.8% | PASS | PASS (marginal) |
| W2 | 29.5% [28.8, 30.2] | 26.6% | +0.409 | 2.4% / 31.4% | 19.7% / 31.2% | 0 / — | PASS | PASS |
| W3 | 41.0% [40.2, 41.8] | 41.9% | +0.180 | 17.3% / 42.4% | 81.5% / 43.2% | 0 / — | PASS | PASS |
| W4 | 32.3% [30.5, 33.9] | 33.3% | +0.355 | 7.6% / 38.5% | 50.6% / 38.5% | **1.0% / 50.2%** | PASS | **FAIL** |
| W5 | 28.0% [26.2, 29.9] | 27.3% | +0.439 | 3.7% / 36.7% | 29.3% / 36.6% | 0 / — | PASS | PASS |
| W6 | 29.4% [28.5, 30.3] | 30.1% | +0.412 | 3.1% / 32.4% | 24.6% / 32.8% | 0 / — | PASS | PASS |

Calibration phase (§6 calibration populations and days): A1 and A5 PASS on all six
(CERT p 32.2 / 29.5 / 41.5 / 31.7 / 30.3 / 29.4%; the largest selective EVAL
p is W1 P4h 48.2%).

**Against the pre-registration.**
- A1: PASS on all six, CERT p within 3 points of §6 (largest shifts W2 +2.9,
  W1 +2.8) — as predicted.
- A5: PASS on five worlds, **FAIL on W4 (held-out)** — the pre-registered
  verdict stands; the gate script exits 1. What fails: P4h (bet a bud iff its
  SELECT-half mean > 50%) selects ONE of 104 certified buds
  (`W4.CERT.ladder.731`, SELECT > 50%) and it wins 241 of 480 EVAL races
  (50.2%, binomial 95% CI ~[45.7, 54.7]); P3 (the same bud) is 50.2%. Net
  for that bettor: -0.004 x S per wager on 1% of bud-days; the house still
  burns +0.355 x S per certified wager on W4. P4 / P4b collapsed as
  predicted (W1's P4 59.0% -> 47.8%; every P4 / P4b EVAL p < 50%): the
  per-day edge is gone. What is left is bud-level skill, the "ghost-tail"
  case §7.0 named for W1 / W3 (W1 P4h 49.8% held, PASS by 0.2 points; W3
  bets 0%) — it surfaced on W4 instead. Prediction "P4h PASS where no
  certified bud's mean exceeds 50%" was wrong for W4: §6 measured 0% of W4
  buds > 50% on the day's maze, the drawn tracks give 1.0% (one bud).
- W1's bud-mean tail widens under the draw (8.4% of certified buds > 50% on
  their EVAL half, §6 1.7%) without pushing the pooled or selective p over.

**Flags (owner).**
1. W4 A5 FAIL (one bud at 50.2%): the remedy the pre-registration names is a
   stronger W4 daily ghost (the shipped `W4.CERT.ring.35` is already the
   declared fallback pick), then re-measure; NOT done in this lane (a ghost
   re-pick is a new pre-registered study). Magnitude if shipped as is: a
   bettor who finds that bud breaks even (p 50.2%, -0.004 S / wager).
2. W1 P4h at 49.8% passes by 0.2 points: the same remedy applies.
3. The residual block-builder bias of §7.1 is unchanged by the draw.
