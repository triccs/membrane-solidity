# Dailies difficulty, shared items, and certified daily ghosts (2026-09-29)

Owner asks (DEV-NOTES "World + community dailies v2" flags 1, 3, 6, 8):
1. Calibrate each campaign world's daily (W1-W6): the SOLO daily (base tier)
   should be achievable by certified pets; the GHOST race should be
   MEANINGFULLY HARDER but still a skill check (not a coin flip, not
   impossible). Tune the DailyMazeSpec / tick budget where it is not.
2. W5 Delivery / W6 Farm share items/plots between bud and ghost. Is the
   ghost race still a skill check?
3. Certified NN daily ghosts for every world (W5/W6 have none; nor do W1-W4),
   exported as data + registration script + test.

OWNER PRIORITY: neural-net brains (kind 2+) are the product. Every primary arm
below is an NN brain raised on the real product path: Genesis founder line
(script/data/genesis-stars.json) -> starter (Genesis.mintStarter op: bud of
the line, mutate 15) -> WorldCampaign bud -> train on the world's rungs ->
WorldCampaign.trial. Tabular is not measured (secondary, not cheap enough to
be worth it here).

Harness: `test/DailyDifficultySim.t.sol` (sims profile). Status tags follow
house style: MEASURED (a number from a run named here), READ FROM CODE (a
fact verified in source, not a measurement), ASSUMED.

## 0. Pre-registration (written BEFORE any measurement run)

Only a gas/timing pilot (`test_pilot`: one maze per world, one race) had run
when this section was written.

### 0.1 Facts read from code that shape the design

- The daily race (`WorldLoops.claimDaily` -> `DailyRaceLib`) is: today's
  maze (rolled once per world per day), bud car 0 at eps 4, ghost car 1 at
  eps 3, CONTACT ON, Lane Blotto duels, noLearnMask 3, seed
  `keccak("WL.daily", world, day, track)`. One race per (bud, day): a retry
  replays identically, so each (bud, day) has exactly one outcome.
- With a daily ghost registered, the base tier is scored IN the head-to-head
  race (contact on). "Solo" below therefore means two things, both measured:
  S = the race with no ghost registered (what W5/W6 run today), and
  B = base tier achieved inside the head-to-head race.
- `claimDaily` requires only that the bud EXISTS in the world, not that it
  is certified.
- READ FROM CODE — product gap: `WorldCampaign._bud` copies the parent's
  brain KIND. Genesis lines are kind 2 (4 move actions: no jump, no fire).
  No contract exposes `promoteBrain` (kind 2 -> 3) to players, so on the
  current product path NO NN bud can ever jump or shoot: W3 Jumping and
  W4 Shooting cannot be certified by any NN pet (their trials are jump- /
  crate-required, measured "movement-only 1000 x40"). The W3/W4 dailies can
  still be CLAIMED by an uncertified kind-2 bud.
- READ FROM CODE: NN brains see the carry/plot "work ahead" route flag
  (value 7 in the 4-direction key) but not the CARRY holding bit (NN carry
  sense deferred, w5-delivery-world.md (e)). W5's bar (12) and W6's bar (20)
  were measured on TABULAR brains only.
- No world has a daily ghost or wager ghost registered by any script today:
  every campaign daily currently runs SOLO.

### 0.2 Arms (per world)

- CERT_<line>: certified NN buds from each Genesis line that can certify,
  raised by a fixed "player" protocol (trial first — trials are free — then
  train 40-race blocks round-robin over the world's rungs, re-trialing every
  block, until certified or the race budget is spent). Non-rootable worlds
  branch in (`budFromBud`) from a certified W1 bud of the same line.
- UNTRAINED: the same branch-in bud with ZERO training in this world (W1: a
  founder starter's bud, untrained).
- BLANK: a random-init kind-2 brain (floor; not a product path).
- OFFWORLD: a bud certified on a different world, branched into this one
  untrained is UNTRAINED; OFFWORLD is the certified bud of ANOTHER world
  raced directly on this world's daily (W1<->W2, W5<->W6, W3/W4 <- W1/W2).
- COLLAPSED: an over-trained bud (only if cheap).
- Days: 20 measurement days (DAY0..DAY0+19); the ghost is picked on 10
  SEPARATE calibration days so the ghost pick does not overfit the
  measurement mazes.

### 0.3 Pass/fail expectations (the criteria the tuning is judged by)

Per world, with S / B / G the certified arms' solo finish, base-in-h2h, and
ghost-beat rates over (buds x 20 days):

- SOLO ACHIEVABLE: certified S >= 70%. Too hard if S < 50%.
- SOLO IS A SKILL CHECK: certified S - UNTRAINED S >= 20 points (else the
  daily pays for showing up).
- GHOST MEANINGFULLY HARDER: certified G <= S - 20 points, and G in
  [15%, 60%]. G < 10% = impossible; G > 70% = not harder.
- GHOST IS A SKILL CHECK: certified G - UNTRAINED G >= 15 points and
  certified G > OFFWORLD G (two-proportion z >= 2 where n allows). A race
  where the ghost-beat rate does not move with bud skill is a coin.
- Shared items (W5/W6): equal-strength mirror (two certified buds, both
  car orders) within 50 +- 12%; a stronger bud (certified vs untrained) wins
  >= 65% as car 0 AND as car 1. If the item split alone (who got more
  pickups/plots) predicts the winner in >= 90% of decided races AND the
  certified-vs-untrained gap is < 15 points, sharing makes it luck ->
  recommend per-car items.

### 0.4 Predictions

- P1: the ladder line certifies W1 frozen (as §11 measured); ring and
  balanced do NOT certify W1 within a 1600-race budget.
- P2: W1 is a transfer test (open 11x11 maze vs ladder rungs); certified
  solo S in 40-80%.
- P3: W2 (13x13, venturi) is the hardest racing daily; certified S < W1's.
- P4: no NN pet certifies W3/W4 (product gap above); kind-2 buds finish the
  W3 daily >= 30% (braided detours around hurdles) and the W4 daily <= 20%
  (crates on the line block a non-shooter).
- P5: NN buds certify W6 (the plot flag is visible to NN); W5 NN
  certification is uncertain (no holding sense) — predict < 50% of NN buds
  certify W5 within 2400 races.
- P6: contact-on head-to-head vs an eps-3 certified ghost: certified G in
  20-45% on racing worlds.
- P7: shared items: equal-strength mirror ~50%; the pickup majority decides
  >= 80% of decided W5 races.

## 1. Results

(pending)
