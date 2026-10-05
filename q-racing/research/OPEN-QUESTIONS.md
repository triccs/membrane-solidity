# Open Questions — owner decisions stashed (2026-09-05 overnight run)

RULINGS RECEIVED 2026-09-05 (morning): #1 campaign order = ALL movement
worlds first, JUMPING 3rd, SHOOTING 4th, mixed-skill worlds LAST
(sequential solo training confirmed). #3 genesis = OWNER-MINTED, THREE
starters Pokemon-style (3 distinct certified lines = 3 styles). #5
fees: initial mint 3 CDT, budding 1 CDT. #13 hurdles KEEP blocking
shots — hiding behind hurdles is intended (hurdle = cover; seeds
deathmatch design). #14 jump-required venues: capability-flag, derived
from CERTIFICATION (W-jump-certified = proven jumper; kind<3 = provably
cannot jump). #2/#4/#12 = explanations owed, see conversation.

RULINGS RECEIVED 2026-10-03 (Arena + co-op): W7 ARENA = BOTH a certifiable
campaign world (combat: shoot cars, dodge, cover; guards certify here) AND a
deathmatch format for brackets/community worlds. Format = dynamic team sizes
(1v1, 2v2, 3v3, 4v4): build 1v1 FIRST and use it to answer the basic
deathmatch questions (HP, TTK, cover, dodge, tie-break), then the team sizes.
CO-OP FARMING = BOTH PvE (team vs harvest target) and PvP (team vs team);
PvP needs a way to DENY harvesting (otherwise "fastest to harvest a plot" is
the same skill test as PvE). Co-op teams = OPEN LOBBY, FREE: anyone joins with
a certified farmer; rewards from a creator/anyone-funded pot, no BYTES minting.
Pending owner confirmation: retire the older Trial-track ghost wager
(WorldLoops.challengeWorldGhost: stake up to 500, not under the daily-wager
caps) so the capped daily ghost wager is the only one.

RULINGS RECEIVED 2026-10-03 (ghost wagers; research/wager-house-edge.md):
BOTH wagers stay, on ONE model: stake 1..dailyReward burned at commit,
future-blockhash seed, ONE attempt per wallet per world per day, no retries
(the trial-track decay is gone); double-or-nothing (a win mints 2x stake: a
max-stake win = 2x the daily, not 3x; a loss mints nothing); NO per-world
double budget (uncapped); prove the house wins by simulation. BUILT. Open
from the simulation: (a) an aged-out target now FORFEITS instead of
re-arming (a re-arm was a free reroll; confirm); (b) the house wins against
rational certified bettors on every world, but LOSES to bettors who
pre-simulate the public day's matchup and to best-bud populations
(measured); hide the race track until settle? (c) the trial-track wager's
fixed track gives static per-bud odds (one W1 bud wins 94%): retire it after
all, or a much stronger ghost? (d) re-pick the W3 / W6 ghosts (thin margins).

RULINGS RECEIVED 2026-10-04 (research/wager-house-edge.md §7,
research/inverted-ghost.md §13): (b) RETIRED: the trial-track wager is gone
(challengeWorldGhost / settleWorldGhost / registerWorldGhost + state); the
daily ghost wager is the only ghost wager. Open (b) above -> YES: the daily
wager's race TRACK is drawn at settle (a fresh draw of the world's daily
family keyed by keccak(blockhash(target), player, world, day)); commit ->
seed block cut to + 1 (the builder-grind residual is independent of the
delay: flagged in §7.1). (a) stands as built (forfeit). The probe gate is
MANDATORY on IG entries and armed atomically in the registration tx (the
separate armCurriculum tx could be front-run into a permanently ungated
entry); plain community worlds keep it opt-in, also armed at registration.
OPEN (owner), from the settle-drawn re-run (wager-house-edge.md §7.2): A1
passes on every world, but A5 FAILS on W4 held-out — one certified bud
(1% of buds) wins 50.2% on drawn tracks, so a bettor holding it breaks even
(-0.004 x stake per wager). Re-pick a stronger W4 daily ghost (a new
pre-registered study) or accept? W1's P4h passes by 0.2 points (49.8%).

