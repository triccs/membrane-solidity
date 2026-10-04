# Co-op Farming — design memo v1 (2026-09-05, owner-delegated)

Owner: "sounds like this doesn't need me" — design proceeds, owner
reviews. Everything below is built from shipped substrate; the one
genuinely new mechanism is flagged.

## The mode

Two teams (up to 4 pets each — the measured 8-car cap) on a FIELD
world; the team with the most harvested crops at the tick limit wins.

- **Plots**: extension-plane-marked cells with a race-local state
  machine (the crate-overlay pattern, shipped): untended -> tended ->
  ripe -> harvested. Tending and harvesting are CONTACT verbs (the P2
  pattern — drive onto the plot; no new actions needed for v1).
- **Timing skill**: a tended plot ripens k ticks later — the pet must
  route AWAY and come BACK. This is a memory/routing problem on the
  frozen movement substrate plus plot-state senses.
- **Senses**: plot-state-ahead flags ride the world channels (the
  verb-sense pattern, thrice-shipped: cone-crate 28-30, hurdle 31-32;
  plots take the remaining reserved channels or realm ext bytes).
- **Teams**: team assignment at race start; contention between
  teammates uses the existing collision system (D14 merit or D15
  no-contact for friendly pass-through — measure which feels right).

## The genuinely new mechanism: cooperative credit

Everything above reuses shipped machinery. The new thing is REWARD:
today rewards are per-car progress-based; farming needs
harvest-linked TEAM credit. Engine change: a race-scoped reward hook
(plot events pay the acting car, or the whole team, or split).

THE RESEARCH QUESTION (unmeasured anywhere in our record): does TD
under team reward learn DIVISION OF LABOR (you tend north, I tend
south), or do pets pile onto the same plots? The measured record says
specialization is scale-free for CONTENT — whether it emerges for
ROLES is genuinely open and is the most scientifically interesting
question left in the game.

## The gating experiment (run before any build)

FarmSim (needs the plot overlay + reward hook as a sims-only engine
branch first — the ONE build prerequisite):
- Arm A: 2 pets, INDIVIDUAL credit (harvester gets the reward).
- Arm B: 2 pets, TEAM credit (both get it).
- Field: 2-lane plot rows (a natural split exists).
- Measure: total harvests + a division-of-labor index (fraction of
  harvests per lane per pet — 0.5/0.5 split by lane = perfect roles).
- Prediction from the record: individual credit -> contention on the
  nearest plots; team credit -> free-riding risk but possibly
  emergent splitting via collision avoidance. Nobody knows — that's
  the point.

## MEASURED (2026-09-05, finding #41): the gating question is ANSWERED

Team credit -> PERFECT division of labor (both reps: lane ownership,
100% productivity, zero free-riding); individual credit is the
fragile arm (pile-up risk). The event-reward hook shipped
(crateReward/crateRewardTeam). BUILD ON TEAM CREDIT. Content law:
crops must sit on the route (open-center fields harvest nothing).

## v1 scope decision (proposed)

Ship farming as a REALM/mode after the verb worlds: plots overlay +
contact verbs + individual-credit scoring first (no engine reward
surgery — score by counting each car's harvest events from the replay,
computable off-chain/UI for casual play; on-chain team purses need
the reward hook). The cooperative-credit experiment runs in sims
meanwhile and informs the competitive version.

## MEASURED (2026-09-06, L2 step 2b — harvest built on the tables)

The mode is now BUILT on real plots (not the crate proxy): the PLOT tile
class 0xD0 with a race-local STATE machine + LAZY ripen TIMER (untended
-CONTACT-> tended -TIMER-> ripe -CONTACT-> harvested), the HARVEST event
through the generic eventReward seam (TEAM payee), and the EVENT_COUNT
win condition (team-sum HARVEST at maxTicks). See l2-rules-as-data.md
"MEASURED (2026-09-06, L2 step 2b)" for the full shape + file:line.

