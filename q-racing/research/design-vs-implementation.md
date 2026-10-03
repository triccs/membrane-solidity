# Design vs implementation audit (2026-10-02, read-only)

Scope: research/*.md, docs/BREEDING-DESIGN.md, docs/ONBOARDING-FLOW.md,
docs/MAINNET_DEPLOY_RUNBOOK.md and README.md, checked against src/, script/,
ui/ and demo/ at HEAD (54eb3dc2) plus the 2026-10-01 CurriculumLib gate.
Status values: IMPLEMENTED, PARTIAL, NOT IMPLEMENTED, SUPERSEDED (with the
superseding ruling cited). Impact values: blocker, major, minor.

Doc line numbers are each file's own lines.

## Summary: the most important gaps

1. **WagerEscrow lets anyone field any carId.** There is no ownership, consent, health or retirement check (WagerEscrow.sol:380-406, 412-420, 608-622). This breaks the PLAYABLE-BUT-INERT ruling: retired studs are supposed to be barred from wagers and tournaments (BREEDING-DESIGN.md:93-95). It also bypasses the 70/30 scouting-consent economy that Wagers/Tournament enforce (Tournament.sol:171-173). Anyone can clone a Genesis founder, a GhostPack boss or another player's certified bud into a pot. **major**
2. **The EVENT_COUNT worlds (W5 Delivery, W6 Farm) have no probe gate.** `setCurriculum` and `setTrialPool` revert on EVENT_COUNT (WorldCampaign.sol:317, :345), and both worlds are registered ungated (WorldBuilder.sol:957, ContentBuilder.sol:321). So on these worlds there are no rung locks, no rehearsal, no review and no halved alpha. Overtraining collapse was measured there: 2 of 5 W6 buds collapsed at 1,600 races (coop-farming.md:166-168). **major**
3. **The M5 MirrorChapter trains W1 buds outside the gate.** It runs the 90 to 15 eps arc, the full NN alpha 6,250, no rehearsal, and ignores rung locks (MirrorChapter.sol:176-229). Its deck and bar were measured on the retired ladder content (ContentBuilder.sol:48; DEV-NOTES.md:308-319). Passing it gates nothing, and the promised payoff realm was never built (DEV-NOTES.md:170-176). The result is an anti-forgetting bypass on the gated W1 plus a decorative chapter. **major**
4. **WorldCampaign.train has no on-chain stop rule.** A rung only locks after the player runs a probe. Nothing caps the races since the last probe, and nothing auto-probes. The design says "the tutor never parks a converged pet in training" (movement-curriculum.md:76-77) and "NN training MUST ship with probe-and-freeze, never an open training tap" (neural-brain-v1.md:220-223). PocketGP's trainBatch does this (PocketGP.sol:556-583); the campaign relies only on UI guidance (ui/campaign.js:961). **major**
5. **`resumeTraining` exposes the DANGEROUS lever.** training-levers.md:27 and :37 say post-graduation training is "hard-blocked, never player-exposed", but `PocketGP.resumeTraining` un-freezes any pet, including Genesis starters that are born graduated (PocketGP.sol:598-601, 466-476). `budFromPet` copies the pet's CURRENT brain (WorldCampaign.sol:400-406), so a retrained starter poisons every later W1 root. The UI has no button for it, but the function is callable on chain. **major**
6. **The training "lever board" is mostly not player-facing.** The mutation dial (0-30) is the constant `MUTATE_PCT` = 15 (WorldCampaign.sol:65). The exploration schedule, senses and pool breadth are fixed (CampaignLib.sol:102-118). No teaching-style presets exist. The rung-speed meter and sibling-spread readouts are missing from the UI, and per-rung race counts are not tracked (Bud.races is lifetime only, WorldCampaign.sol:150-158). Of the levers, only rung order, probe timing, rebirth, Trial timing and which buds to keep exist. **major** (this was the owner's "training as experiment" direction)
7. **Breeding is tabular-only.** The foal is born kind 0 and `breed` never calls `setBrainKind`, so two NN parents revert with "brain kind mismatch" (Breeding.sol:135-168; acknowledged at ui/app.js:4519-4522). Every Genesis starter is an NN, and the direction is NN-first (neural-brain-v1.md:155-161). The 2026-09-28 and 09-29 duel-inheritance rulings and the "Breed a new runner" quest assume breeding works. **major**
8. **Onboarding covers only the legacy PocketGP loop.** The tour is hatch, feed, train on ROOKIE, league race, garage (ui/app.js:4819-4862). Under the ONE GAME ruling (DEV-NOTES.md:199-207) there are no tutorial steps or quests for Genesis starter, then W1 bud, then train and probe, then Trial, then branch (QUESTS at ui/app.js:5109). **major**
9. **Dailies are not launch-ready.**
   - No script calls `registerDaily(world, reward)`; it appears only in a comment (RegisterWorlds.s.sol:236). Until an owner does it by hand, the solo daily, the daily wager and the Treasury Monday pot are inert.
   - The reward size is uncalibrated (campaign-launch-runbook.md:416).
   - The W4 crate daily is not skill-selective (dailies-difficulty.md §5.4).
   - Nothing escalates over time, despite the owner direction "dailies escalate" (movement-curriculum.md:3-4, :65-69). WorldFamilyGen draws are per (world, day) with no escalation.

   **major**
10. **Co-op farming has no co-op play surface.** W6 exists only as a solo campaign world. There is no free multi-pet venue (coop-farming.md:139-140; factions.md H7). `WagerEscrow.Content` has no carry or tile-class fields, so brackets cannot race W5 or W6 (DEV-NOTES.md:492-494; WagerEscrow.sol:179-196). **major**
11. **Deathmatch is ruled "go-live is content registration only" (deathmatch.md:494-500), but nothing is registered.** The engine and ModeSpec support ELIMINATION (QRulesV1.sol:1296, WorldRegistry.sol:17). No ELIMINATION world, venue or "W7 Arena" is registered, and D-W3 is still open. **major**
12. **Skill stacking is unbuilt.** The ruling "W3 pets should carry W1+W2" (p3-staging.md:56-73) needs a broad-youth W1+W2 dual-Trial arc, which does not exist. W2 erases W1 driving (campaign-trials.md §6, flag 2), yet `budFromBud` accepts any certified source (WorldCampaign.sol:411-420) and the UI does not warn. A W2-sourced W3/W4 bud costs 1 USDC and cannot certify. **major**
13. **The Trial is not gated on graduation** (campaign-trials.md:151, flag 3). A player may skip the curriculum entirely. This is an open owner call, but it directly affects whether "rung graduation is probe-gated" means anything for certification. **major** (decision needed)
14. ~~**Community and IG worlds have no probe-gate option.**~~ **RESOLVED 2026-10-03** (owner ruling B, research/inverted-ghost.md §12): `CommunityCampaign.armCurriculum` gives community and IG-entry worlds the campaign gate (probes on fresh FAMILY draws via `src/FamilyTracks.sol`, or held-out seeds on a fixed Workshop rung; lock, in-order rungs, the stop rule, rehearsal, alpha drop, Trial lock), set once by the creator before any training. Measured on Genesis NN starters (held-out): gated 99.4% certify / 95.6% keep every lesson vs 6.7% for the same race budget ungated.
15. **The mainnet runbook has drifted.**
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
| The same gate on EVENT_COUNT worlds (W5/W6) | movement-curriculum.md:124-132 (anti-brick, all worlds); coop-farming.md:166-168 (collapse measured) | NOT IMPLEMENTED | WorldCampaign.sol:317 and :345 revert on EVENT_COUNT; WorldBuilder.sol:957, ContentBuilder.sol:321 register ungated | major | An event-count probe (bar = min events per draw); arm W5/W6 on a fresh world id, since the gate is set-once |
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
| Trial-bar philosophy: strict edge of the measured gap | DEV-NOTES.md:164-169 | IMPLEMENTED | W1 pooled 7/8 at 1.3x; W5 14; W6 32 | — | — |
| W6 Trial certifies coverage (one-lane memorizer passes) | coop-farming.md:159-163 | NOT IMPLEMENTED (flag) | — | minor | New geometry, if wanted |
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
| Retire-to-breed; retirees inert: no payouts, frozen brain, barred from wagers/tournaments (ruling 2026-08-30) | BREEDING-DESIGN.md:17-24, :86-108 | PARTIAL | PocketGP/Wagers/Tournament enforce it; **WagerEscrow does not** (no retired/health check, WagerEscrow.sol:380-420, 608-622) | major | Add the PetNFT-aware gate (retired, healthy, owner or scoutable) to escrow propose/accept/enter, or forbid PetNFT ids |
| Scouting consent / 70/30 fielding | BREEDING-DESIGN.md:65-66; README Betting | PARTIAL (escrow bypasses it) | Tournament.sol:171-173 vs WagerEscrow | major | As above (campaign-launch-runbook.md:309-311 calls it "v1 scope") |
| Stud market + progeny badge | BREEDING-DESIGN.md:12-16, :109-114 | IMPLEMENTED for tabular only | Breeding.sol:102-182; NN breeding reverts (ui/app.js:4519-4522) | major | setBrainKind(child, kind(stud)) when the kinds match; decide NN inheritPct semantics |
| Genesis: three owner-registered starter lines, players mint buds (rulings 2026-09-05/27) | OPEN-QUESTIONS.md:3-5, :17-20 | IMPLEMENTED | Genesis.sol; RegisterStarters.s.sol | — | — |
| Genesis/epoch supply cap | BREEDING-DESIGN.md:119-121; photo-finish-live.md:149 (#8) | NOT IMPLEMENTED (recommendation) | Genesis.sol:125-127 (no cap) | minor | Owner decision |
| Daily ghost wager with caps (rulings 2026-09-29) | DEV-NOTES.md:738-826 | SUPERSEDED 2026-10-03 (double-or-nothing, uncapped, forfeit on aged-out) | WorldLoops commitDailyWager/settleDailyWager; research/wager-house-edge.md | — | — |
| Daily rewards registered and calibrated | campaign-launch-runbook.md:45-55, :416 | NOT IMPLEMENTED (ops) | registerDaily appears only in a comment (RegisterWorlds.s.sol:236) | major | Script `registerDaily` per world from the §5.4 numbers |
| Two wagers per world (trial-track + daily) | DEV-NOTES.md:780-782 | RULED 2026-10-03: both kept, one model; IMPLEMENTED | WorldLoops challengeWorldGhost/settleWorldGhost | minor | Retire the trial-track wager? (wager-house-edge.md §4 flag 3) |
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
| Post-deploy content: RegisterWorlds (+WORLD_LOOPS), RegisterStarters, RegisterGhosts, registerDaily | campaign-launch-runbook.md:26-72, :432-436 | PARTIAL: scripts exist except registerDaily; the mainnet runbook omits RegisterGhosts and WORLD_LOOPS | MAINNET_DEPLOY_RUNBOOK.md:329-342 | major | Update the runbook order; script registerDaily |
| "No offline/import shortcut" for brains | MAINNET_DEPLOY_RUNBOOK.md:261-270 | STALE: `setNNBrainWeights` exists (BrainStore.sol:585), used by RegisterStarters/RegisterGhosts | — | minor | Fix the doc; consider importing NN rival brains to cut the $6k-77k rival-training bill |
| DEX note (CDT fee priced in USDC/ETH) | MAINNET_DEPLOY_RUNBOOK.md:297-305 | SUPERSEDED (fees are USDC since 2026-09-27) | — | minor | Fix the doc |
| WorldCampaign migrated onto CampaignLib | inverted-ghost.md:600-605 | PARTIAL (trainCfg yes; trial cfg and eventTally still inline) | WorldCampaign.sol:658-680, :776 | minor | Refactor |
| README reflects the game | README.md | STALE: PocketGP-era only (no campaign); its overtraining section (:447-453) is tabular-era | — | minor | Rewrite the intro and architecture |
| Hard invariants (certified frozen, trial never a rung, disjoint bud ids) | campaign-launch-runbook.md:125-141 | IMPLEMENTED | WorldCampaign; budCarId keccak domains | — | — |