RULINGS RECEIVED 2026-09-27: #3 genesis = the contract instantiator
(owner) registers the three starter LINES; the lines are unowned brains,
not pets — players mint their own bud of a line (Genesis.sol as built).
Remaining work = wire Genesis pets into PocketGP + WorldCampaign. #4 M5
flash-card = build it as its own quality-gated rung type (no decision
needed). #5 Trials FREE FOREVER; world stake = NO cost beyond the 1 CDT
bud fee. #7 8-pet paid races = BYTES entry, pooled prize to places
(8 -> top 3) via WagerEscrow tournaments; free modes stay free. #8 8-pet
GO, #10 co-op farming GO, #9 deathmatch GO pending the two semantics
questions (duel preemption, target choice). #11 inverted Ghost: explained,
awaiting go. OPEN: the 3% wager rake itself is being re-examined (owner
questions its necessity) — rakeBps is owner-settable to 0 with no code
change; protocol-share destination (BYTES vs RevenueDistributor) moot if 0.

Everything that needs YOUR input, collected from all memos so the
overnight run could proceed without it. Ordered roughly by how soon
each blocks something.

## Blocking-ish (next build steps touch these)

1. **W3/W4 campaign order**: jump was predicted the gentler intro but
   measured HARDER to seed (relocating-verb credit; bug hunt + R0 rung
   work in progress). Once both arising numbers are final: does W3
   (shooting) stay third, or swap? (w4-jumping-world.md)
2. **Trial bars for W3/W4**: I will draft bars from overnight
   calibration data (the #21/#32 protocol) but the FINAL bar is a
   feel/difficulty call — review the drafted numbers.
3. **Genesis ceremony contract**: who mints starters and runs the
   clone-of-certified-stock op at scale (PocketGP hook vs a new
   Genesis contract)? Product decision. (campaign-launch-runbook.md)
4. **M5 flash-card product mechanics**: the concept rung needs its own
   quality-gated stage in the product layer (finding #26) — where does
   it live (WorldCampaign rung type? PocketGP tier?)?

## Economy (recorded rulings need parameterization)

5. Mint fee SIZE for budding; staking cost (if any); whether Trials
   stay free forever or only pre-certification.
6. Permissionless-world royalties: decide at open-environment ship.
7. 8-pet venue entry fees/purses for GOOWEAVE/BOOSTGLIDE/PAIRMERGE
   (PAIRMERGE needs venue maxTicks=60).

## Modes (groundwork done, go/no-go is yours)

8. 8-pet races go-live (venues authored + measured, finding #31).
9. Deathmatch: shooting CARS — duel-preemption semantics, and whether
   cone auto-aim needs target-choice columns there (the upgrade path).
10. Co-op farming (mutable extension tiles, team scoring).
11. Inverted-Ghost mode build (post a boss, compete on curriculum
    design) — the endgame meta, fully designed, unbuilt.

## Research forks (not blocking, high value)

12. Same-verb dual mastery (#33b): broad youth specializes ("major
    selection" — you liked it); if you ever want true dual-certified
    same-verb brains, the untried levers are seed-count hunts, bigger
    budgets, HID width.
13. Whether hurdle rows should also block the fire cone (current: they
    do — each verb owns its tile; flip one condition if you want shots
    passing over hurdles).
14. H3 jump-required venues: capability-gate flag vs letting
    movement-only pets DNF economically.

## Standing observations (no decision needed, worth knowing)

- The wander law has now bitten three times (probe cadence must be
  40-80). It is the tutor's product surface.
- Preservation via legality masking is BYTE-EXACT (keccak-proven) —
  the marketing claim "your pet never forgets how to drive" is
  literally true.
- The essence crystallizing across findings #17-#35: TD is a chisel
  that can only hold one shape at a time; the game's depth comes from
  WHERE we let it carve (youth arcs, verb columns) and where we
  freeze. Curriculum structure, not substrate, decides nearly
  everything a player feels.
