# Verb Frontier — the ahead-of-time verb reservation memo (2026-09-05)

Owner directive: before the L2 rules-as-data pass ("Minecraft mod layer"),
sweep the game canon for verbs worth reserving columns/senses/tiles for.
Five parallel genre sweeps ran (racing, arena combat, grid tactics, co-op
sandbox, creature games + RL literature); this memo is the synthesis. Every
candidate below was pre-filtered through the law of verbs (finding #36):
sense + legality + tile/entity pairing + own-transition credit +
deterministic per-tick effect. Source URLs live in the sweep transcripts;
conclusions only here.

## The budget (measured constraints, from the RL literature lane)

- Sample cost is LINEAR in action count (Li et al. 2021, minimax bound);
  overestimation bias grows with more actions.
- Action MASKING absorbs the exploration cost of a bigger nominal space
  almost completely (Huang & Ontanon) — but only filters ILLEGALITY; it
  does not reduce value-noise among simultaneously-legal verbs.
- "Large action space" in the literature = hundreds+. Our range is
  "moderate, watch it."
- Factored verb-per-tile design is directly endorsed over flat lists
  (Q-PAMDP; factored Q-decomposition, NeurIPS 2022).
- NO published ceiling for tiny nets; degradation tracks EFFECTIVE
  PER-STATE LEGAL BRANCHING, not nominal count.

**THE CEILING: ~12-15 nominal actions for the 16-hidden TD(0) net, iff
legality keeps the per-state legal set <= 6-7.** We are at OUT=9 → nominal
headroom of ~3-6 action slots, ever. The scarcer resource is the SENSE BUS:
16 free Tier-C channels (cols 56-71). Spend both budgets like they're the
last ones — because they are.

**The real learnability axis is not action count.** The hazards are:
(1) legality that fires on most ticks (dilutes masking's benefit), and
(2) DELAYED, OPPONENT-MEDIATED credit (reward lands when a rival does
something later) — the exact shape the plasticity law punishes.

## The free-verb discovery (the sweep's biggest synthesis win)

Many top candidates need ZERO new head columns, because they are not
actions — they are resolution rules, contact rules, or legality extensions
of existing actions:

- **Move-modifiers** (DRAFT): a bonus condition on MOVE, sensed not chosen.
- **Contact verbs** (PICKUP/DROP-on-tile): drive onto the tile — the whole
  harvest mode already works this way.
- **Resolution rules** (RAM-as-rule): MOVE into an occupied cell shoves if
  the cell behind is free — Into the Breach's entire tactical layer is
  this one rule ("the ground deals the damage").
- **Legality extensions** (BURROW): JUMP's exact proven shape pointed at a
  new tile family — new sense + tile, zero new columns.

Head columns are for verbs that are genuinely a CHOICE against an
alternative each tick. Everything else rides free.

## Tier 1 — ADOPT-NOW (reserve senses + tiles; measure next)

| Verb | Form | Cost | Convergence |
|---|---|---|---|
| RAM / SHOVE | resolution rule on MOVE (v1); dedicated action only if choice matters | 1-2 sense ch (enemy-adjacent — partially shared w/ fire cone) | 3 lanes independently (#1 in racing, arena, tactics) |
| CARRY / HAND-OFF | contact pickup/drop (v1, zero actions); PASS-to-teammate as the one possible new action | 2-3 sense ch (holding bit, item-type, teammate-adjacent) | co-op lane #1; unlocks CTF/delivery/Overcooked as pure L2 config |
| DRAFT / SLIPSTREAM | move-modifier: +1 cell when tucked behind a rival within K on heading | 1 sense ch (reuses fire-cone geometry) | racing #1; near-zero risk, pure racing depth |

- RAM notes: needs a deterministic simultaneous-ram tie-break (lower carId
  or speed-priority); SHOVE-INTO-HAZARD (push onto hazard/hurdle = heavy
  damage in dm) is a free upgrade once RAM + S-DM exist. Measure WITH the
  S-DM data — RAM is deathmatch-adjacent.
- CARRY notes: the "holding" bit is our first INTERNAL-STATE sense channel
  (all current senses are world-relative) — small encoder addition,
  reserve it early. Belt tile (DEPOSIT-ON-ROUTE) puts all routing in tile
  logic: the net learns one deposit, the map does the rest — ideal L2 fit.

## Tier 2 — RESERVE in the L2 tables (build later, gates named)

| Verb | Gate before build |
|---|---|
| MINE / BOMB (placed, fused hazard) | 4-lane convergence BUT delayed opponent-mediated credit = the named hazard. Gate: a shaped-credit experiment (small immediate reward for a legal on-route drop, per the W3 content law) must show TD learns it. Reserve: HAZARD tile class + fuse-ahead sense ch. |
| BURROW (JUMP shape on DIGGABLE tile) | none scientific — it's JUMP's certified shape. Gate is content demand: build with the world that needs it. Reserve: DIGGABLE tile class. |
| SWAP PLACES (adjacent car, instant exchange) | rivalry/duel scope only (D12: opponent-verbs don't generalize to open matchmaking). Zero new tiles; 1 action. Gate: a duel-mode home for it. |
| BLOCK (negate inbound fire; legal only when a live shot is on your line) | M-DM1/M-DM2 TTK data (the standing dodge/parry ruling). Tick-honest: senses an already-fired bullet, not intent. Parry/REFLECT rejected (sub-tick timing). |

## Tier 3 — DEFER (shapes noted, no reservation)

- Resource meters (BOOST BURN, ammo/RELOAD, PIT/RECOVER): all need an
  internal meter channel + pickup tiles; degenerate to "always burn"
  without scarcity/cost coupling. Revisit when venue economics want a
  spend decision.
- IGNITE (flammable→burning tile flip): clean tile-directed area denial;
  a future world's verb, not a reservation.
- STUN (cone stun iff target on conductive tile): senses another entity's
  cell = new indirection + D12 rivalry-scope. Duel-content only.
- TANDEM-CARRY (two pets, same heavy object, same tick): deepest co-op in
  the canon, hardest coordination signal we'd ever ask of TD. Prototype
  LAST, behind a shared "ready-to-lift" tile glow.

## REJECTED (with reasons, so nobody re-litigates)

- Parry/reflect: sub-tick timing flattened to uselessness on a tick engine.
- BRACE / telegraphed threats: Into the Breach's real genius, but it's an
  ENGINE REDESIGN (expose next-tick enemy commitments pre-resolution),
  not a verb. Note for a far-future mode, not the verb list.
- Continuous-aim THROW (Pikmin form): prohibited class; the discrete
  cone-throw variant collapses into CARRY+fire-cone machinery anyway.
- BRAKE/overspeed: genre-authentic but there is nothing to brake FOR
  (hurdles have no speed-failure state); only revisit if one is added.
- Factorio throughput logic: even Factorio simplified it; belts enter as
  the dumb DEPOSIT-ON-ROUTE tile only.

## The bloodline pattern (economy hook, 3 independent precedents)

Digimon armor-evolution lines, Monster Rancher breed-gated technique
inheritance, Pokemon badge/egg-move gating — all three converge on: A VERB
IS AN INHERITABLE TRAIT OF A CERTIFIED LINEAGE. This maps 1:1 onto our
"evolution flows through Ghosts" rule: author each new verb as expressible
only by budding from a certified ancestor that has it. Verb access becomes
a scarce, tradeable bloodline property — the sweep's best economy finding.
(Owner decision at each verb launch: founder-seeded like genesis, or
world-earned like W3/W4.)

## Sense-bus reservation sketch (of the 16 free Tier-C cols 56-71)

enemy-adjacent/ram (2) · holding+item-type (2) · teammate-adjacent (1) ·
draft-ahead (1) · fuse/hazard-ahead (2) · inbound-shot (1) · internal
meter (1) · diggable-ahead shares the tile-family encoding → ~10 spoken
for, ~6 unreserved. Do NOT spend the last 6 in the L2 pass.

## Hand-off to the L2 memo

The L2 tile-class table gains reserved rows: HAZARD(placed), DIGGABLE,
BELT, PICKUP-ITEM, FLAMMABLE/BURNING, CONDUCTIVE, BOULDER. Reserving the
enum slots + sense channels now is cheap; retrofitting them after external
creators build on L2 is not. That is the whole point of this memo.

## OWNER RULING (2026-09-06): adopt all viable verbs

"Why not all that we can — give creators optionality." Tier-1 (RAM,
CARRY, DRAFT) measurement lanes greenlit, RAM first (3-genre pick,
deathmatch-adjacent, near-free). Tier-2 proceeds as its named gates
clear (MINE shaped-credit experiment, BURROW content demand, SWAP
duel home, BLOCK stays benched with dodge). The skill-slot framing:
pets' skill space fills by training; branching makes unused skills
cheap; creator usage decides which verbs earn permanent space.

## MEASURED (2026-09-06, RAM v1)

RAM/SHOVE built as a MOVE resolution rule and measured (test/RamSim.t.sol, a
*Sim so the default suite excludes it; kind-2 movers, 8 rotating seeds/arm).
VERDICT: **ADOPT** — the rule fires, shows a measurable controlled depth delta,
and is byte-exact when off. The depth it delivers in RACING is TEMPO / anti-
blocking (break through a stalled rival in a narrow lane), NOT the "line denial"
the sweeps literally promised: a forward-shove pushes the rival further ahead, so
it cannot enable an overtake. The strategic depth (shove-into-hazard, positional
denial) is a DEATHMATCH follow-up, exactly as the memo predicted ("RAM is
deathmatch-adjacent; measure WITH the S-DM data").

THE RULE (QRaceEngine.sol). A car that MOVES (action 0-7, position actually
changed) into the cell held by a STATIONARY live rival (target's proposed cell ==
its current cell) SHOVES that rival ONE cell along the mover's heading iff the
cell behind is FREE (in bounds, not movementBlocking, no intact crate, unoccupied
by any live car's current OR proposed cell); otherwise the move just STOPS (v1
legacy behavior — no shove, no damage). Resolved in a dedicated pass in
simulateTick BETWEEN the dm fire resolution and the collision loop
(QRaceEngine.sol:1939-1996), so it NEVER enters the collision-duel machinery — a
successful shove leaves mover and shoved car in distinct cells and the shove cell
is proven unique, so the pairwise duel loop can't fire on them (mirrors the dm
fire pass, finding #45). Free-cell check: _cellFreeForShove (QRaceEngine.sol:1499).
Shoved cars take NO damage in racing; shove-into-hazard damage is the deferred dm
upgrade. TIE-BREAK for simultaneous rams of one target = ascending car INDEX
(lowest-index rammer lands the shove; the vacated cell is then contested by the
normal collision rule). Justified over speed-priority: matches the collision
loop's i<j and the D8 ranking tie-break, is total/reproducible, and a two-sided
ram of one stationary target is a rare geometric coincidence — not the every-tick
killing-blow event #45's seat-bias fix addressed — so it can't produce a
systematic seat win.

MODE GATING (byte-exact bar, the shipped invariant). RaceCfg.ramEnabled
(QRaceEngine.sol:640, default false) -> ModeSpec.ramEnabled (line 693) via
buildMode (line 727). Off => the whole pass is skipped: no nxA/nyA mutated beyond
the legacy path, no rps duel entry added/removed/reordered. Confirmed byte-exact:
single-car and walled no-contact two-car replayHashes are IDENTICAL off vs on
(M-RAM3). The full default suite is byte-exact by construction (no existing test
sets ramEnabled).

SENSE DECISION / BUDGET SPEND = ZERO new channels. Enemy-directly-ahead is ALREADY
exposed: the D12 opponentSense flag-5 route nibble (raceStateHash, QRaceEngine.sol
:819-833) lights the heading-direction lookahead cell whenever a live rival
occupies it — exactly the cell a mover would ram — for TABULAR brains; NN brains
also get the richer Tier-C opponent-speed cols 56-71 when opponentSense +
nnExtInputs. The verb-frontier sketch reserved 2 channels for enemy-adjacent/ram;
RAM v1 spends 0 of them (reuse before spend). No new action column either (RAM is
a resolution rule on MOVE, not a choice), so legalMask/chooseAction/applyQUpdates
are untouched — the pet learns ram implicitly from movement columns + flag-5.
Measurement readout: per-car shove tally Car.rams (line 525) -> LastRace.rams
(line 322) -> getLastRaceRams (line 2681), populated only when ramEnabled (off the
replay path, so replayHash is unaffected).

M-RAM1 (does it fire?):
- MECHANIC probe (baseline movers, eps 70 so cars move into occupied cells by
  chance): 11 shoves across 6/8 races -> the rule fires under contact.
- NATURAL, greedy pets (eps 4): ram-OFF-trained pets = 0 shoves in 0/8 races
  (they learned LEGACY occupied-cell avoidance: under old rules moving in = a
  losing duel, so they route around it). ram-ON-trained pets = 6 shoves in 5/8
  races AND finish 8/8 (vs 6/8) FASTER (meanSteps 15/16 vs 25/18): trained with
  the rule, pets use the shove to break through instead of stalling. So "do rams
  occur naturally" depends on the training world — a verb only appears once pets
  are raised with it on (consistent with the bloodline framing).

M-RAM2 (does it create depth?): the CLEAN controlled A/B — the SAME two ram-
trained pets, SAME 8 seeds, only ramEnabled flipped. RAM off: win split 4/4,
meanSteps 17/16, 0 shoves. RAM on: win split 6/2, meanSteps 15/16, 10 shoves in
6/8 races. Delta: dWin0 = +2, car-0 tempo -2 ticks. Turning the rule on (nothing
else changed) measurably reshapes outcomes and improves the winner's tempo.

M-RAM1b (learning, head-to-head, CONFOUNDED): ram-trained vs ram-naive, both ram-
on, = 3/8 for the ram-trained pet (it shoves 3x, the naive pet 0x). Ram usage did
NOT confer a head-to-head win edge here — but the two are different brains
(different seeds/partners), so this arm is confounded; M-RAM2's same-pet toggle is
the load-bearing depth signal, not this.

M-RAM3 (regression): single-car plain corridor and walled no-contact two-lane both
replayHash-IDENTICAL off vs on. Zero regression when off.

GATE (rams occur / >=1 depth delta / zero regression when off): ALL MET -> RAM v1
SHIPS mode-gated off. FOLLOW-UPS: (1) shove-into-hazard damage in deathmatch (the
free dm upgrade once RAM + S-DM coexist — measure with S-DM data per the memo);
(2) the true positional/line-denial depth lives in dm, not racing (forward-shove
can't overtake) [MEASURED 2026-09-06 -> BENCHED, no operating point; see "RAM x DM
line-denial" below]; (3) if a future arm shows seat-bias in simultaneous rams,
escalate the index tie-break to the shipped seed-rotation primitive (#45).

## MEASURED (2026-09-06, CARRY v1)

CARRY/HAND-OFF built as a CONTACT pickup/drop verb (ZERO new actions) and measured
(test/CarrySim.t.sol, a *Sim so the default suite excludes it; TABULAR movers — the
holding bit lives in the tabular state hash; 8 rotating seeds/arm). VERDICT:
**ADOPT** — the pickup->deliver loop CLOSES, the delivery half is a genuine LEARNED
INTERNAL-STATE skill (the first in the game), and it is byte-exact when off. CARRY
is the substrate CTF/delivery/Overcooked ride on as pure L2 config (EVENT_COUNT +
winEventClass = EV_DELIVER).

THE RULE (QRaceEngine.sol). carryEnabled arms a per-car CONTACT resolution in the
post-move per-car loop (QRaceEngine.sol:2191, mirroring the PLOT harvest block, NOT
the RAM pre-collision pass — carry redirects nothing, it just reads the entered
cell): drive onto an ITEM tile (0x90) with EMPTY hands -> auto-PICKUP (car.carrying
:= true, the item overlay cell cleared, pickups++); drive onto a DEPOSIT tile (0xA0,
the BELT / "DEPOSIT-ON-ROUTE" tile the memo named) while HOLDING -> auto-DROP
(carrying := false, delivers++, EV_DELIVER emitted). Both tiles are NON-BLOCKING
road (the move is not reverted). v1 items do NOT respawn (finite-item delivery); the
race-local item overlay is Sim.itemPresent (1 = un-picked), seeded by the SAME
one-pass init scan the crate/plot overlays use and ONLY when carryEnabled (so an
item tile on a non-carry race stays inert reserved road). Deposits need no overlay
(infinite drop points).

TILES (TileTable.sol:115/119). isPickupItem(0x90) + isDeposit(0xA0) added as the
fireable/isPlot single-identity affordance rows. Both bytes were ALREADY reserved
classes (reservedClass gap 0x50..0xC0), so speed()/movementBlocking/registerableClass
were already correct (non-blocking road, WorldRegistry-registerable) and stay
byte-exact — the two new rows only give the carry machinery its identity test. No
WorldRegistry change (it gates on registerableClass, which already accepts both).

INTERNAL-STATE SENSE / BUDGET SPEND. The "holding" bit is the FIRST internal-state
sense (every prior sense is world-relative). Spend: ZERO new nibble-alphabet value,
ZERO new NN/world channels, ONE tabular state-hash bit. (a) HOLDING BIT: raceStateHash
ORs CARRY_HOLD_BIT = 1<<16 (QRaceEngine.sol:885) into the tabular key when carrying —
stateHash uses only bits 0..15 (the 4 route nibbles), so bit 16 is the first free
high bit and cleanly forks the policy: the SAME cell has two behaviours (route to
items when empty, to the deposit when full). (b) ROUTE SENSE: REUSES the plot "work
ahead" flag VALUE 7 (QRaceEngine.sol:944) — a carry world authors no plots, so 7 is
unambiguous; it is lit on the cell ahead that is the AFFORDANCE-shaped target for
THIS car's holding state (an un-picked item when empty, a deposit while holding). No
new nibble value = the NN flag-decoder aliasing (flag 7 already collides in
activeFromHash: COL_FLAGS + d*7 + 7) is not worsened. TABULAR ONLY in v1: the NN
column decoder reads only the low nibbles, so a carried item is invisible to an NN
brain — NN carry sense DEFERRED (needs a dedicated Tier-C column + the widened flag
decoder; reserve ext bit 29 / col 57, per RAM's "reserve before spend"). The
verb-frontier sketch reserved 2-3 channels (holding, item-type, teammate-adjacent);
CARRY v1 spends ~0 of the shared bus and 1 tabular key bit. Item-type + PASS-to-
teammate remain deferred (v1 needs only the holding bit, exactly as scoped).

REWARD / WIN-CONDITION. EV_DELIVER = 3 (QRaceEngine.sol:710) routes through the
generic eventReward seam alongside SMASH/HIT/HARVEST, folded in BOTH the NN and
tabular applyQUpdates. Default payee = INDIVIDUAL (finding #47's default ruling);
TEAM available as config for contested geometries. The EVENT_COUNT ranking is
generalized to tally delivers when winEventClass == EV_DELIVER (QRaceEngine.sol:2282)
— byte-exact for the shipped EV_HARVEST case — so delivery/CTF is a first-class win
condition. Readout: getLastRaceCarry (QRaceEngine.sol:2878) exposes per-car
pickups[] + delivers[] off the replay path (populated for eval races too, so a
frozen policy's loop is measurable without a reward armed).

MODE GATING (byte-exact bar, the shipped invariant). RaceCfg.carryEnabled (default
false) -> ModeSpec.carryEnabled via buildMode (QRaceEngine.sol:782). Off => the
item overlay is never allocated, the contact block and the route/holding sense are
skipped, no EV_DELIVER folds, and the carry tiles degrade to inert reserved road.
M-CAR3 confirms it: (a) a carry FIELD with carryEnabled OFF replays byte-IDENTICALLY
to the SAME field with the item/deposit cells painted plain road (carry tiles ARE
inert road when off); (b) carry off vs on on a carry-free corridor is replayHash-
IDENTICAL (the pass is inert without carry tiles). The full default suite is
byte-exact by construction (no default-suite test sets carryEnabled) and stays
GREEN: 299/299 (43 suites, 0 failed).

M-CAR1 (does the loop CLOSE?): single pet, 1-wide dead-end shuttle (deposit at the
bay, 3 items down the lane, finish anchor at the dead end so descending toward items
is +progress and the come-back is pulled by the +40 delivery). TRAINED (carry on +
delivery reward): pickups 24 / delivers 24 over 8 races = the PERFECT loop, 3/3 items
delivered EVERY race (8/8). UNTRAINED control: delivers 6. The gate (trained delivers
> control) is MET. WHICH-HALF DIAGNOSIS (the requested finding), made concrete by a
third arm — NO-SIGNAL (carry mechanic ON but deliverReward 0 during training):
pickups 6 / delivers **0**. So without the reward+holding signal the pet still PICKS
UP (incidental to driving — the pickup half is free) but NEVER DELIVERS: the delivery
half is the genuinely LEARNED internal-state skill (redirect toward the deposit once
holding), and it starves exactly when the holding sense has nothing to optimize
against. This is the game's first skill that is impossible without an internal-state
sense — pickup rides on movement, delivery does not.

M-CAR2 (division of labor): 2 pets, INDIVIDUAL credit (#47 default), two dead-end
item lanes + one shared central deposit, symmetric finish anchor (no lane bias),
adjacent starts (the #41 "do adjacent pets split?" test). Result: BOTH pets fully
productive (delivers 7 / 7) with OPPOSITE dominant lanes (car0 right lane 134 vs 111
ticks, car1 left lane 165 vs 21 ticks) -> laneOwnership = YES. Division of labor
EMERGES under individual credit on this blocking-lane geometry (consistent with #41
lane ownership; #47's individual-default holds — no free-rider collapse because the
1-wide lanes structurally forbid pile-up). Informative, not gating.

M-CAR3 (regression): all three replayHashes identical (see MODE GATING above). Zero
regression when off.

GATE (loop closes / zero regression when off; M-CAR2 informative): ALL MET -> CARRY
v1 SHIPS mode-gated off. FOLLOW-UPS: (1) NN carry sense (dedicated Tier-C holding
column + widened flag decoder — a QBrainLib change) so NN brains can play carry
worlds; (2) item-type sense channel + PASS-to-teammate (the one possible new CARRY
action) when a world needs them; (3) TANDEM-CARRY (Tier-3) remains the deferred
deep-coop prototype behind a "ready-to-lift" tile glow.

## MEASURED (2026-09-06, DRAFT v1)

DRAFT/SLIPSTREAM built as a MOVE-MODIFIER (a resolution rule on MOVE, ZERO new
actions) and measured (test/DraftSim.t.sol, a *Sim so the default suite excludes it;
kind-2 NN movers with opponentSense — RAM's recipe, since DRAFT is the opponent-
sense verb; 8 rotating seeds/arm). VERDICT: **ADOPT** — the slipstream fires, it is
byte-exact when off, and the clean controlled A/B shows a measurable win + tempo
delta. HONEST CAVEAT that separates DRAFT from RAM and CARRY: DRAFT is a PURELY
PASSIVE modifier (it fires whenever a car is tucked behind a rival, never a chosen
action), so an off-trained pet drafts just as much as an on-trained one — there is
no "only-appears-when-trained-with-it-on" bloodline property here (M-DRF1). What
DRAFT delivers is not a learned verb but pure RACING DEPTH: flip it on and the SAME
pets race measurably faster AND the trailing car can overtake a stalled leader it
otherwise never could (the M-DRF2 delta). That is exactly what the frontier promised
this verb (":61 near-zero risk, pure racing depth"); the passivity is the reason it
is near-zero risk.

THE RULE (QRaceEngine.sol). A car that MOVES (action 0-7, position actually changed)
while TUCKED behind a live rival gets the SLIPSTREAM bonus: it advances ONE extra
cell along its heading beyond its landing cell iff that cell is FREE; otherwise the
move is unchanged (v1 no-op — no bonus, no tally). "Tucked" = a live rival occupies
the cell exactly `speed` cells ahead on the mover's heading — THE SAME cell the D12
opponentSense flag-5 overlay lights (raceStateHash) — read against the tick-start
rival positions the observation snapshot (obsA) used, so the pocket the pet SENSED
is exactly the pocket that pays. Resolved in a dedicated pass in simulateTick placed
AFTER the RAM shove pass and BEFORE the collision loop (QRaceEngine.sol:2140-2192),
reusing the RAM free-cell helper _cellFreeForShove (QRaceEngine.sol:1613) for the
extra cell (in bounds, not movementBlocking, no intact crate, unoccupied by any live
car's current OR proposed cell). Because the free-cell test rejects any cell another
car's current/proposed occupies, distinct drafters always extend into distinct cells,
so — unlike RAM — DRAFT needs NO tie-break. Unlike RAM's forward-shove (which pushes
the rival FURTHER ahead and can never enable an overtake, finding of RAM v1), the
slipstream ends one cell PAST the rival's pocket: it CAN overtake a stalled or slower
leader (the extra cell is free precisely when the leader is stuck on goo / skipping a
turn; when the leader is cruising, its own proposed cell fills the extra cell and the
free-cell test cleanly denies the bonus — no free overtake of a moving rival). The
advance resolves entirely in movement before the collision loop, so a drafter that
pops into a contested cell still duels by the normal rule — a slipstream is a tempo
edge, never a collision bypass. Per-car tally Car.drafts (QRaceEngine.sol:571) counts
SUCCESSFUL slipstreams -> LastRace.drafts (:343) -> getLastRaceDrafts (:2986),
populated only when draftEnabled (off the replay path, so replayHash is unaffected).

MODE GATING (byte-exact bar, the shipped invariant). RaceCfg.draftEnabled
(QRaceEngine.sol:714, default false) -> ModeSpec.draftEnabled (:778) via buildMode
(:818). Off => the whole pass is skipped: no nxA/nyA mutated beyond the legacy/RAM
path, no rps duel entry added/removed/reordered, no drafts tallied, lr.drafts empty.
Confirmed byte-exact by M-DRF3: single-car plain corridor and walled no-contact
two-lane both replayHash-IDENTICAL off vs on. The full default suite is byte-exact by
construction (no existing test sets draftEnabled) and stays green.

SENSE DECISION / BUDGET SPEND = ZERO — the CHEAPEST verb yet (cheaper than RAM). No
new sense channel, no new nibble-alphabet value, no new NN/world column, no tabular
key bit, no new action column, AND no reward event. The pocket the mechanic reads is
exactly the cell the EXISTING D12 opponentSense flag-5 route nibble lights
(raceStateHash, `car.x + dx*speed` along each direction), so the enemy-ahead signal
the pet already senses IS the draft trigger — the mechanic scans live positions
directly (as RAM does), but because it uses the identical `speed`-ahead-on-heading
cell, the sense and mechanic agree EXACTLY (better than RAM, whose flag-5 reuse the
RAM v1 memo flagged as only approximately aligned). No reward is armed because the
tempo IS the reward: the extra cell lands the drafter closer to the finish, reinforced
by the existing finish-order/progress signal, so applyQUpdates / legalMask /
chooseAction are all untouched. The verb-frontier sketch reserved 1 channel for
draft-ahead (:123); DRAFT v1 spends 0 of it (reuse before spend). Kind-agnostic
(tabular and NN both get the flag-5 signal; measured on NN).

M-DRF1 (does it fire? + the passivity finding):
- MECHANIC probe (baseline movers, eps 70 so cars tuck behind a goo-stalled rival by
  chance): 18 slipstreams (10/8) across 5/8 races -> the rule fires under contact.
- APPEARANCE check, greedy pets (eps 4), both draft-ON at eval: draft-OFF-trained pets
  = 27 slipstreams (12/15) in 8/8 races; draft-ON-trained pets = 22 (10/12) in 7/8.
  So off-trained pets draft AS MUCH as on-trained — because on a forced-single-file
  corridor being tucked is a GEOMETRIC consequence of racing, not a learned choice.
  This is the honest inverse of RAM (off-trained = 0 shoves, they learned to avoid the
  occupied cell) and CARRY (delivery starves without the holding sense): DRAFT is the
  purest "free verb / move-modifier, sensed not chosen" in the canon, so the bloodline
  "only-appears-when-raised-with-it-on" framing does NOT apply — the verb appears for
  anyone tucked. DRAFT's value is depth (M-DRF2), not gated appearance.

M-DRF2 (does it create depth? — the load-bearing controlled A/B): the SAME two draft-
trained pets, SAME 8 seeds, only draftEnabled flipped. DRAFT off: win split 5/3,
meanSteps 16/17, 0 slipstreams (0/8 races). DRAFT on: win split 3/5, meanSteps 14/14,
21 slipstreams in 8/8 races. Delta: dWin0 = -2 (the win split swings 5/3 -> 3/5 — the
trailing car uses the slipstream to overtake a leader it could never pass on a 1-wide
track), car-0 tempo -2 ticks, car-1 tempo -3 ticks. Turning the modifier on (nothing
else changed) measurably reshapes the finish order AND speeds BOTH pets up. This is
the load-bearing depth signal (mirrors RAM's M-RAM2: one flag flipped, a real win +
tempo delta).

M-DRF1b (learning, head-to-head, CONFOUNDED): draft-trained DA vs draft-naive B, both
draft-on, = 5/3 for the draft-trained pet (11 slipstreams vs the naive pet's 9). The
trained pet wins more and drafts slightly more — but the two are different brains
(different seeds/partners), so this arm is confounded, consistent with the passivity
finding (both pets draft freely). M-DRF2's same-pet toggle is the load-bearing signal,
not this.

M-DRF3 (regression): single-car plain corridor and walled no-contact two-lane both
replayHash-IDENTICAL off vs on. Zero regression when off.

GATE (slipstreams occur / >=1 depth delta / zero regression when off): ALL MET -> DRAFT
v1 SHIPS mode-gated off. FOLLOW-UPS: (1) LONGER pocket K (slipstream from >1 cell back)
would need a real new sense channel (flag-5 only lights the single `speed`-ahead cell)
— reserve the draft-ahead channel (:123), do not spend it until a world wants trailing-
at-range drafting; (2) a DRAFT-vs-lateral tradeoff (pull in behind vs hold your own
lane) is the geometry that WOULD make drafting a learned choice — author a 2-wide
merge track if a world needs draft to be a skill rather than a passive bonus; (3)
because DRAFT overtakes past a STALLED leader, it composes naturally with the goo /
skip-turn tiles and (in deathmatch) with RAM's shove-into-hazard — a shoved-then-drafted
combo is a deferred dm measurement once both run together.

## MEASURED (2026-09-06, RAM x DM line-denial)

The queued RAM v1 FOLLOW-UP #2 (":225-226 — the true positional/line-denial depth
lives in dm, not racing") measured over the SHIPPED primitives (test/RamDmSim.t.sol,
a *Sim so the default suite excludes it; ARM D dm bootcamp shooter reproduced
VERBATIM from DeathmatchDuelSim, cloned symmetric; 8 rotating seeds/arm; small-box
config per deathmatch.md #42-46). VERDICT: **BENCH — no operating point.** The dm+RAM
wiring is live and byte-exact-off, but the ranged-fire dm optimum STRUCTURALLY
excludes the melee shove, so line-denial never fires in the deathmatch duel: flipping
ramEnabled is a perfect no-op across every hp and both open/cover geometry. This is
the honest dodge precedent (#46): BUILT, BENCHED, no viable operating point. NOTE:
shove-into-hazard damage (FOLLOW-UP #1) stays queued behind the HAZARD 0xC0 tile row
(no engine behavior yet, verb-frontier.md:64-65 / TileTable.sol:78) — explicitly OUT
OF SCOPE here; this lane added no engine code.

WHY IT CANNOT FIRE (the structural mismatch). The RAM rule shoves only when a car
MOVES into a STATIONARY rival's cell with the cell behind free (QRaceEngine.sol RAM
pass :2111, after the dm fire pass :2058). The dm fire mechanic rewards RANGED
standoff (SHOOT_RANGE 3, TTK = 1 hp/tick, seed-rotated fairness #45). A greedy dm
policy that fires at range never chooses to close-and-shove — firing dominates
melee-contact. And the shove is PURELY POSITIONAL (no damage in dm today), so its
only possible payoff — displacing a rival out of cover / into a fire lane — depends
on the ORDINARY fire pass on the FOLLOWING tick seeing the new cell. Since the policy
never generates the contact, that payoff is never realized.

M-LD1a WIRING (does the dm+RAM pass fire at all?): forced-contact sticky 1-wide
corridor (RamSim recipe), dmHp=200 so fire can't end the 48-tick window, eps 70 to
force moves into the goo-frozen leader -> **32 shoves across 6/8 races** (15/17 per
seat), alongside 137/112 fire hits. So the pass is LIVE in dm mode; every 0 elsewhere
is policy/geometry, not a broken feature.

M-LD1b (does it fire in the DUEL box?): interior-7 cover box. eps70 = 0 shoves / 0
resolved (random wander never lands the stationary-into-contact config). GREEDY (the
real policy) = resolves 8/8 at firstElim 48/48/48 (TTK = hp exactly, confirming #45),
379/381 fire hits, and **0 shoves**. The trained shooters staredown and trade fire;
they never move into contact.

M-LD2 CONTROLLED A/B (flip ONLY ramEnabled, same pets, same seeds): OPEN box hp
40/48/64 and COVER box hp 48. ram-off and ram-on are **byte-identical on every metric**
— resolved 8/8, firstElim = hp exactly (40/48/64), hits (317/315, 381/379, 508/508,
cover 380/380), 0 shoves both sides. dWin = 0, dTTK = 0. Turning the rule on changes
NOTHING in the resolved duel because no shove ever fires.

M-LD2b FORCED-CONTACT (2-wide short channel, RAM's best shot): greedy = 0 shoves
(off == on identical, 0/8 resolved, fire alone too slow at hp48/100t). Only under
exploration (eps 40) does the policy stumble into 3 shoves across 2/8 races — and
even those change no resolution. So forced adjacency alone does NOT give RAM an
operating point; a greedy fire policy still won't shove.

M-LD3 LINE-DENIAL vs COVER (shooter vs passive mover, the literal "shove out of
cover" test): in the cover box the shooter's fire is cut 215 -> 34 hits (~84%, matches
the #43 cover finding) and its rival sits aligned 453 ticks behind the hurdle field.
RAM recovers **none of it**: 0 shoves, identical hits/aligned/kills off vs on. The
ranged shooter never closes to shove the hidden rival into the fire line — the
promised mechanic fires zero times.

M-LD4 REGRESSION: a walled two-lane dm pen (cars can never contact, walls block the
cone) -> replayHash(ram off) == replayHash(ram on), byte-exact
(0xd2a188..9b14). The RAM pass is inert in dm without contact, as in racing (M-RAM3).

GATE (shoves occur in dm AND >=1 arm shows a line-denial delta AND zero regression):
wiring fires (32 shoves) and regression is clean, but the DEPTH criterion FAILS — every
duel/asymmetric arm shows an exactly-zero delta because the policy never shoves. So
RAM x DM line-denial is **BENCHED**, not adopted (RAM v1 in racing still SHIPS —
this only benches the dm line-denial follow-up).

### Laws (generalizable)
- A purely-positional contact verb has no operating point against a RANGED win
  condition: firing at range strictly dominates closing to melee, so a greedy policy
  never generates the contact the verb needs. Line-denial by shove needs either a
  melee-damage credit or shove-into-hazard damage to make closing worthwhile.
- The measured dm duel (#45: box 5-7, hp 40-64, fairness ON, dodge OFF) is a
  fire-trade staredown — TTK = hp exactly, no maneuvering contact — so ANY
  contact-triggered verb (RAM, and by the same logic melee CARRY-steal) is a no-op
  there. Contact verbs belong to a movement/collision win condition, not elimination-
  by-fire.
- Reviving RAM line-denial in dm is gated on the HAZARD 0xC0 engine row (shove-into-
  hazard damage) — a fire-INDEPENDENT payoff for the shove. Until that row exists,
  the follow-up stays queued; re-measure only after HAZARD ships.

Run:  FOUNDRY_PROFILE=sims forge test --match-contract RamDmSim -vv