The #41 replication on REAL plots (test/Farm2Sim.t.sol): division of
labor REPRODUCES — team credit gives clean role-splitting (best rep
38/40, lane ownership, 100% specialization). Load-bearing qualitative
result: whenever both pets are productive they own OPPOSITE lanes at
~100% specialization; the 1-wide dead-end lane structurally forbids the
pile-up, so the only variance is whether the second pet stays productive
(co-training collapse, both arms). NUANCE / inversion vs the crate proxy:
on non-blocking dead-end plots INDIVIDUAL credit is the ROBUST arm and
TEAM is fragile — the OPPOSITE of #41. Cause is structural: #41's crates
BLOCKED lanes (pile-up penalty made individual fragile, taught team to
split); non-blocking plots + no FINISH_ORDER racing pressure (harvest's
come-back rules racing out) remove the pile-up and surface team credit's
free-rider tendency instead. The coop-credit hook itself works identically
on real plots; field geometry decides which failure mode is live. The v1
scope decision below (individual-credit first, no engine surgery) is thus
SUPERSEDED: the on-chain reward hook shipped in 2a and harvest is now a
first-class mode.

## Deathmatch adjacency (owner ruling recorded)

Damage model, TTK experimental, dodge/parry candidate with tradeoff
(1-turn stun), hurdles = cover. Farming and deathmatch share the
"race-scoped event scoring" need (harvests / hits) — one scoring
mechanism serves both modes; design them together at build time.

## OWNER RULING (2026-09-06, post-#47): DEFAULT CREDIT = INDIVIDUAL

Finding #47 (geometry picks the credit failure mode) supersedes the
#41-era "build on team credit" default: team credit's role-teaching
did not survive open non-blocking fields (free-rider collapse), so
the DEFAULT is INDIVIDUAL credit. Team credit remains available as
mode config for blocking/contested geometries where #41 showed it
shines. Creators pick; individual is the safe default.

## W6 FARM WORLD — registered content (2026-09-27, owner ruling #10 GO)

Registered by script/RegisterWorlds.s.sol via script/ContentBuilder.buildFarm
(the W5 Delivery pattern: WorldCampaign.registerWorldMode, not rootable —
buds branch in from a certified movement bud):
- rung = Farm2Sim's field byte-for-byte (11x8, two 1-wide dead-end plot
  lanes at x=2/x=8, 10 plots); trial = "outer lanes" (same idiom, lanes at
  x=1/x=9 — fresh geometry, never a rung);
- ModeSpec = Farm2Sim's measured operating point: PLOT 0xD0, harvestReward
  25, ripenTicks 2, maxTicks 30, EVENT_COUNT on EV_HARVEST, winEventTeam =
  TRUE (team scoring: team-sum tally), harvestTeam = FALSE (individual
  credit — the 2026-09-06 post-#47 default; team credit free-rides on this
  open non-blocking geometry);
- Trial bar (v1 15, SUPERSEDED — see v2 below) MEASURED by
  test/FarmWorldSim.t.sol (#32 grind protocol, 40 rotating-seed Trials per
  arm on the registered geometry via wc.train/wc.trial): BLIND max 12 (mean
  2), INTENDED@400 min 18 (mean 37), INTENDED@1600 min 21 (mean 39) ->
  separation window (12,18], mid-gap 15. One raised bud (@800) collapsed to
  mean 3 and fails — a failed raise fails its Trial. Thin: one bud per arm.
- Engine-adjacent fix that made this world certifiable: WorldCampaign.trial
  read the CARRY tally for every EVENT_COUNT world, so a harvest bud scored 0
  forever; it now reads the world's own event class (WorldCampaign.eventTally).
  WorldLoops.claimDaily still reads only CARRY (edit pending, see DEV-NOTES
  2026-09-27) — do NOT registerDaily W6 until that lands.
- Co-op play surface: WorldCampaign/WorldLoops are SOLO; the only multi-pet
  surface is a paid WagerEscrow tournament. A FREE co-op race venue does not
  exist yet (owner decision: where free co-op farming is played).

### W6 Trial bar v2 (2026-09-27, owner follow-up: v1 was one bud per arm)

test/FarmWorldSim.t.sol v2, #32 grind protocol, 5 buds per arm/budget x 40
rotating-seed Trials, registered geometry, shipped wc.train/wc.trial path
(meanX10 = harvests*10/8, higher is better):

