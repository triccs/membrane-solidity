# Design vs implementation audit (2026-10-02, read-only)

Scope: research/*.md, docs/BREEDING-DESIGN.md, docs/ONBOARDING-FLOW.md,
docs/MAINNET_DEPLOY_RUNBOOK.md and README.md, checked against src/, script/,
ui/ and demo/ at HEAD (54eb3dc2) plus the 2026-10-01 CurriculumLib gate.
Status values: IMPLEMENTED, PARTIAL, NOT IMPLEMENTED, SUPERSEDED (with the
superseding ruling cited). Impact values: blocker, major, minor.

Doc line numbers are each file's own lines.

Updated 2026-10-03 (audit-fixes lane, branch lane/audit-fixes): items 1, 7,
9 (registration only) and 15 and their table rows are marked with what was
fixed and the evidence; the rest of the audit is unchanged. Updated 2026-10-04
(integration of lanes verb-learning, w5w6-flow, audit-fixes): item 2 and its
rows marked RESOLVED by the W5 / W6 EVENT_COUNT gates and pooled Trials. Lane record:
research/DEV-NOTES.md "2026-10-03 — audit fixes"; breeding study:
research/nn-breeding.md.

## Summary: the most important gaps

1. ~~**WagerEscrow lets anyone field any carId.**~~ **RESOLVED 2026-10-03** (audit-fixes lane): `src/FieldGate.sol` (no owner, immutable sources) resolves what `propose` / `accept` / `enterTournament` field against `msg.sender`: the caller's OWN PetNFT pet that is HEALTHY (`healthOfToken == 3`, so RETIRED studs, unrated and dud pets are refused), or the caller's own WorldCampaign / CommunityCampaign bud named by (world, slot). Founder lines, GhostPack bosses, daily / IG ghosts, scripted cars, frozen clones and every other wallet's pet or bud are refused (`NotYours` / `NotRaceReady` / `NoBud` / `BadRef`). The proposer now freezes at propose (a later retire / rebirth cannot reach the pot). Scouted fielding (70/30) stays a Wagers / Tournament feature: the escrow has no split, so it is owner-only. Evidence: test/WagerEscrowFielding.t.sol on the real stack with NN Genesis starters and NN buds, the same file run against the pre-fix code: all 8 exploit tests FAIL there ("next call did not revert as expected", 0/11 pass) and 11/11 PASS on the fix. Selectors unchanged; WagerEscrow takes the gate as a constructor argument (deployed after CommunityCampaign) and resolves + freezes in one `_freeze` (runtime 24,089 B, 487 B headroom; FieldGate 1,609 B). UI / demo mirror: ui/campaign.js field refs + a bot helper that onboards its own Genesis bud; demo/net-campaign.js FieldGate mirror (test/demo-fielding.js).
2. ~~**The EVENT_COUNT worlds (W5 Delivery, W6 Farm) have no probe gate.**~~ **RESOLVED** (2026-10-02 / 2026-10-03, research/campaign-trials.md §18-§19 and §23-§24; marked at the 2026-10-04 integration): `setCurriculum` takes EVENT_COUNT worlds (`probeMultBps` = the per-race minimum event count) and `setTrialPool` takes them too (`multBps` = the per-race minimum; WorldCampaign 24,125 B). W5 is gated on the FlowTracks DSLOW + DLANE lessons (>= 1 delivery per probe race, a 16-draw pooled DTRIAL Trial, >= 1 delivery in 6 of 8) and W6 on the FFIELD lesson (>= 2 harvests, a 16-draw pooled FTRIAL Trial, 6 of 8); both arm W1 lineage retention (1 in 8, 8 retain draws, sources W1). Rung locks, rehearsal, review and the alpha drop now apply. Measured held-out: W5 certifies 97.5 / 100 / 95% per line, W6 55 / 65 / 15% (owner flag, campaign-trials.md §24.5). Tests: test/WorldCampaignGate.t.sol, test/FarmWorld.t.sol, test/RegisterWorlds.t.sol. Original finding: `setCurriculum` and `setTrialPool` revert on EVENT_COUNT (WorldCampaign.sol:317, :345), and both worlds are registered ungated (WorldBuilder.sol:957, ContentBuilder.sol:321). So on these worlds there are no rung locks, no rehearsal, no review and no halved alpha. Overtraining collapse was measured there: 2 of 5 W6 buds collapsed at 1,600 races (coop-farming.md:166-168). **major**
3. **The M5 MirrorChapter trains W1 buds outside the gate.** It runs the 90 to 15 eps arc, the full NN alpha 6,250, no rehearsal, and ignores rung locks (MirrorChapter.sol:176-229). Its deck and bar were measured on the retired ladder content (ContentBuilder.sol:48; DEV-NOTES.md:308-319). Passing it gates nothing, and the promised payoff realm was never built (DEV-NOTES.md:170-176). The result is an anti-forgetting bypass on the gated W1 plus a decorative chapter. **major**
4. **WorldCampaign.train has no on-chain stop rule.** A rung only locks after the player runs a probe. Nothing caps the races since the last probe, and nothing auto-probes. The design says "the tutor never parks a converged pet in training" (movement-curriculum.md:76-77) and "NN training MUST ship with probe-and-freeze, never an open training tap" (neural-brain-v1.md:220-223). PocketGP's trainBatch does this (PocketGP.sol:556-583); the campaign relies only on UI guidance (ui/campaign.js:961). **major**
5. **`resumeTraining` exposes the DANGEROUS lever.** training-levers.md:27 and :37 say post-graduation training is "hard-blocked, never player-exposed", but `PocketGP.resumeTraining` un-freezes any pet, including Genesis starters that are born graduated (PocketGP.sol:598-601, 466-476). `budFromPet` copies the pet's CURRENT brain (WorldCampaign.sol:400-406), so a retrained starter poisons every later W1 root. The UI has no button for it, but the function is callable on chain. **major**
6. **The training "lever board" is mostly not player-facing.** The mutation dial (0-30) is the constant `MUTATE_PCT` = 15 (WorldCampaign.sol:65). The exploration schedule, senses and pool breadth are fixed (CampaignLib.sol:102-118). No teaching-style presets exist. The rung-speed meter and sibling-spread readouts are missing from the UI, and per-rung race counts are not tracked (Bud.races is lifetime only, WorldCampaign.sol:150-158). Of the levers, only rung order, probe timing, rebirth, Trial timing and which buds to keep exist. **major** (this was the owner's "training as experiment" direction)
7. ~~**Breeding is tabular-only.**~~ **RESOLVED 2026-10-03** (audit-fixes lane): the foal takes the parents' brain kind (`setBrainKind(foal, kind, seed)` then the unchanged `breedBrains(stud, dam, foal, seed, 15, 40)`); mixed kinds revert `KindMismatch` before any fee; the 2 USDC fee is unchanged. Measured (research/nn-breeding.md, pre-registered; held-out seeds 900-959, NN, all three lines): same-line foals certify W1 100 / 98.3 / 96.7%, cross-line foals 98.3 / 100 / 98.3%, both as good as starters (H1, H2 PASS); on chain the foal-rooted W1 path matches the twin line for line (§2 there). OWNER FLAG (H3 FAIL): a foal, like a starter, is no cheaper to raise through W1 than a random NN brain (median races 592 vs 472, intervals overlap). Tests: test/BreedingNN.t.sol (foal words pinned to the twin); UI: ui/app.js breed modal (mixed kinds blocked, NN note) + demo/net-local.js mirror.
8. **Onboarding covers only the legacy PocketGP loop.** The tour is hatch, feed, train on ROOKIE, league race, garage (ui/app.js:4819-4862). Under the ONE GAME ruling (DEV-NOTES.md:199-207) there are no tutorial steps or quests for Genesis starter, then W1 bud, then train and probe, then Trial, then branch (QUESTS at ui/app.js:5109). **major**
9. **Dailies are not launch-ready.** (PARTIAL 2026-10-03: registration fixed, calibration open)
   - ~~No script calls `registerDaily(world, reward)`.~~ **RESOLVED 2026-10-03**: `script/RegisterDailies.s.sol` (core `script/DailiesSetup.sol`) registers, for W1-W6, the family-draw daily mazes, the certified NN daily ghosts (script/data/daily-ghosts.json), `registerDaily` (default 40 BYTES = PocketGP.DAILY_REWARD, also the max stake of both wagers) and the trial-track wager ghost on the racing worlds W1-W4 (the configuration research/wager-house-edge.md measured). test/RegisterDailies.t.sol runs DeployStack + RegisterWorlds' content + RegisterStarters + RegisterDailies, then a player mints a Genesis starter, raises its W1 bud through the gated curriculum to certification, claims the solo daily (paid 40) and settles both ghost wagers.
   - The reward size is uncalibrated (campaign-launch-runbook.md:416).
   - ~~The W4 crate daily is not skill-selective (dailies-difficulty.md §5.4).~~ **RESOLVED for the SOLO daily** (the W4 v2 crate family, 2026-10-02; measured held-out 2026-10-04, dailies-difficulty.md §7.9: certified 99.1%, untrained 11.7%, off-world 12.3%). **OPEN for the W4 ghost race**: crates are shared race state, so an untrained bud wins 9.9% (off-world 11.1%) by following the ghost through the crate rows it shot (84% of those wins are on days it cannot finish alone); no ghost choice fixes it — per-car crates in head-to-head races would (engine rule, owner call).
   - ~~Solo dailies that pay for showing up~~ **RESOLVED 2026-10-04** (dailies-difficulty.md §7, lane ghosts-dailies): untrained W1 branch-ins finished the W2 speed daily 62-81% and delivered on the W5 daily 38-73%. `WorldLoops.setDailyTarget` adds a per-world SOLO SKILL TARGET (racing: finish within a multiple of the day's optimal time, CommunityLoops' creator option for campaign worlds; EVENT_COUNT: an event minimum), and the W2 / W5 daily families were rebuilt (FlowTracks SDAILY / DMIX2). Held-out, every world: certified 93-100% solo, untrained <= 12.1%, off-world <= 12.3%, blind 0. All six daily ghosts re-picked from every certified calibration bud; W1 / W2 / W6 pass the 20-40% band with untrained <= 5%; W3 is at 42.6% (no certified W3 bud is harder), W4 above (shared crates), W5 untrained 5.2%.
   - Nothing escalates over time, despite the owner direction "dailies escalate" (movement-curriculum.md:3-4, :65-69). WorldFamilyGen draws are per (world, day) with no escalation.

   **major**
10. **Co-op farming has no co-op play surface.** W6 exists only as a solo campaign world. There is no free multi-pet venue (coop-farming.md:139-140; factions.md H7). `WagerEscrow.Content` has no carry or tile-class fields, so brackets cannot race W5 or W6 (DEV-NOTES.md:492-494; WagerEscrow.sol:179-196). **major**
11. **Deathmatch is ruled "go-live is content registration only" (deathmatch.md:494-500), but nothing is registered.** The engine and ModeSpec support ELIMINATION (QRulesV1.sol:1296, WorldRegistry.sol:17). No ELIMINATION world, venue or "W7 Arena" is registered, and D-W3 is still open. **major**
12. **Skill stacking is unbuilt.** The ruling "W3 pets should carry W1+W2" (p3-staging.md:56-73) needs a broad-youth W1+W2 dual-Trial arc, which does not exist. W2 erases W1 driving (campaign-trials.md §6, flag 2), yet `budFromBud` accepts any certified source (WorldCampaign.sol:411-420) and the UI does not warn. A W2-sourced W3/W4 bud costs 1 USDC and cannot certify. **major**
13. **The Trial is not gated on graduation** (campaign-trials.md:151, flag 3). A player may skip the curriculum entirely. This is an open owner call, but it directly affects whether "rung graduation is probe-gated" means anything for certification. **major** (decision needed)
14. ~~**Community and IG worlds have no probe-gate option.**~~ **RESOLVED 2026-10-03** (owner ruling B, research/inverted-ghost.md §12): `CommunityCampaign.armCurriculum` gives community and IG-entry worlds the campaign gate (probes on fresh FAMILY draws via `src/FamilyTracks.sol`, or held-out seeds on a fixed Workshop rung; lock, in-order rungs, the stop rule, rehearsal, alpha drop, Trial lock), set once by the creator before any training. Measured on Genesis NN starters (held-out): gated 99.4% certify / 95.6% keep every lesson vs 6.7% for the same race budget ungated.
15. ~~**The mainnet runbook has drifted.**~~ **RESOLVED 2026-10-03**: docs/MAINNET_DEPLOY_RUNBOOK.md and research/campaign-launch-runbook.md re-written from an EIP-170 anvil rehearsal of DeployMainnet + RegisterWorlds + RegisterStarters + RegisterDailies (deploy order incl. the linked libraries and FieldGate, USDC fees, brain import via setNNBrainWeights, post-deploy checks). The drift was:
    - Its post-deploy list omits RegisterGhosts.s.sol, the WORLD_LOOPS daily-maze step and the reward registration (MAINNET_DEPLOY_RUNBOOK.md:329-342).
    - It claims "no brain import" (:261-270), but `setNNBrainWeights` exists (BrainStore.sol:585).
    - Its DEX note assumes CDT fees, which are now USDC (:297-305).

    **major** (ops)

Note on the owner's example: the 2026-10-01 CurriculumLib fix covers W1-W4 only. Items 2-4 and 14 are where "rung graduation is probe-gated / never overtrain" is still not enforced.

---

## Campaign / curriculum

| Item | Source | Status | Evidence | Impact | Next step |
|---|---|---|---|---|---|
| Rung graduation probe-gated; graduated rungs locked; prerequisites | movement-curriculum.md:63-64, :67-69; training-levers.md:40-41; campaign-trials.md:11-13 (ruling 2026-09-30 #1) | IMPLEMENTED (W1-W4) | WorldCampaign.sol:482-487 (RungGraduated/RungLocked), probe :528-571, WorldBuilder.sol:761/794/843 | — | — |
| Anti-forgetting set: review in the probe, rehearsal 1 in 4, alpha halved after first graduation | campaign-trials.md §4.2-4.3 | IMPLEMENTED (W1-W4) | WorldCampaign.sol:500-525, :544-546 | — | — |
| The same gate on EVENT_COUNT worlds (W5/W6) | movement-curriculum.md:124-132 (anti-brick, all worlds); coop-farming.md:166-168 (collapse measured) | IMPLEMENTED (2026-10-03; item 2) | WorldCampaign.setCurriculum / setTrialPool on EVENT_COUNT; WorldBuilder._buildW5; ContentBuilder.buildFarm | — | — |
| On-chain stop rule ("tutor never parks a converged pet"; probe-and-freeze must ship with NN training) | movement-curriculum.md:76-77; neural-brain-v1.md:220-223 | PARTIAL: manual probe only | WorldCampaign.train has no probe or cap; UI nudge at ui/campaign.js:961 | major | Cap races per rung since the last failed probe (e.g. 32-64), or a combined train-then-probe call |
| M5 flash-card chapter as a quality-gated rung (ruling #4, 2026-09-27) | OPEN-QUESTIONS.md:9-10; DEV-NOTES.md:308-319 | PARTIAL | MirrorChapter.sol:176-229 trains outside the gate (eps 90 to 15, alpha 6,250, no lock or rehearsal); nothing reads chapterPassed; deck measured on the old 1J ladder (ContentBuilder.sol:48) while W1 is now FlowTracks | major | Re-measure M5 on flow content; respect rung locks and halve alpha, or block the chapter on graduated buds; decide what passing unlocks |
| Trial gated on graduation | campaign-trials.md:151, :312-313 (flag 3) | NOT IMPLEMENTED (deliberate, open) | WorldCampaign.trial :613-656 has no graduated check | major (decision) | Owner ruling; if gated: `require(graduated == all)` for gated worlds |
| Ghost/Trial attemptable early ("am I a prodigy yet?") | movement-curriculum.md:70-72 | IMPLEMENTED (any time, broader than "from M3") | WorldCampaign.trial | — | — |
| Dailies escalate within the family as the rung ages | movement-curriculum.md:3-4, :65-69 | NOT IMPLEMENTED | WorldFamilyGen.sol:10 (fresh draw per world/day, flat); WorldDailyMaze has no age term | minor | Day-indexed parameter ramp in WorldFamilyGen (junction count, strides) |
| Pooled Trial, tile guard, Trial never a rung | campaign-trials.md §4.4; runbook :128 | IMPLEMENTED | CurriculumLib.requireUnseen/packPool; WorldCampaign.sol:341-353 | — | — |
| W3/W4 promotion to kind 3 with head-only masks (ruling #4, 2026-09-30) | campaign-trials.md §6 | IMPLEMENTED (W3 fixed in the learner 2026-09-30) | WorldCampaign.sol:360-367, :447; QBrainLib._senseRowsOnly | — | — |
| W2 single-rung memorizer hole | inverted-ghost.md:592-593 (§7 #11); campaign-trials.md:305-308 | PARTIAL (~15% inherent to the family) | — | minor | Content research (rings with locally visible line choice) |
| Campaign graph W1 to {W2, W3, W4}; W2 erases W1 | campaign-trials.md:214-226, :309-311 | PARTIAL | budFromBud accepts any certified source (WorldCampaign.sol:411-420); no UI warning (no match in ui/campaign.js) | major | Per-world allowed-source mask, or at least a UI warning on W2 sources |
| Skill stacking (W3 pets carry W1+W2; broad-youth dual-Trial path) | p3-staging.md:56-73 (ruling 2026-09-04) | NOT IMPLEMENTED (new-verb stacking via promotion IS implemented) | No combined W1+W2 world registered | major | Measure and register a broad-youth W1+W2 world, or re-rule given the measured incompatibility (campaign-trials.md:216-220) |
| Campaign order: movement worlds, then jump 3rd, then shoot 4th, then mixed-skill gauntlet last; long-haul bonus worlds | DEV-NOTES.md:187-191, :244-246; OPEN-QUESTIONS.md:3-5 | PARTIAL | W1-W6 registered; no gauntlet or long-haul worlds; order not enforced on chain | minor | Register the bonus and gauntlet content when designed |
| Trial-bar philosophy: strict edge of the measured gap | DEV-NOTES.md:164-169 | IMPLEMENTED | W1 pooled 7/8 at 1.3x; W5 / W6 pooled EVENT_COUNT Trials (>= 1 delivery / >= 2 harvests in 6 of 8, 2026-10-03) | — | — |
| W6 Trial certifies coverage (one-lane memorizer passes) | coop-farming.md:159-163 | SUPERSEDED (2026-10-03: the 16-draw pooled FTRIAL Trial of fresh flow fields; a field driller graduates the rung but retain(W1) stops it, campaign-trials.md §24.2) | ContentBuilder.buildFarm | minor | — |
| Jump-required venues gated by certification capability flag (ruling #14) | OPEN-QUESTIONS.md:13-15; DEV-NOTES.md:222-226 | NOT IMPLEMENTED | No capability check in src | minor (no such venue yet) | Add with the first jump venue |

## Brains / learning

| Item | Source | Status | Evidence | Impact | Next step |
|---|---|---|---|---|---|
| Certified buds never train (plasticity law) | runbook:127; evolution-tree.md:24-30 | IMPLEMENTED | WorldCampaign.sol:479; MirrorChapter.sol:187; CommunityCampaign.sol:375/404/440 | — | — |
| Post-graduation training "DANGEROUS, hard-blocked, never player-exposed" | training-levers.md:27, :36-38 | PARTIAL (conflicts with the 2026-09-03 resumeTraining opt-out) | PocketGP.sol:598-601; Genesis starters born graduated :476; budFromPet copies the current brain | major | Make Genesis starters non-resumable, or snapshot the starter brain for budFromPet; reconcile the two docs |
| Player levers: mutation dial 0-30, exploration arc, senses, pool breadth, gate strictness | training-levers.md:14-27 | NOT IMPLEMENTED (fixed constants) | WorldCampaign.sol:65 (MUTATE_PCT 15); CampaignLib.sol:102-118 | major | Expose mutatePct (0..30, measured safe) on budFromPet/budFromBud first; presets later |
| Alpha lever / alpha-selling tutors | training-levers.md:16 | SUPERSEDED by the 2026-09-03 ruling (neural-brain-v1.md:226-246): no alpha knob; tutor sells probe cadence | PocketGP.sol:54-67 | — | Update training-levers.md row |
| Teaching-style presets | training-levers.md:47-49 | NOT IMPLEMENTED (open) | — | minor | Owner decision |
| Inheritance: buds 100% + mut 15; bred 40% row drop; duel brains inherited and dropped (rulings 2026-09-28/29) | BREEDING-DESIGN.md:25-45; evolution-tree.md:14-17 | IMPLEMENTED | WorldCampaign.sol:440; BrainStore._inheritDuel | — | — |
| Bred pets on the cooled schedule | BREEDING-DESIGN.md:47-52 | IMPLEMENTED (PocketGP) | PocketGP.sol:533-545 | — | Campaign buds deliberately restart at eps 90 (measured OK, finding #19/#20) |
| Evolution flows through Ghosts (branch only from certified nodes) | evolution-tree.md:41-48; neural-brain-v1.md:522-523 | IMPLEMENTED | WorldCampaign.sol:418 SourceNotCertified | — | — |
| Root W1 only from certified stock ("starter pets MUST be certified stock") | DEV-NOTES.md:252-254 | PARTIAL | budFromPet accepts any PetNFT, including blank hatched tabular pets (PocketGP.sol:423-432) | minor | Accept as the W1 entry design, or restrict rooting to Genesis or graduated pets |
| Permissionless rules, learners, kinds (rulings 2026-09-27/28) | rules-modules.md:3-7, §4b | IMPLEMENTED | QRaceEngine.registerRules :736; BrainStore.sol:215-251 | — | Runbook still says "owner-registered" (campaign-launch-runbook.md:84-86): fix the doc |
| Economy sense (Tier D stake bucket) | economy-inputs-design.md:61-65 | SUPERSEDED / DEFERRED (ruling 2026-09-03) | — | — | — |
| Reserved tile classes all launch-enabled (ruling 2026-09-06 step-4 #1) | l2-rules-as-data.md:568-576 | PARTIAL by design: PICKUP/BELT built; BOULDER/CONDUCTIVE/FLAMMABLE/BURNING/DIGGABLE/HAZARD play as inert road | TileTable.sol:71-78, :128, :180 | minor | Build behavior rows as content demands (HAZARD first) |
| Verbs: RAM, CARRY, DRAFT (ruling "adopt all viable", 2026-09-06) | verb-frontier.md:133-140 | IMPLEMENTED; BLOCK/dodge benched; MINE/BURROW/SWAP gated | QRulesV1 ram/carry/draft flags | — | — |
| Distance-ray senses (P1 platformer) | platformer-direction.md:24-30 | NOT IMPLEMENTED | — | minor | Optional |

## Economy

| Item | Source | Status | Evidence | Impact | Next step |
|---|---|---|---|---|---|
| Fees: hatch 3, starter 3, bud 1, breed 2 USDC to the Treasury; Trials free forever; no stake cost (rulings 2026-09-05/27) | DEV-NOTES.md:284-285, :320-328; OPEN-QUESTIONS.md:21-22 | IMPLEMENTED | WorldCampaign.sol:82, :427; Genesis; Breeding; PocketGP | — | — |
| "Budding unlimited, SAVING is the scarce act" (~1.6M gas elective save) | evolution-tree.md:31-36; neural-brain-v1.md:548-549 | SUPERSEDED by "mint fee on ALL pet generation" (DEV-NOTES.md:292-298) and USDC fees: every bud is saved and costs 1 USDC; no unsaved-bud phase | WorldCampaign._bud | minor | UI copy "budding is unlimited" (ui/campaign.js:738) is now inaccurate |
| 9 saved slots per world, delete-and-rebirth (ruling 2026-09-04) | evolution-tree.md:8-9, :31-33 | IMPLEMENTED | WorldCampaign.sol:69, :422-470 | — | — |
| Retire-to-breed; retirees inert: no payouts, frozen brain, barred from wagers/tournaments (ruling 2026-08-30) | BREEDING-DESIGN.md:17-24, :86-108 | IMPLEMENTED (2026-10-03) | PocketGP/Wagers/Tournament and now WagerEscrow via src/FieldGate.sol (HEALTHY gate; RETIRED grades 4) | — | test/WagerEscrowFielding.t.sol `test_exploit_retired_stud_refused` |
| Scouting consent / 70/30 fielding | BREEDING-DESIGN.md:65-66; README Betting | IMPLEMENTED (2026-10-03): Wagers/Tournament keep scouting; WagerEscrow is owner-only (no split to pay an owner) | src/FieldGate.sol; Tournament.sol:171-173 | minor | Owner call: add a 70/30 escrow split if scouted escrow pots are wanted |
| Stud market + progeny badge | BREEDING-DESIGN.md:12-16, :109-114 | IMPLEMENTED (tabular + NN, 2026-10-03) | Breeding.breed: foal = parents' kind, KindMismatch otherwise; NN movement crossover is unit-granular (inheritPct shapes duel rows only) | minor | research/nn-breeding.md H3 flag: foals are no cheaper to raise than random brains |
| Genesis: three owner-registered starter lines, players mint buds (rulings 2026-09-05/27) | OPEN-QUESTIONS.md:3-5, :17-20 | IMPLEMENTED | Genesis.sol; RegisterStarters.s.sol | — | — |
| Genesis/epoch supply cap | BREEDING-DESIGN.md:119-121; photo-finish-live.md:149 (#8) | NOT IMPLEMENTED (recommendation) | Genesis.sol:125-127 (no cap) | minor | Owner decision |
| Daily ghost wager with caps (rulings 2026-09-29) | DEV-NOTES.md:738-826 | SUPERSEDED 2026-10-03 (double-or-nothing, uncapped, forfeit on aged-out) | WorldLoops commitDailyWager/settleDailyWager; research/wager-house-edge.md | — | — |
| Daily rewards registered and calibrated | campaign-launch-runbook.md:45-55, :416 | PARTIAL (2026-10-03): registered by script/RegisterDailies.s.sol (default 40 BYTES per world, env DAILY_REWARDS), NOT calibrated | script/DailiesSetup.sol; test/RegisterDailies.t.sol | minor | Owner: set per-world rewards against a BYTES budget (every solo daily is skill-selective since 2026-10-04, dailies-difficulty.md §7.9: untrained <= 12%) |
| Two wagers per world (trial-track + daily) | DEV-NOTES.md:780-782 | RETIRED 2026-10-04 (owner ruling b): the trial-track wager (challengeWorldGhost / settleWorldGhost / registerWorldGhost + state) is removed; the daily ghost wager, its track DRAWN AT SETTLE (ruling a), is the only ghost wager | WorldLoops commitDailyWager / settleDailyWager; research/wager-house-edge.md §7 | — | — |
| Wager rake 3% to creators only (ruling 2026-09-27) | l2-rules-as-data.md:598-605 | IMPLEMENTED; 3% "under re-examination" | WagerEscrow._payRake | minor | Ruling on rakeBps |
| Treasury: USDC into a set-once Transmuter sink; Monday pot | DEV-NOTES.md:320-328 | IMPLEMENTED; sink unset until the Transmuter is live | Treasury.sol | — | — |
| Anti-sybil: any faucet on community worlds brings its own sybil gate | DEV-NOTES.md:371-372 | IMPLEMENTED (community never mints; campaign faucets priced by the 1-4 USDC fees) | CommunityLoops; Treasury.sol:46 | minor | Check dailyReward x days against bud cost when setting rewards |
| PFL "steals": decaying stimmies, parimutuel rake waiver, own-entrant bet detector | photo-finish-live.md:146-153 | NOT IMPLEMENTED (recommendations) | Wagers.sol (no waiver) | minor | Optional |
| Permissionless-world royalties | DEV-NOTES.md:287-291 | SUPERSEDED by "no world fees, wager rake" (l2-rules-as-data.md:577-581) | — | — | — |
| IG pots: no fee cap, no deadline, scored-attempt cap removed (rulings 2026-09-27/28) | inverted-ghost.md:20-24, :568-575 | IMPLEMENTED | InvertedGhost.sol | minor | inverted-ghost.md:560 still says "first 3 attempts SCORE": stale |

## Modes

| Item | Source | Status | Evidence | Impact | Next step |
|---|---|---|---|---|---|
| ONE GAME: each world = curriculum + daily + wagerable ghost + Trial | DEV-NOTES.md:199-207 | IMPLEMENTED | WorldLoops | — | — |
| 8-pet races (rulings #7/#8) | OPEN-QUESTIONS.md:23-25; evolution-tree.md:74-75 | SUPERSEDED for paid play by 1v1 brackets (campaign-launch-runbook.md:440-447, 2026-09-28); venue presets registered | WagerEscrow brackets; ContentBuilder.buildVenues | minor | No free 8-pet venue; decide if one is wanted |
| Tournament payouts by field size | l2-rules-as-data.md:851-855 | IMPLEMENTED | WagerEscrow._paidPlaces | — | — |
| Deathmatch GO, go-live = content registration (ruling 2026-09-06) | deathmatch.md:494-500; OPEN-QUESTIONS.md:25-26 | PARTIAL: engine + ModeSpec + escrow dmHp; no world or venue registered | QRulesV1.sol:1296; WorldRegistry.sol:17; nothing in script/ | major | Register an ELIMINATION world/venue (box 5-7, hp 40-64, fairness on, dodge off); decide D-W3 (W7 Arena) |
| Co-op farming (ruling #10): team with most crops wins | evolution-tree.md:76-78; coop-farming.md:114-140 | PARTIAL: W6 solo world only | No free co-op venue; WagerEscrow.Content lacks carry/tile classes (WagerEscrow.sol:179-196; DEV-NOTES.md:492-494) | major | Add carry/tileClasses to Content, or build factions.md H7 FactionVenue / a free co-op venue |
| Inverted Ghost endgame (TIME_BAR / BRAIN / SCRIPTED, pot, both leaderboards) | evolution-tree.md:66-73; inverted-ghost.md | IMPLEMENTED | InvertedGhost.sol, CommunityCampaign.sol, ui/campaign.js IG view | — | Near-copy trial detection v2 (generator-drawn trial) not built (inverted-ghost.md:555) — minor |
| Community dailies v2 + challenge dailies (rulings 2026-09-28/29) | inverted-ghost.md §9 | IMPLEMENTED | CommunityLoops | minor | Open flags: same-day memorization, mandatory maze spec, wager model for community |
| Probe gate for community/IG curricula | training-levers.md:40-41 (general principle) | NOT IMPLEMENTED | CommunityCampaign.train ungated | major (if wanted) | Optional per-world Gate in WorldRegistry terms |
| Duel Pit / rivalry series | format-racing-vs-fights.md:63-82; scuffle-and-state-expansion.md:152-160 | NOT IMPLEMENTED (recommendations) | — | minor | — |
| Tool system (ToolKit) | tool-system-design.md | SUPERSEDED by kind-3 verb heads + ModeSpec (p3-staging, l2-rules-as-data) | — | — | — |
| Factions + battle world | factions.md, factions-world.md | NOT IMPLEMENTED (status: design only; D-F1..5 and D-W1..7 open) | no Factions.sol | minor (post-launch) | Owner decisions, then F0 |

## Social / IG / community

| Item | Source | Status | Evidence | Impact | Next step |
|---|---|---|---|---|---|
| IG UI queue (curriculum by X vs Y's ghost, pot, fee, owner %, both leaderboards, copied flag) | DEV-NOTES.md:375-381 | IMPLEMENTED | ui/campaign.js (copied/fewest/owner share matches; phase 4) | — | — |
| GhostPack evolving boss | ONBOARDING-FLOW.md S4; README Ghost pack | IMPLEMENTED | GhostPack.sol:88-140 | — | — |
| Paint booth AI backend | paint-booth-backend-scope.md:3-9 | SUPERSEDED (ruling 2026-09-02); upload wrap shipped | ui/app.js:2885, :3842 | — | — |
| Health/hunger care loop; hunger never gates | README:484-486 | IMPLEMENTED (PocketGP only; campaign buds have no care) | PocketGP.sol:481-525 | minor | D-W2 (keep or remove hunger) open |
| Items/consumables (tonic, tread, upgrades) | README | IMPLEMENTED | PocketGP.sol:186-187, :491 | — | — |
| Elective retirement freezes the pet ("or the owner electing to retire") | movement-curriculum.md:78-80 | NOT IMPLEMENTED | No retire/freeze function | minor | Optional `retire(petId)` |
| Staking pets on worlds | evolution-tree.md:16-23 | IMPLEMENTED as budding (no lock, no cost beyond the bud fee per ruling #5) | WorldCampaign._bud | — | No yield-staking surface (PFL #2) — fine |

## UI / onboarding

| Item | Source | Status | Evidence | Impact | Next step |
|---|---|---|---|---|---|
| Slot board (9 slots) | DEV-NOTES/runbook UI queue (campaign-launch-runbook.md:204-205) | IMPLEMENTED | ui/campaign.js:702-739 | — | — |
| Tree / lineage view | same | IMPLEMENTED (constellation) | ui/campaign.js:583-629, :1253-1296 | — | — |
| Birth animation (droplet, sphere, puddle) | evolution-tree.md:37-40 | IMPLEMENTED | ui/app.js:871-975 | — | — |
| Policy heatmap | runbook:205 | IMPLEMENTED (PocketGP pet) | ui/app.js:3985 | minor | Not shown for campaign buds |
| **Rung-speed meter** ("rung speed predicts the imprint"; "a rung that eats ~800 races is a rebirth signal") | training-levers.md:19, :31-34; campaign-launch-runbook.md:467 | NOT IMPLEMENTED | Only lifetime races in a tooltip (ui/campaign.js:559) | major | Per-rung race counts from Trained events, a meter, an ~800-race rebirth hint |
| **Sibling spread view** (which bud to keep) | training-levers.md:25, :33-34 | NOT IMPLEMENTED | no match | major | Side-by-side probe/Trial history per slot |
| Probe readouts | campaign-trials.md (ruling 2026-09-30 #5) | IMPLEMENTED | ui/campaign.js:719, :985-987 | — | — |
| Onboarding T0-T6 + demo "Watch a race first" | ONBOARDING-FLOW.md:41-68 | IMPLEMENTED (legacy loop) | ui/app.js:4780-5040 | — | — |
| Onboarding for the campaign (starter, bud, probe, Trial, branch) | DEV-NOTES.md:199-207 (ONE GAME) | NOT IMPLEMENTED | STORY/QUESTS have no campaign beats (ui/app.js:4819-4862, :5109) | major | Add campaign coach marks and quests; route new players to a Genesis starter |
| M5 in-fiction note | DEV-NOTES.md:170-172 | IMPLEMENTED | ui/campaign.js:807 | — | The author-taught payoff realm is NOT built |
| Mode badge + reserved tiles "coming soon" | campaign-launch-runbook.md:267-271 | PARTIAL (mode names yes, "coming soon" tiles no) | ui/campaign.js:199 | minor | — |
| W5 tie-break wording | dailies-difficulty.md:620-621 | NOT IMPLEMENTED | — | minor | Copy fix |
| Demo tier/daily/ghost/arena races on the legacy twin | DEV-NOTES.md:156-160 | Open by choice | — | minor | — |

## Ops / deploy

| Item | Source | Status | Evidence | Impact | Next step |
|---|---|---|---|---|---|
| One shared deploy routine; EIP-170 clean | campaign-launch-runbook.md:9-25 | IMPLEMENTED | script/DeployStack.sol | — | — |
| Post-deploy content: RegisterWorlds, RegisterStarters, RegisterDailies (mazes + ghosts + rewards + wager ghosts) | campaign-launch-runbook.md:26-72, :432-436 | IMPLEMENTED (2026-10-03) | script/RegisterDailies.s.sol; both runbooks list the order; rehearsed on an EIP-170 anvil | — | — |
| "No offline/import shortcut" for brains | MAINNET_DEPLOY_RUNBOOK.md §2 | FIXED (doc, 2026-10-03): the runbook documents setNNBrainWeights imports (RegisterStarters / RegisterDailies) | — | minor | NN rival import not measured as a substitute for trainRival (tier rivals are tabular) |
| DEX note (CDT fee priced in USDC/ETH) | MAINNET_DEPLOY_RUNBOOK.md §3 | FIXED (doc, 2026-10-03): core fees are USDC; CDT remains only an IG / community-dailies fee asset | — | — | — |
| WorldCampaign migrated onto CampaignLib | inverted-ghost.md:600-605 | PARTIAL (trainCfg yes; trial cfg and eventTally still inline) | WorldCampaign.sol:658-680, :776 | minor | Refactor |
| README reflects the game | README.md | STALE: PocketGP-era only (no campaign); its overtraining section (:447-453) is tabular-era | — | minor | Rewrite the intro and architecture |
| Hard invariants (certified frozen, trial never a rung, disjoint bud ids) | campaign-launch-runbook.md:125-141 | IMPLEMENTED | WorldCampaign; budCarId keccak domains | — | — |