| arm | budget | per-bud min | per-bud max | per-bud mean |
|---|---|---|---|---|
| BLIND | 0 | 0 x5 | 12, 8, 11, 7, 16 | 1-2 |
| MEMORIZER (one-lane field) | 800 | 18, 18, 25, 21, 25 | 50 | 34-37 |
| INTENDED | 200 | 23, 18, 25, 21, 17 | 43-50 | 35-40 |
| INTENDED | 400 | 13, 12, 22, 21, 23 | 38-50 | 26-40 |
| INTENDED | 800 | 23, 10, 25, 21, 17 | 40-50 | 29-40 |
| INTENDED | 1600 | 20, 18, 0*, 0*, 17 | 2*/18*/50 | 34-37 (*collapsed: 0, 4) |

- Window: blind worst attempt 16 (of 200) vs intended per-bud minima 10-25
  -> NO zero-overlap window on single-attempt extremes; v1's bar 15 is NOT
  grind-proof (a blind bud reached 16).
- Because Trials are free retries, the grind-proof requirement is that NO
  blind attempt passes; intended buds (means 26-40) pass most attempts.
  RECOMMENDED + REGISTERED: bar 20 (blind max 16 + 4 margin).
- The one-lane MEMORIZER is NOT discriminated (passes like intended): the
  outer-lanes Trial measures the tend/come-back shuttle, not two-lane
  coverage. If the owner wants the Trial to certify coverage, it needs a
  geometry where one lane cannot reach the bar (e.g. 3 plots per lane with
  the bar above one lane's ceiling) — a new measurement.
- Overtraining: 2/5 buds collapsed at 1600 races (they fail — correct).

## W6 rebuilt on the W1 flow convention (2026-10-03, lane w5w6-flow)

Full protocol, pre-registration and results: research/campaign-trials.md
§22 / §23. Owner ruling: build on each world; pets must keep W1.

- **Content.** The field is gone from the campaign. One rung, the FlowTracks
  FFIELD lesson: a lead-in, a W1 junction, maybe a jog, a down run with two
  1-cell plot POCKETS east of it. The Trial is pooled (16 FTRIAL draws: a
  lead-in, a W1 junction, a pocket run, a jog, a pocket run), >= 2 harvests
  in 6 of 8. Probes: the shared gate on an 8-draw fresh FFIELD pool, >= 2
  harvests per race. ripenTicks
  1, harvestReward 60, 44 ticks; team scoring with individual credit
  (unchanged). Sources W1 only; rehearsal 1 in 8, retain 8 W1 draws.
- **Two problems found and how they were handled.**
  1. The EVENT_COUNT idle tail: a farm race never finished, so buds learned
     to bump at the anchor. New engine rule **HARVEST WORK DONE** (rules v1,
     in place): a car that harvests the field's last plot is done, like
     CARRY WORK DONE.
     **Declared (2026-10-04, campaign-trials §24.6): multi-car races.** The
     field is shared, so in a co-op or PvP farm race only the car that
     harvests the LAST plot is marked done and earns the finish bonus; its
     partners keep running to maxTicks although no plot is left to score
     (wasted ticks / gas; asymmetric bonus under team scoring). This is a
     rules v1 change for every multi-car EVENT_COUNT farm race, not just the
     solo W6 campaign races. Pinned by FarmWorld.t.sol
     `test_harvest_work_done_shared_field_only_the_harvester`. Ending the race
     for every car when the shared field empties is the obvious alternative;
     not built (an owner call: it changes multi-car race outcomes again).
  2. Anti-flow aliasing: a harvest needs a revisit. Pockets entered against
     the flow, or exited onto an east corridor, show observations that W1
     maps to a different move. 1-cell EAST pockets beside down runs avoid
     it; every other pocket geometry measured was worse (§22.4).
- **Held-out (seeds 700-739).** Certification 55 / 65 / 15% per line (K1
  FAIL; balanced 6/39). W1 kept: KEEP 55 / 87 / 33%, every fresh W1 family
  50 / 85 / 17% (K2 FAIL; was 2% before). Fresh Trial-family draws: median
  15-16 of 16. Controls: 0 certify (four field drillers graduate the rung
  and retain(W1) stops them).
- **Trade-off (owner flag).** The old field certified 100% and kept W1 in
  2% of buds. The flow field keeps W1 in ~63% but certifies ~45%.
- **Dailies.** Family 6 draws the FTRIAL family (44 ticks). The W6 daily
  ghost must be re-picked (owner flag).
