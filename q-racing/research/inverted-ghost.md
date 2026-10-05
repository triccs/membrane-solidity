# Inverted Ghost as a world toggle + the Community Campaign (design memo, 2026-09-27)

Status: BUILT and WIRED into both deploy scripts (script/DeployStack.sol,
2026-09-28).
- Code: `src/CommunityCampaign.sol`, `src/InvertedGhost.sol`,
  `src/CampaignLib.sol`, `src/CommunityLoops.sol`, plus surfaces in
  `src/WorldRegistry.sol`.
- Tests: `test/CommunityCampaign.t.sol`, `test/InvertedGhost.t.sol`,
  `test/IGScripted.t.sol`, `test/CommunityLoops.t.sol`,
  `test/RulesPinning.t.sol`.

> **UPDATE 2026-09-28 (owner rulings; supersedes the text below where they
> conflict):**
> 1. **SCRIPTED ghosts are LIVE** (§3): `postChallenge` validates the script
>    once (`engine.validateScript[Rules]` on the trial under the world's
>    ModeSpec and pinned rules version; requires legal AND finishes, so
>    EVENT_COUNT worlds cannot post one), records the solo finish time
>    (`scriptedGhostTicks`), registers it as the engine's scripted car
>    (kind 255) at `ghostCarIdOf(world)`; CommunityCampaign races it
>    head-to-head like BRAIN (bud must win 8/8 NO-CONTACT races and meet the
>    bar — MEASURED rule, §10; was 6/8 with contact). Its duel stream is
>    honoured by the engine where contact is on, inert in the ghost trial.
> 2. **The scored-attempt cap is REMOVED** (`Terms.scoredAttempts`,
>    `DEFAULT_SCORED_ATTEMPTS`, `scoredAttemptsOf` are gone): every eligible
>    certification scores; luck-grinding is answered by picking the bar from
>    the calibration range. The on-chain sanity band (`InsaneBar`) stays.
> 3. **Dailies are chosen at world CREATION** for ANY community world,
>    including open/IG worlds (§9 rewritten below): `WorldRegistry.
>    registerWorldFull` / `registerOpenWorldFull` take an immutable
>    `DailiesTerms {enabled, feeAsset CDT|BYTES, budFee, ownerFeeBps,
>    claimBps, claimCap, budgetBps}`. ~~entry worlds inherit their open
>    world's terms and pot~~ SUPERSEDED 2026-09-28 (item 6): each entry's
>    author chooses its own. `configureDailies` / `setDailiesOn` are gone. The
>    pot is PERMISSIONLESSLY fundable (`CommunityLoops.fund`); nothing is
>    minted.
> 4. **IG PHASE SWITCH**: while the IG is live, enrolled-entry bud fees fund
>    the WINNER'S pot; once won, bud fees go to the world's DAILIES pot if the
>    world chose dailies (the full dailies bud fee: owner share + pot), else
>    ONLY the owner share of the IG fee (`feeAmount * ownerFeeBps / 10_000`)
>    is charged. Deposits always go to the dailies pot. (Supersedes "bud fees
>    stop once the challenge is won" in §4.) REVISED by item 6.
> 6. ~~**ENTRY WORLDS GET THEIR OWN DAILIES**~~ SUPERSEDED 2026-10-03 (A
>    above: entries have no dailies; the IG world's challenge daily serves
>    them all). History (owner ruling 2026-09-28, later the same day): `WorldRegistry.registerEntryWorldFull(openWorldId, rungs,
>    name, DailiesTerms)` — the entry's AUTHOR chooses the terms (same
>    validation as `registerWorldFull`); the entry has its own permissionlessly
>    fundable pot and the entry author accrues the owner fee.
>    `registry.dailiesWorld(w) == w` for every world. Plain
>    `registerEntryWorld` = no dailies (no inheritance). ~~An open world carries
>    no dailies (`registerOpenWorldFull` with enabled terms reverts
>    `BadDailies` — its pot would be unreachable).~~ SUPERSEDED 2026-09-29:
>    an open world's terms are its CHALLENGE daily (§9.2). Fee phases for an entry:
>    LIVE + enrolled (not copied) → the IG fee (winner pot + poster owner fee,
>    unchanged); otherwise (WON, un-enrolled, copied, or no challenge) → the
>    ENTRY's own dailies bud fee (entry owner share + entry pot), or NOTHING
>    if the entry has no dailies. The post-win "owner share of the IG fee
>    only" charge is gone. **Owner flag:** the alternative for a won entry
>    without dailies is to keep charging the poster's owner share; the
>    default picked is "nothing extra" (the IG is over).
>    Tests: `test/IGPhase.t.sol`, `test/CommunityLoops.t.sol`
>    (`test_entries_own_their_dailies`, `test_entry_dailies_validated`).
> 5. **GhostChallenge.sol is RETIRED** (deleted, not deployed): InvertedGhost
>    supersedes it. Its "GC.bud" id domain is dead; the disjointness notes
>    keep mentioning it as retired.
> 6. **Rules pin**: an IG world pins a rules-module version in its ModeSpec;
>    entries inherit it; ghost clones and buds are bound to it
>    (research/rules-modules.md §7.1).
>
> **UPDATE 2026-09-28 (later rulings; supersede #1 and §3/§5a/§10 where they
> conflict):**
> 7. **Ghost difficulty is ALWAYS a MULTIPLE OF THE BEST TIME** (§5b) for
>    TIME_BAR and SCRIPTED ghosts on racing worlds: `GhostSpec.multipleBps`
>    (10_000 = 1.00x) of the best time — the trial's time-optimal finish
>    (`CampaignLib.optimalTicks`, computed at posting) for TIME_BAR, the
>    script's validated solo time for SCRIPTED. Scored PER RACE: certified
>    iff EVERY one of the 8 SOLO races finishes within
>    `barTicks = ceil(best * multiple)`. A SCRIPTED ghost is no longer raced
>    head-to-head (the car is still registered for replays/UIs). Posting
>    rejects < 1.00x (impossible) and a bar at/over the tick budget
>    (`InsaneMultiple`). BRAIN ghosts keep 8/8 no-contact head-to-head + the
>    registered bar (sanity band); EVENT_COUNT worlds keep the registered
>    tally bar.
> 8. **W1's Trial was luck-proofed by GEOMETRY** (§11): no bar separated
>    single-rung memorizers from the curriculum on the old 7J ladder; the
>    new W1 trial is that ladder behind a 4-cell lead-in corridor
>    (`WorldBuilder.buildLeadLadder(7, 0x21, 4)`).

> **UPDATE 2026-10-03 (owner rulings; supersede every per-ENTRY-dailies
> passage below, incl. item 6 above and §9 / §9.3 where they conflict):**
> - **A. Entries have NO dailies of their own** ("the entries are just track
>   cohorts to learn enough to beat the IG"). `registerEntryWorldFull` and
>   per-entry terms / pots / owner-fee accrual are GONE;
>   `registry.dailiesWorld(entry)` is the OPEN world, so an entry's bud fee,
>   deposits, owner-fee claim and daily (`claimDaily(entry)` ==
>   `claimChallengeDaily(open, entry)`) all land on the IG world. Fee phases
>   for a bud into ANY entry of a posted IG (enrolled or not, copied or not —
>   enrolment decides SCORING, not fees): LIVE -> the IG fee (winner pot +
>   the poster's owner fee, unchanged); WON -> the IG world's CHALLENGE DAILY
>   bud fee (the poster's `DailiesTerms` chosen at open-world creation: owner
>   share to the poster + the challenge-daily pot), or, if the poster chose no
>   dailies, ONLY the poster's owner share of the IG fee (the 2026-09-28
>   rule, kept). An open world's terms may now carry `budFee` /
>   `ownerFeeBps` (they were forced to 0). Permissionless deposits stay.
>   Tests: `test/IGPhase.t.sol`, `test/CommunityLoops.t.sol`
>   (`test_entries_resolve_to_their_ig_world`), `test/ChallengeDaily.t.sol`,
>   `test/CommunityDailyV2.t.sol`, `test/InvertedGhost.t.sol` (3b/4).
> - **B. The probe-gated curriculum on community + entry worlds (§12).**
>   Family rungs (`src/FamilyTracks.sol`), `CommunityCampaign.armCurriculum`,
>   the campaign's gate semantics, MEASURED on Genesis NN starters.
> - **2026-10-04: the gate is MANDATORY on IG entries and armed atomically at
>   registration (§13)** — `armCurriculum` is gone (it could be front-run into
>   a permanently ungated entry); plain community worlds opt in at
>   registration (`registerWorldFull`).

Sources:
- evolution-tree.md: "After the campaign: the open environment" and
  "INVERTED GHOST challenges".
- training-levers.md §4, OPEN-QUESTIONS.md #11, l2-rules-as-data.md
  (ModeSpec).
- Owner direction and rulings of 2026-09-27: "IG challenges should just be
  a toggle for worlds — you either submit a ghost or tracks". The poster may
  enter their own IG. The pot is funded by bud fees, not by the poster. The
  ghost source is undecided, so it is abstracted as a GhostSpec.
- Revised rulings (same day): community worlds charge NO bud fee; IG pots
  have NO deadline; the poster sets an immutable, capped owner fee; the fee
  asset is CDT or BYTES only; the SCRIPTED ghost is approved.
- Follow-up rulings (same day): the owner fee is uncapped (up to 100%); the
  leaderboard exposes both metrics as filters; BRAIN is enabled; TIME_BAR
  bars get a difficulty-range calibration tool plus an on-chain sanity
  band; the scored-attempt cap becomes a per-IG term; normal community
  worlds may switch on fee-funded dailies (§9).

## 1. The model: a world is curriculum + trial

Every world, in every lane, is the same object: a CURRICULUM (ordered rung
tracks the bud trains on) plus a TRIAL (never-trained content it certifies
on). The kinds differ only in who supplies which half:

| World kind | Registered with | Curriculum from | Trial |
|---|---|---|---|
| normal | `WorldRegistry.registerWorld` / `registerModeWorld` | the creator | the creator's trial track, solo, against the bar |
| open (IG toggle ON) | `registerOpenWorld` / `registerOpenModeWorld`, then `InvertedGhost.postChallenge` | nobody (open) | the creator's trial track + a GhostSpec |
| entry | `registerEntryWorld(openWorldId, rungs, name)` | the entrant (their own Workshop tracks, or public FamilyTracks draws — §12) | INHERITED verbatim from the open world: trial track, bar/DNF/ticks, ModeSpec, ghost (and its dailies: an entry has none of its own) |

So an Inverted Ghost challenge is not a separate kind of thing. It is an
open world plus the entry worlds that point at it. Each entry is an
ordinary playable world, and a winning curriculum stays in the registry as
a normal world after the challenge ends.

### Why the toggle lives in WorldRegistry (one source of truth)

`WorldRegistry` was clean in git, so the toggle went in as ADDITIVE fields
and functions:
- `openCurriculum` and `parentWorld` are appended to the World struct.
- Three new register functions and a `worldKind` view.
- No existing function, field order or view changed.

The alternative was to keep open and entry worlds in a new contract. That
fails the owner's framing: an entry must be a normal world, but
`registerWorld` requires the registrant to have published the TRIAL. An
entrant could therefore never register "my rungs + your trial" there. Two
world tables would then be needed, and every consumer would have to merge
them. With the toggle in the registry, "what is a world" has one answer.
`CommunityCampaign` resolves an entry's trial via `parentWorld`.

The challenge layer does NOT live in the registry, because the registry
has no engine authority and holds no value. `InvertedGhost` holds the
GhostSpec, the fee config, the pot, enrolment and scoring, all keyed by
the open world's id.

## 2. CommunityCampaign (the open-world play surface)

This is the consumer that WorldRegistry's header said would come "later".
It runs the WorldCampaign loop against any registry world:
1. Bud, from one of three sources:
   - an owned PetNFT pet (`budFromPet`);
   - your certified community bud (`budFromBud`);
   - your certified WorldCampaign bud (`budFromCampaignBud`).
2. Train on the world's rungs.
3. Take the Trial.

**Same mechanics as WorldCampaign, via `CampaignLib`.**
- CampaignLib is WorldCampaign's train/trial RaceCfg logic factored into
  one internal library, and the cfgs it builds are byte-identical.
- It covers the GRR cooling arc (90→15), per-kind alpha, 8 eval races at
  eps 4, and the inverted bar for EVENT_COUNT.
- WorldCampaign has not been migrated onto it yet (follow-up).

**Same invariants as WorldCampaign.**
- Certified buds never train.
- The trial is never a rung. The registry enforces this, and for an entry
  it checks against the inherited trial.
- 9 slots; rebirth overwrites.

**Fees: none (owner ruling 2026-09-27, revised).**
- Community budding is FREE on every path. There is no USDC, no Treasury
  and no fee constructor argument.
- Rationale: community worlds have NO BYTES faucets. CommunityCampaign
  mints nothing, and WorldLoops' dailies and wagered ghost are
  campaign-only. WorldCampaign's 1-USDC fee is a sybil gate on a faucet,
  and with no faucet there is nothing to gate.
- **Standing rule (also in the contract header):** if a BYTES-minting or
  otherwise value-emitting surface is EVER wired to community worlds (for
  example a registry-aware WorldLoops daily), that surface must bring its
  own sybil gate. Free community buds are unlimited.
- Trials are free forever. There are no world fees, and training and
  delete are free.
- Two owner-opted exceptions, both paid in CDT or BYTES and neither
  minting anything:
  - a bud into an enrolled entry of a live (unwon) IG pot world pays that
    challenge's bud fee (§4);
  - a bud into a world (normal, or an IG ENTRY outside a live enrolled
    challenge) whose creator / entry author chose fee-funded dailies pays
    that world's bud fee (§9).

**Safety invariant: a pet enters a world only as a bud.**
- `CampaignLib.bud` calls `breedBrains(parent, parent, child, …)`, which
  writes only the child id. The parent brain is read and never written.
- This is what lets world rules, and later the rules modules, be
  permissionless: no community world can touch a pet's brain.
- The tests hash `getBrain` and `getNNBrain` of the parent before and after
  bud → train → trial → branch, for both a tabular parent and an NN kind-2
  parent.

**Disjoint id space.**
- Bud carIds are `keccak("CC.bud", player, world, slot)`.
- BRAIN-kind ghosts are `keccak("IG.ghost", openWorldId)`.
- Both are disjoint by construction from `WC.bud`, `GC.bud`, `WL.frozen`,
  sequential PetNFT ids, GHOST_BASE 0x6057 and the rival ids.

**World routing.**
- Open worlds are not directly playable (`OpenWorld`): there is no
  curriculum to raise a bud on.
- Entry worlds certify only through the ghost trial (`GhostWorld` on
  `trial()`).

**Rules-version seam.**
- `CommunityCampaign._mode(worldId)` reads the ModeSpec as-is from the
  registry, and `CampaignLib` applies it with `ModeCfgLib.applyMode`.
- Worlds will pin a rules-module version in their ModeSpec (the
  BrainStore/RulesRegistry lane). When they do, `_mode` is the single
  place to forward the pinned version. Nothing here depends on that code
  yet.

## 3. GhostSpec: the ghost source is abstracted

The owner objected to requiring a brain from the poster: a poster who must
bring a trained brain needed a curriculum to make it, which defeats the
competition. So `postChallenge` takes a
`GhostSpec { kind, sourceKind, petId, srcWorldId, srcSlot, script }`, and
the trial race is defined per kind:

| kind | status | the trial race |
|---|---|---|
| `TIME_BAR` (0) | **LIVE** | The ghost is a target time on the trial track: `multipleBps` of the trial's time-optimal finish (`CampaignLib.optimalTicks`, recorded as `ghostDifficulty().bestTicks`), scored per race (§5b). 8 solo eval races; no brain. (EVENT_COUNT worlds: the registered tally bar.) |
| `SCRIPTED` (1) | **LIVE** (2026-09-28) | The poster submits a move sequence, validated once by simulation (legal + finishes); its solo finish time is the best time, and the ghost is `multipleBps` of it, scored per race over 8 SOLO races (§5b — superseded the head-to-head race). The script is registered as the engine's scripted car for replays only. |
| `BRAIN` (2) | **LIVE** (owner ruling: "see what people do with it"; constructor flag `brainGhostEnabled` = true at deploy, kept as a kill-switch) | A frozen exact clone (mutate 0, inherit 100) of a brain the poster controls: an owned pet, their community bud, or their WorldCampaign bud. Provenance is recorded. It races head-to-head, no contact (§10), with `noLearnMask` 3. The bud must win ≥ `GHOST_WINS_NEEDED` (8/8, measured §10) races AND meet the bar. Tests run with the flag on. |

**SCRIPTED: the interface needed from the engine / rules module.** The IG
side is ready: `GhostSpec.script` carries the bytes, the `postChallenge`
branch is stubbed with the intended body, and CommunityCampaign already
races any kind with a `ghostCarId` head-to-head.

1. **Validate.** `validateScript(uint256 trackId, bytes script, RaceCfg
   modeCfg) view returns (bool legal, bool finishes, uint16 finishTicks,
   uint16 illegalAt)`.
   - This is a pure or view simulation of the script on the trial track
     under the world's ModeSpec (applied via `ModeCfgLib.applyMode`).
   - `legal` means every move is legal at its tick (walls, hurdles and
     verbs follow the law of verbs). `finishes` and `finishTicks` report
     the scripted car's own solo result.
   - IG requires `legal && finishes`. It records `finishTicks` as the
     ghost's advertised time, next to `trialPar`.
2. **Register.** `registerScriptedCar(bytes script) returns (uint256
   carId)`, callable by an authorized caller (InvertedGhost).
   - It stores the script immutably and returns a carId that `runRace`
     accepts in `carIds[1]`. `brainKind(carId)` reports the scripted kind.
   - The carId should come from the engine's own keccak domain, or IG can
     pass `ghostCarIdOf(openWorldId)` in, as in `registerScriptedCar(carId,
     script)`. Either is fine as long as the id is disjoint.
3. **Race semantics.** In `runRace`, a scripted car:
   - plays its move at tick t (and holds or stops after the script ends,
     with that rule defined);
   - never learns: it has no Q/NN write path at all, whatever
     `training`/`noLearnMask` say;
   - participates in contention/duel resolution under a defined rule. It
     needs a deterministic duel policy, or the rule that a scripted car
     always yields or always wins ties, documented.
   - `raceEps` for the scripted index must be ignored (no exploration).
   - The returned rank/finish for car 0 must stay as today.
4. **Determinism.** Given (track, script, cfg without seed), the scripted
   car's path must not depend on `cfg.seed`, except where contention
   against the challenger is seeded. This keeps the advertised
   `finishTicks` honest.
5. **Kind checks.** `setBrainKind`/`breedBrains` must refuse a scripted
   carId, so no one can bud or clone from a script.

**Ghost-trial mechanics (every kind).**
- A ghost trial is always TWO-PHASE, because a pot can ride on it.
- `commitGhostTrial` counts the attempt, fixes `targetBlock = now + 4` and
  FREEZES the bud: no train, delete, rebirth or second commit.
- `settleGhostTrial(player, world, slot)` is permissionless. It seeds from
  `blockhash(targetBlock)`, and re-arms if that block has aged out of the
  256-block window.
- Certifications are reported to `InvertedGhost.onCertified`.

**Why two-phase.**
- Solo-trial seeds are a public function of the attempt counter.
- With a pot at stake, a player could search off-chain over training
  choices for a brain that passes the NEXT known seed.
- Freezing the brain before the seed is knowable closes that attack.
- Withholding a settle gains nothing: the attempt was already counted.

## 4. The pot is funded by bud fees (owner rulings 2026-09-27)

**Terms set at `postChallenge`, IMMUTABLE afterwards** (there is no
setter, and re-posting reverts `AlreadyPosted`, so the poster cannot rug
entrants):
- **Fee asset:** `FEE_CDT` (0) or `FEE_BYTES` (1) only. The addresses are
  fixed at construction; any other value reverts `BadFeeAsset`.
  - Bytes.sol has standard, allowance-checked `approve`/`transferFrom` for
    ANY spender, not minter-only.
  - CDT (MembraneToken; MockCDT inherits Bytes in tests) is a plain ERC20.
  - So the pot is REAL escrowed balance, moved by SafeERC20 pull/push. No
    burn/mint ledger is needed.
- **Fee amount:** chosen by the poster; 0 means a free IG.
- **Owner fee:** `ownerFeeBps`, the poster's share of each bud fee. There
  is NO cap below 100% (owner ruling); only > 10_000 reverts. Budders see
  the fee before paying.
- ~~Scored attempts~~ REMOVED 2026-09-28 (see the update at the top).
- All three are passed as one `Terms` struct:
  `postChallenge(openWorldId, spec, Terms{feeAsset, feeAmount,
  ownerFeeBps})`.
- **Bar sanity:** the posted world's bar must pass the on-chain sanity
  band (§5a), or the post reverts `InsaneBar`.

**Collection.**
- On every bud into an entry world, CommunityCampaign calls
  `InvertedGhost.onBud(entry, player)`.
- If the challenge is live (posted and unwon), the fee is pulled from the
  player — for ANY entry (2026-10-03; it used to require an enrolled,
  un-copied entry). Players approve InvertedGhost.
- The MEASURED balance delta is split:
  - `ownerFeeBps` goes to the poster, accrued PULL-style in
    `owed[openWorld][poster]`;
  - the rest goes to the pot.
- CDT and BYTES are not fee-on-transfer, so the delta equals the nominal
  amount today. Measuring it is kept as cheap defense in depth, so the pot
  can never promise more than it holds.
- Once WON: if the poster chose dailies at open-world creation the IG does
  not charge and CommunityLoops charges the IG world's challenge-daily bud
  fee (owner share to the poster + the challenge-daily pot); without dailies
  the IG charges only the poster's owner share (`feeAmount * ownerFeeBps`).
  Before a challenge is posted, the open world's dailies terms (if any)
  apply. (2026-10-03; it used to fall to the ENTRY's own dailies.)
- Only CommunityCampaign may call `onBud`, so no one can pull a victim's
  approved fee.
- Both contracts carry reentrancy locks.

**Payout.**
- The first eligible certification wins the whole pot, and the win is
  irreversible.
- 50% goes to the winning curriculum's author (the entry's registry
  creator) and 50% to the certifying player. If they are the same address,
  it receives 100%.
- Winners and the poster pull through one ledger: `claim(openWorld)`.
- There is no protocol rake. The poster's declared owner fee is the only
  cut.

**No deadline** (owner ruling): the pot runs until someone wins.
- Enrolment never closes, and certifications always score (if eligible).
- Rationale: deadlines incentivize posting unbeatable worlds.
- Consequence, accepted: the pot of a truly unbeatable world is locked
  forever. The poster still keeps the owner fees they accrued.
- ~~Bud fees stop once the challenge is won~~ SUPERSEDED 2026-09-28, then
  2026-10-03: after the win every entry bud pays the IG world's challenge
  daily bud fee (or only the poster's owner share without dailies).

## 5. Scoring rules (on-chain)

**Winner.** The first lineage (entry) to certify, among eligible
certifications, wins.

**Leaderboard: two filters over the same scored certifications.** They
measure different skills, so both are exposed (`certAt` returns both
numbers for every certification):

| View | Metric | Measures | Blind spot |
|---|---|---|---|
| `fewestRaces` (filter A) | the certifying bud's OWN training races | the trainer's skill: reading the pet, choosing rungs and timing | parallel buds (keep only the lucky one) |
| `fewestEntryRaces` (filter B) | CUMULATIVE training races across the whole entry (every bud, every player) at certification (`CommunityCampaign.worldTrainingRaces`) | the curriculum's efficiency as a population experience | popular entries accrue more races |

- Ties go to the earlier certification.
- Entries later disqualified as copies are skipped.
- The cumulative counter never resets (rebirth and delete keep it).

**Eligibility.** A certification scores only if all of these hold:
- the entry is enrolled and not copied;
- the bud was rooted DIRECTLY from a PetNFT pet (`fromPet`).
- (The scored-attempt cap was REMOVED 2026-09-28 — the paragraph below is
  kept as history.)

**Why the scored-attempt cap existed** (removed by ruling 2026-09-28):
- It is a luck-tail guard for HAND-PICKED bars: free retries let a
  borderline brain grind a lucky 8-race draw (finding #32).
- Once a poster takes the bar from the calibration tool's grind-proof
  band (§5a), no grinder passes by construction, and the cap is
  unnecessary. A poster can then set it to 0.
- Suggested default: 3 (`DEFAULT_SCORED_ATTEMPTS`), pending owner
  confirmation.

**The poster.** The poster MAY enter, both as an entry author and as the
certifying player (owner ruling).

## 5a. Difficulty range for TIME_BAR bars

**Off-chain: the calibration tool.** `test/CalibrateTrialSim.t.sol` runs
in the sims profile:

```
FOUNDRY_PROFILE=sims forge test --match-path test/CalibrateTrialSim.t.sol -vv
```

It is parameterized by env: `CAL_TRIAL_HEX`/`CAL_W`/`CAL_H`,
`CAL_RUNGS_HEX`, `CAL_DNF`, `CAL_MAXTICKS`, `CAL_KIND`, `CAL_ATTEMPTS`,
and the race budgets. For a mode world, edit `_mode()`.

It runs the finding-#32 GRIND protocol for four arms. Each arm takes N
full Trials (the exact `CampaignLib.trialCfg`, with rotating seeds):

| Arm | What it is |
|---|---|
| BLIND | an untrained brain |
| MEMORIZER | trained hard on one non-trial track |
| INTENDED | the reference curriculum, trained round-robin |
| ORACLE | trained on the trial itself: the practical best |

It prints each arm's best and worst mean, then the difficulty bands:

| Band | Bar range | Meaning |
|---|---|---|
| TRIVIAL | ≥ blind best | reject |
| EASY | [memorizer best, blind best) | a memorizer can grind through |
| MEDIUM | [reference worst, memorizer best) | grind-proof |
| HARD | [reference best, …) | the reference curriculum passes only sometimes |
| BRUTAL | [oracle best, reference best) | beyond the reference curriculum |

It also prints a PASS-RATE GRID: for 11 bars spanning the sanity band, the
pass count of each arm out of N. A band that doesn't exist for this track
is reported EMPTY rather than invented.

**Measured, default QMGOO family** (tabular, 320 races per arm, 16
attempts):

| Arm | best meanX10 | worst meanX10 |
|---|---|---|
| BLIND | 1000 | 1000 |
| MEMORIZER | 126 | 588 |
| INTENDED | 132 | 477 |
| ORACLE | 100 | 115 |

- MEDIUM and HARD come out EMPTY. The default rungs are one-tile variants
  of the trial, so a single-track memorizer is as good as the reference
  learner.
- That is the tool doing its job: on near-copy content, NO bar separates
  memorizers from learners, and the poster should pick a structurally
  different trial.
- Pass-rate grid excerpt:
  - bar 189: memorizer 2/16, intended 1/16, oracle 16/16;
  - bar 459: 12/16, 15/16, 16/16;
  - bar ≥ 639: every trained arm passes 16/16;
  - blind passes 0/16 everywhere.

**On-chain: the cheap SANITY BAND** (`CampaignLib.barSane`, checked at
`postChallenge`, reverting `InsaneBar`). For racing worlds, with par = the
trial's speed-1 BFS distance and vmax = the fastest tile speed on the
track:

| Rule | Reason |
|---|---|
| (a) `dnf > par` | finishing must never score worse than a DNF |
| (b) `bar < dnf × 10` | otherwise an all-DNF (stuck or blind) car passes: the trivial bar |
| (c) `bar × vmax ≥ par × 10` | a car covers at most vmax cells per tick, so a lower bar is physically impossible |

- EVENT_COUNT worlds need only bar > 0, which the registry already
  enforces.
- Why these and not a simulated floor:
  - (b) and (c) are the only floors that are exact, deterministic and
    O(cells) on-chain.
  - A blind car's "deterministic best" would cost 8+ on-chain races at
    post time, and it is still seed-dependent.
  - With no pot deadline, (c) matters most: an impossible bar would lock
    the pot forever.
- Everything between the two edges is the poster's choice, informed by
  the tool.

## 5b. Multiple of best time (owner ruling 2026-09-28, MEASURED)

**Ruling.** A near-optimal script cannot be beaten head-to-head without
contact (§10: S0, 0 of 1600 races), and posters will post near-perfect
scripts. So TIME_BAR and SCRIPTED ghosts share ONE difficulty knob: a
multiple of the BEST time, `GhostSpec.multipleBps` (bps; 10_000 = 1.00x).

| kind | best time | on-chain |
|---|---|---|
| TIME_BAR (racing world) | the trial's time-optimal finish, `CampaignLib.optimalTicks` (BFS over the engine's deterministic movement: speed(current tile) cells per move, only the destination checked, out-of-bounds clamp, wall bounce, sticky = +1 tick, finish on landing; MAX over the starts, because races shuffle starts and a per-race bar must be meetable from every start) | computed once at `postChallenge` |
| SCRIPTED | the script's validated solo finish (`validateScript`) | recorded at posting |

`barTicks = ceil(best * multipleBps / 10_000)`; views `ghostDifficulty`
(best, multiple, bar) and `ghostTrialOf` (CommunityCampaign's read).
`optimalTicks` is exact on plain movement tracks (W1 trial 0x21: 33 = the
validated BFS script; the new W1 trial: 37); it is a lower bound on crate
tracks (a crate counts as road) and an upper bound on hurdle tracks (no
jump edges).

**Sanity (replaces `barSane` for timed ghosts):** `multipleBps >= 10_000`
(below the optimum is impossible — the pot would lock forever) and
`barTicks < maxTicks` (a bar at the budget is no time requirement at all).
Else `InsaneMultiple(multipleBps, best)`. `barSane` (`InsaneBar`) still
guards the registered bar of BRAIN ghosts and EVENT_COUNT worlds, which
must leave `multipleBps` 0.

**Scoring decision: PER RACE (every race within barTicks), not the mean.**
Evidence: the #32 grind arms, solo, per-race logs (W1 trial 0x21, tabular,
5 seeds x 40 attempts, `GhostPassRuleSim` SOLO lines; best = 33). Passes of
40 per seed at multiples 1.5x / 1.8x / 2.0x / 2.5x:

| arm (seed) | MEAN of 8 <= M*best | PER RACE 8/8 <= M*best |
|---|---|---|
| MEMORIZER 2 (40% DNF, fast when it finishes) | 3 / 12 / 17 / 36 | 0 / 0 / 0 / 0 |
| MEMORIZER 0 / 3 / 4 | 0 / 0 / 0 / 11, 0-2, 0 | 0 everywhere (<= 2 at 3.0x) |
| MEMORIZER 1 (generalizes) | 33 / 40 / 40 / 40 | 2 / 40 / 40 / 40 |
| INTENDED 0 (9% DNF) | 33 / 39 / 40 / 40 | 15 / 16 / 16 / 17 |
| INTENDED 1-4 | 22-40 / 39-40 / 40 / 40 | 1-30 / 24-40 / 24-40 / 26-40 |
| BLIND | 0 | 0 |

- The mean lets a DNF-prone memorizer trade DNFs for fast finishes and
  leaks at every multiple from 1.4x up; per race closes that tail (0/40
  up to 2.5x) and a DNF never passes (no trivial all-DNF bar exists).
- Every INTENDED seed still certifies within its 40 free attempts from
  1.8x under both rules; the per-race rule costs attempts, not
  certification, for DNF-prone learners.
- On the NEW W1 trial (§11; 8 seeds x 40, best 37) the mean leaks the
  3J / 8J memorizers at 2.5x (28 / 18 attempts); per race: 0 of 1920
  memorizer attempts at every multiple up to 2.5x, INTENDED 198 / 227 /
  231 of 320 at 1.6x / 1.8x / 2.0x (one INTENDED seed fails every rule).
- Per race at 1.00x of a script's time is exactly the measured §10 rule
  "beat a no-contact ghost 8/8" — the knob generalizes it without racing.
- No rule separates a memorizer that GENERALIZES (MEMORIZER 1 above): that
  is a content property, fixed by geometry (§11), not by scoring.

**Calibration tool** (`test/CalibrateTrialSim.t.sol`) now prints the
bands AS MULTIPLES for the OPT best (TIME_BAR) and for SCRIPT bests (a
poster script `CAL_SCRIPT_HEX`, else the sim's near-perfect BFS script,
plus the speed-1 boost-free script): each attempt's REQUIRED multiple (its
slowest race / best; any DNF = never), each arm's best/worst, and
IMPOSSIBLE (< 1.00x) / BRUTAL [oracle best, ref best) / HARD / MEDIUM
[ref worst, memorizer best) grind-proof / EASY / TRIVIAL, plus a per-race
pass grid from 1.00x to 3.00x. Default QMGOO family (16 attempts): best 10
ticks; ORACLE 0.90x-1.40x (a sub-1.00x attempt drew only the faster
start; posting < 1.00x stays rejected because a slow-start draw can never
pass); INTENDED 1.90x-never; MEMORIZER 2.00x-never; so BRUTAL
[0.90x, 1.90x), HARD [1.90x, 2.00x), MEDIUM EMPTY (near-copy rungs, as in
§5a), EASY >= 2.00x. On the new W1 trial (§11 grind, best 37, 8 tabular
seeds x 40): IMPOSSIBLE < 1.00x; INTENDED's best attempt needs 1.14x and
it passes 14 / 43 / 198 / 227 / 231 of 320 attempts at 1.2 / 1.4 / 1.6 /
1.8 / 2.0x (7 of 8 seeds certify from 1.6x); every memorizer and BLIND
attempt has a DNF, so they pass at NO multiple — grind-proof up to the
budget (bar < 100 ticks, i.e. < 2.70x). On the OLD W1 trial no multiple
separates (memorizer attempts from 1.15x, INTENDED from 1.33x).

**BRAIN ghosts (flag).** Kept: 8/8 no-contact head-to-head + the
registered bar. A time multiple of the brain's measured time would be
cheaper (solo races, half the gas) and legible, but a brain's time is a
distribution at eps 4 (B2's solo means ranged widely, §10.2), so "its
time" needs an on-chain measurement at posting (8+ races, seed-dependent
— a lucky measurement makes a harder ghost) or a poster-declared time
(then it is just a TIME_BAR). Recommendation: if BRAIN is ever
simplified, turn it into TIME_BAR at a multiple of the brain's MEDIAN of
>= 16 posting races, and publish that number; until measured, keep 8/8.

## 6. Exploits and guards

| Exploit | Guard | Residual |
|---|---|---|
| Curriculum author trains on the exact trial track | Registry `TrialInRungs` against the inherited trial id. `enroll` also rejects any rung whose CONTENT (keccak(w,h,tiles)) equals the trial (`TrialCopy`), which catches republished copies. | Near-copies (one tile changed, mirrored) are not detectable on-chain. The v2 fix is a generator-drawn trial (WorldRegistry header). |
| Train on a trial copy in ANOTHER world, then branch in | Only buds rooted directly from a PetNFT pet score (`fromPet`). | A pet's own brain is trained only on owner-set PocketGP content. |
| Copying another entry's tracks | Id reuse: the registry `NotPublisher` gate. Content reuse: a per-challenge ledger in which the first enroller owns the content, but an enroller who published it STRICTLY EARLIER on Workshop takes it over and disqualifies the copier (`copied`). A copied entry never scores (its buds still pay the IG — 2026-10-03: every entry's bud fee funds the IG). Family-draw rungs are public content and claim nothing. | If a copier wins BEFORE the original author enrols, the award stands. Authors should enrol right after registering. |
| The poster knows the trial first | Allowed by ruling. `creatorAdvantageWarning` discloses the publish-to-register gap. | The poster's head start in curriculum design is inherent to posting. |
| Grinding the luck tail with free retries | Trials stay free and unlimited for CERTIFICATION, but only a bud's first 3 ghost attempts SCORE. A re-bud for fresh scored attempts pays the IG fee, INTO THE POT, so grinding funds the prize. | The poster must still set a grind-proof bar. The #32 protocol measured 650 on W1-family tracks; other tracks are unmeasured. |
| Pre-simulating trial seeds | Two-phase trial; the bud is frozen before `blockhash(targetBlock)` is known. | A block proposer's influence over one blockhash. |
| Pulling fees from approved players | `onBud` is callable only by CommunityCampaign, with a reentrancy lock on both contracts. The fee asset is CDT or BYTES only. | — |
| Poster rugs entrants (raises the fee or owner cut after entries join) | Fee asset, amount, owner fee and scored attempts are immutable once posted. | The owner fee may be anything up to 100% (ruling), but it is visible before anyone buds. |
| Posting an unbeatable world to farm owner fees | The sanity band rejects PROVABLY impossible bars. Budders see the terms, the trial and (off-chain) its calibration before paying. | **Owner flag:** a hard-but-possible world with a high owner fee still farms fees. There is no deadline and no cap. |
| Selection bias in "fewest races" (many parallel buds, only the lucky one counts) | The IG fee per bud. | **Owner flag:** the alternative metric is cumulative entry races. |
| Unbeatable ghost / bar | TIME_BAR / SCRIPTED: a multiple < 1.00x of the best time is rejected (`InsaneMultiple`); BRAIN: the sanity band rejects impossible bars. | A merely brutal bar, or an unbeatable BRAIN ghost, locks its pot forever (no deadline, by ruling). |
| Sybil-farming community dailies | Community dailies never mint; they pay only from the world's own bud-fee pool, at most one bud fee per claim and 10% of the pool per day (§9). | A sybil moves value from past budders to itself, bounded per day. It creates no new tokens. |

## 7. Owner decisions flagged

1. **No owner-fee cap + no deadline** (both ruled): a poster can farm fees
   from a hard-but-possible world. The sanity band only removes the
   provably impossible.
2. **Locked pots**: an unbeatable world's pot never pays out (accepted per
   ruling).
3. ~~`scoredAttempts` default~~ RULED 2026-09-28: removed.
4. ~~Community-dailies payout formula~~ RULED 2026-09-28: the creator sets
   the parameters at creation (claimBps / claimCap / budgetBps).
5. ~~Community-dailies toggle~~ RULED 2026-09-28: terms fixed at creation,
   no toggle. ~~OPEN: post-win fee terms; entries inherit the open world's
   dailies~~ RULED 2026-09-28: each ENTRY chooses its own dailies; post-win
   buds pay the entry's dailies terms. ~~OPEN (flag): a won entry WITHOUT
   dailies charges nothing extra (default) vs the poster's owner share.~~
   RULED 2026-10-03: entries have no dailies; post-win buds pay the IG
   world's challenge daily, or the poster's owner share without one.
6. ~~BRAIN ghost pass rule~~ MEASURED 2026-09-28 (§10): 8/8 NO-CONTACT
   head-to-head wins + bar, eps 4 both (was an unmeasured 6/8 with contact).
   Owner to confirm k = 8 vs the k = 7 compromise and "not poster-set".
7. ~~SCRIPTED pass rule~~ MEASURED 2026-09-28 (§10), then SUPERSEDED the
   same day (§5b): a script is a multiple of its time, per race, solo.
8. **Mode worlds**: allowed. The calibration tool supports them via
   `_mode()`.
9. ~~GhostChallenge.sol~~ RETIRED 2026-09-28 (deleted).
10. **BRAIN time-multiple** (§5b flag): keep 8/8 head-to-head until a
    posting-time measurement of the brain's time is designed and measured.
11. **W2 single-rung memorizer hole** (§11.4): one-rung venturi memorizers
    certify W2 40/40 on 9 of 10 seeds; a geometry fix is not yet designed.
12. **Blank-NN luck tail on W1** (§11.3): only reachable if a blank NN pet
    ever becomes obtainable.

## 8. Follow-ups (files owned by other lanes)

**WorldCampaign.**
- Migrate `train`/`trial` onto `CampaignLib.trainCfg` / `trialCfg` /
  `raceScore` / `passesBar`.
- Point its free `eventTally` at `CampaignLib.eventTally`.
- This is a pure refactor with byte-identical cfgs, and it removes the
  lockstep copy.

**Deploy scripts** — DONE 2026-09-28 (script/DeployStack.sol, shared by
Deploy.s.sol and DeployMainnet.s.sol):
1. Deploy `CommunityCampaign(engine, worldRegistry, petNFT,
   worldCampaign)`. It takes no fee arguments.
2. Deploy `InvertedGhost(engine, worldRegistry, workshop, trackManager,
   petNFT, communityCampaign, worldCampaign, cdt, bytes, true /* BRAIN on
   */)`.
3. Deploy `CommunityLoops(engine, worldRegistry, communityCampaign, cdt,
   bytes)`.
4. Call `communityCampaign.setInvertedGhost(ig)` and
   `communityCampaign.setLoops(loops)`. Both are set-once and
   deployer-only.
5. Call `engine.setCaller(...)` for communityCampaign, ig (BRAIN clones)
   and loops (the daily race).

**Rules modules.**
- ~~Forward the world's pinned rules version~~ DONE 2026-09-28.
- ~~SCRIPTED~~ DONE 2026-09-28.

**WorldLoops.** Community dailies now live in `src/CommunityLoops.sol`
(§9). WorldLoops is untouched. Any future BYTES-minting surface for
community worlds still needs its own sybil gate (§2).

**WorldRegistry header.**
- It still says "has NO consumer yet", but WagerEscrow and now
  CommunityCampaign consume it.
- Doc fix only; left alone to keep this edit additive.

## 9. Community dailies: chosen at creation, fee- and deposit-funded (`src/CommunityLoops.sol`)

**The owner rulings (2026-09-27, revised 2026-09-28).** ANY community
world's creator (a normal world's creator, an IG ENTRY's author — an open
world has none) chooses DAILIES at creation, with
immutable `WorldRegistry.DailiesTerms`: fee asset (CDT or BYTES), bud fee,
owner share, and the payout parameters. Community worlds must never mint
BYTES: free, unlimited buds would make any faucet a sybil farm. So:

```
bud fee (measured receipt) -> ownerFeeBps (0..100%) to the world creator (pull: claimOwnerFee)
                           -> the rest into the world's DAILIES POT
fund(world, amount)        -> anyone may deposit into the pot (no cut)
daily achiever             <- a bounded slice of the pot (paid in claimDaily)
```

**Configuration.**
- `registerWorldFull(..., ModeSpec, DailiesTerms)` /
  ~~`registerEntryWorldFull(openWorldId, rungs, name, DailiesTerms)`~~
  (removed 2026-10-03); validated (`BadDailies`): asset 0/1, ownerFeeBps <= 100%, 1 <= claimBps
  <= budgetBps <= 100%. Disabled terms store all-zero.
  ~~`registerOpenWorldFull(..., ModeSpec, DailiesTerms)` accepts only
  DISABLED terms (an open world has no curriculum, so no daily).~~
  SUPERSEDED 2026-09-29: it accepts the CHALLENGE daily's terms (§9.2).
- ~~Each ENTRY world has its OWN terms, pot and owner-fee accrual~~
  SUPERSEDED 2026-10-03: `registry.dailiesWorld(entry)` is its OPEN world
  (every other world is its own); an entry's terms, pot, owner-fee accrual
  (to the poster) and daily are the IG world's challenge daily.
- CommunityCampaign calls `invertedGhost.onBud` first for entry worlds (the
  IG phase logic, §4 update) and `loops.onBud` for everything the IG does not
  handle; `loops.onBud` is a no-op without dailies or with a zero fee.

**The daily** (the WorldLoops `claimDaily` shape):
- One eval race of YOUR bud, on a rung rotated by the day index, with the
  world's ModeSpec.
- Achieved means a finish (racing) or ≥ 1 tallied event (EVENT_COUNT).
- The seed is a pure function of (world, day, track).
- The first achievement per wallet per world per day is paid.

**Payout formula (creator-chosen at creation):**
- The day's budget is set at the first achieving claim:
  `pot × budgetBps / 10_000`.
- Each achiever is paid `min(pot × claimBps / 10_000, claimCap (0 = none),
  budget remaining)` (`payoutFor(pot, claimBps, claimCap, budgetLeft)` is
  public pure). The 2026-09-27 formula = claimBps 100, claimCap = budFee,
  budgetBps 1_000.
- The pool decays geometrically and never empties in a day.
- The one-bud-fee cap means a sybil wallet (which paid a bud fee to get
  here) recovers at most one fee per day.
- Tests assert BYTES `totalSupply` is unchanged across the whole flow.

### 9.1 Dailies v2: today's maze, a daily ghost, a ghost tier (2026-09-28)

The v1 daily above was too easy. It raced one of the world's own
already-trained rungs, SOLO, and paid for a finish. `DailiesTerms` now also
fixes the daily RACE, at creation and immutably. The fields are appended,
so every existing terms struct still reads as the legacy daily.

**`maze` (a `DailyMazeSpec`).**
- A fresh maze is generated on-chain every day in the world's style:
  size 7..13, junction density, goo, boosts, and the world's own class tiles
  on or beside the driving line (crates, hurdles, item -> deposit, plots, one
  reserved class).
- Every placed class must be DECLARED in the world's
  `ModeSpec.tileClasses`. Carry tiles need `carryEnabled`, and an
  EVENT_COUNT world's tallied class must be on the maze. Otherwise the
  registration reverts with `BadDailies`.
- `WorldDailyMaze` rolls it once per DAILIES world per day from (space 2,
  world, day). The roll is permissionless through `CommunityLoops.rollDaily`
  or the first claim of the day.
- It must be solvable (addTrack's BFS) and pass the class-aware aliasing
  check (best of 6 seeds). An entry world races its open world's maze. If
  no valid maze exists that day, or `w == 0`, the daily falls back to the
  legacy rung rotation.

**`ghostKind`.**
- `DG_NONE` (0): solo daily, base tier only.
- `DG_WORLD` (1), OPEN worlds only since 2026-10-03 (entries carry no
  terms; it was entries-only before §9.3): the IG's posted BRAIN ghost
  (`ig.ghostTrialOf(openWorld)`). A TIME_BAR or SCRIPTED IG has no car, so
  the daily runs solo.
- `DG_BRAIN` (2): an exact frozen clone of one of the creator's community
  buds, taken ONCE (`snapshotDailyGhost`, creator-only, set-once, bound to
  the world's rules pin, id domain "CL.dghost"). Until it is taken, the
  daily runs solo.
- **No SCRIPTED daily ghost.** A script is track-specific and the track
  changes daily. A per-day BFS-generated script would be unbeatable with no
  contact (§10.3, S0) and a duel coin with contact (§10.2). The dailies race
  with contact, as the owner asked.

**The race.**
- Head-to-head, contact ON, D17 Lane Blotto, bud eps 4 vs ghost eps 3.
- Both duel brains are frozen: the shared ghost is never mutated, and
  retries replay identically.

**`ghostMultBps` (10_001..30_000 with a ghost, 0 without).**
- The GHOST tier (finish ahead of the ghost, or STRICTLY more events for
  EVENT_COUNT) pays the §9 formula with the slice AND `claimCap` scaled by
  `ghostMultBps`.
- It pays in total: claiming it after the base pays the difference
  (`tierPayoutFor(pot, claimBps, claimCap, mult, alreadyPaidToday,
  budgetLeft)`).
- Each tier is paid once per wallet per dailies world per day. Everything
  is still paid only from the pot; nothing is minted.
- With the 2026-09-27 cap (claimCap = budFee), a sybil wallet recovers at
  most `mult x budFee` per day.

Measured (test/CommunityDailyV2.t.sol, 7 tests):
- Pot 100_000, 1% per achiever, ghost 2x. The base pays 1_000. Then,
  against the snapshot ghost, the ghost tier pays 980: 2% of the now 99_000
  pot, minus the 1_000 already paid, for 1_980 in total. The next day the
  ghost tier alone pays 2%. BYTES supply is unchanged.
- The IG's BRAIN ghost as the daily ghost: an entry bud beats it and is paid
  1.5x from the ENTRY's own pot (per-entry dailies, registerEntryWorldFull).

Flags (DEV-NOTES "World + community dailies v2"):
- Difficulty is uncalibrated.
- ~~Contact-on duels are blank-brain coins.~~ Resolved: clones and buds
  inherit duel brains (§10 flag b), so the daily duel reflects trained skill.
- Items and plots are contested between the two cars.
- Same-day memorization: copy the maze into a private world, certify, then
  `budFromBud`.
- The maze spec is optional (`w == 0` keeps the easy daily). Should it be
  mandatory?

### 9.2 Campaign dailies split: solo daily + ghost WAGER (2026-09-29)

Owner ruling 2026-09-29, CAMPAIGN worlds (WorldLoops) only: the daily is two
separate things. `claimDaily` is SOLO on the shared, block-stable daily maze
and mints `dailyReward` once per wallet/world/day. The head-to-head ghost
race became a BYTES WAGER (`commitDailyWager` / `settleDailyWager`): the
stake (1..dailyReward) is burned at commit, the race is seeded by
`keccak(blockhash(target), player, world, day)` with the target block in the
future at commit (so the deterministic daily race cannot be pre-simulated
to bet only on winning SEEDS), settle is permissionless, a loss mints nothing
(a BYTES sink). One attempt per wallet/world/day. DEV-NOTES "Daily ghost wager".

**2026-10-03 (owner rulings, research/wager-house-edge.md):**
double-or-nothing — a win mints 2x stake (a max-stake win = 2x the daily
reward; no `+ dailyReward`), no per-world double budget, an aged-out target
is FORFEITED (a re-arm was a free reroll), and the older trial-track wager
(`challengeWorldGhost` / `settleWorldGhost`) followed the same model (no
decay, no reveal, one try a day) until it was RETIRED 2026-10-04; since then
the daily wager's track is drawn at settle (wager-house-edge.md §7). The simulation: rational certified
bettors burn BYTES on every world; pre-simulating and best-bud bettors do
not (the day's matchup is public at commit, only the seed is hidden).

**Community dailies are unchanged** (this section's §9.1 pot-paid base and
ghost tiers). Owners may want the wager model there too: a community ghost
tier is block-stable, so a player can simulate the day's head-to-head
off-chain and only claim when it pays — harmless while it is capped by
`ghostMultBps x claimCap` and paid from the pot, but a wager-style
future-blockhash seed would make the ghost tier a real bet. Not changed
(ruling: keep community dailies as they are).

### 9.3 Challenge dailies + creator options (owner rulings 2026-09-29)

**1. Challenge (open / IG) worlds get dailies.** `registerOpenWorldFull`
takes the open world's `DailiesTerms` (it used to revert). This is the
CHALLENGE daily, shared by the whole challenge:
- **Who plays.** Any player, with a bud from ANY entry world whose parent is
  this open world: `CommunityLoops.claimChallengeDaily(openWorld, entry,
  slot)`. The entry need not be enrolled. `claimDaily(openWorld, …)` reverts
  `OpenWorld`; a bud from a world that is not an entry of this open world
  reverts `NotEntryOf`.
- **The race.** A fresh maze per day in the challenge's style (the open
  world's `DailiesTerms.maze`, tile classes validated against the OPEN
  world's ModeSpec, the entries' spec by inheritance). The maze is REQUIRED
  (`w != 0`): an open world has no rungs to fall back on. A day with no
  valid maze (all 6 candidates fail) has no challenge daily (`NoDailyMaze`).
- **The ghost.** `DG_WORLD` on an open world = its OWN posted BRAIN ghost,
  head-to-head with the ghost tier. A TIME_BAR / SCRIPTED / unposted IG
  has no car to race a new maze each day, so the daily runs solo (base tier
  only), the same rule as an entry's `DG_WORLD`. `DG_BRAIN` (the poster's
  snapshot) and `DG_NONE` work as on any world.
- **The pot.** The open world's own dailies pot, permissionlessly fundable
  (`fund(openWorld, amt)`). The owner fee accrues to the world's creator,
  who is the IG poster (`postChallenge` is creator-only).
- **Fee flow (2026-10-03).** Live: EVERY entry's bud fee goes to the winner
  pot (+ the poster's IG owner fee). Won: every entry bud pays THIS daily's
  bud fee (owner share to the poster + this pot), or only the poster's IG
  owner share if the poster chose no dailies.
- ~~**DECISION (flag): no bud-fee share reaches the challenge daily's pot.**~~
  SUPERSEDED 2026-10-03 (an open world's terms may carry a bud fee and owner
  share; they are charged on entry buds after the win). History:
  It is funded by deposits only. So an open world's terms must have
  `budFee == 0` and `ownerFeeBps == 0` (`BadDailies` otherwise): no bud is
  ever made in an open world, so neither could ever be charged, and an
  inert owner share would mislead. If the owner wants a share, the smallest
  change: add a `challengeShareBps` to the IG `Terms` (InvertedGhost.onBud
  splits it to `loops.fund`), and the poster's cut follows `ownerFeeBps`
  through `claimOwnerFee`, which already resolves the open world's creator.
- **Ledger.** Once per tier per wallet per day on the OPEN world's ledger
  (`dailyClaimed[day][openWorld][wallet]`), whichever entry's bud raced it.
  ~~This is independent of every entry's own daily~~ (2026-10-03: entries
  have none; `claimDaily(entry)` is this daily, on this ledger).

**2. Creator options for community dailies.** Both are chosen at creation,
immutable, and appended to `DailiesTerms` as additive fields. Campaign
dailies (WorldLoops) get NEITHER; they stay simply earnable.

(a) **Time target** (`targetMultBps`: 0 = off, else 10_000..50_000).
- The BASE tier only counts if the bud finishes within `ceil(optimalTicks
  × targetMultBps / 10_000)` ticks. `optimalTicks` is
  `CampaignLib.optimalTicks` on the day's rolled track, from its slowest
  start.
- It is computed once per (day, dailies world) and cached
  (`dailyTargetOf`). Every timed run emits `DailyTimed(player, world, day,
  ticks, targetTicks)`, with ticks = 0 for a DNF.
- A finish outside the target is NOT achieved: no base payout and no
  leaderboard entry.
- **Decision (flag): the ghost tier is its own bar.** Beating the ghost pays
  the ghost tier whatever the time. Head-to-head contact slows both cars, so
  gating the ghost tier on a solo-optimal target would double-penalize it.
- **EVENT_COUNT worlds: disallowed** (`BadDailies`). The race runs to
  `maxTicks`, so there is no finish time to target. An event-count target
  ("≥ k events") is the natural follow-up; the base tier (≥ 1 event) is
  already an event target of 1.
- On hurdle mazes `optimalTicks` is an upper bound (jump shortcuts), so the
  target is lenient there, never impossible.

(b) **Leaderboard ADD-ON** (`lbShareBps` 1..5_000, `lbTopN` 1..10; both 0 =
off). It sits ON TOP of the flat daily and never replaces it:
- At the day's first achiever, the day's budget is fixed as before (`pot ×
  budgetBps`). `lbShareBps` of it is carved OUT of the pot into the day's
  leaderboard reserve. The flat daily keeps paying achievers from the rest
  (its slice is taken from the post-carve pot). The 50% cap guarantees the
  flat daily keeps at least half the day's budget.
- Every achieving run, re-runs included, enters the wallet's best finish
  time for the day. A re-run only counts if it improves the best time.
- **Storage is bounded.** Per (day, world) the contract keeps only the
  DISTINCT times that can still reach the top N (fewer than N wallets
  strictly ahead), with a wallet count on each: at most N entries. A time's
  "wallets ahead" count never decreases, so a pruned time can never
  re-enter.
- **Split.** The reserve is N equal places. Wallets tied on a time split the
  places their group covers, and a tie straddling the cut shares the places
  that remain (`lbShareOf`). Worked example (test): top 3, reserve 9_000,
  times 25 / 30 / 30 / 30 / 40 → 3_000 / 2_000 / 2_000 / 2_000 / 0.
- **Payout.** Pull after the day closes (`claimLeaderboard(world, day)`).
  After `LB_CLAIM_DAYS` (7), anyone may `sweepLeaderboard(world, day)`: the
  unclaimed reserve (unfilled places, rounding dust, unclaimed shares) rolls
  back into the pot, and later claims revert `Swept`.
- EVENT_COUNT worlds: disallowed (there is no finish time to rank).
- **Future work (not built, owner note):** per-ELO-bracket boards ("top 3 of
  each rating band"). This needs a rating source per bud, and the bounded
  board generalizes to one board per bracket.

**Tests.** `test/ChallengeDaily.t.sol` has 7 tests, using NN buds of the
Genesis founder brains (kind 2) raised on the day's maze:
- open-world terms are validated;
- the challenge daily is claimed from any entry vs the IG BRAIN ghost
  (achieved and beat it: 1.5× paid from the open world's pot; the second
  entry's bud gets 0 the same day; the entry's own daily is separate);
- solo without a BRAIN ghost;
- the time target gates the base tier (targets 40 and 8 ticks = ceil(8 ×
  5.0) and ceil(8 × 1.0); the bud ran 8);
- option validation;
- the leaderboard on top of the flat daily (carve 2_000 of a 10_000 budget,
  flat pay from the rest, claim, sweep);
- tie and prune math, with exact times.

Also:
- `test/IGPhase.t.sol`
  `test_challenge_daily_pot_is_deposit_only_in_both_phases`;
- the flipped `test/CommunityDailyV2.t.sol` assertion: open-world dailies
  are accepted with a maze;
- `test/CommunityLoops.t.sol`: `claimDaily(openWorld)` now reverts
  `OpenWorld`.

The flows use a 7×7 60%-open "sprint" maze. Measured along the way, a
difficulty signal for the owner's calibration flag: with the 11×11
Movement style, NN founder buds raised on the day's maze (96 races, then up
to 8 × 32 more between retries) finished only 2 of 4 world-days. The
finished-but-too-slow branch of the target is exercised only through the
DNF case and the demo; no Foundry test pins a finish slower than the target.

**Sizes** (runtime, EIP-170 24,576): WorldRegistry 20,401 → 22,315;
CommunityLoops 15,145 → 22,225. Headroom is now about 2.2k each; flag this
for the lanes also growing these files.

## 10. Head-to-head ghost pass rule: MEASURED (2026-09-28)

Owner ask: the BRAIN and SCRIPTED ghosts certified a challenger with an
UNMEASURED rule (win >= 6 of 8 head-to-head races AND meet the bar, both at
eps 4). Harness: `test/GhostPassRuleSim.t.sol` (sims profile).

### 10.1 Pre-registration (written BEFORE the grind ran)

**Setup.** W1 ladder family (ROOKIE, 1J, 3J, six 6-8J ladders; trial = the
never-trained 7J ladder "0x21", BFS par 52), bar 650 / DNF 100 / 100 ticks
(WorldCampaign's measured W1 bar), tabular brains, the live ghost-trial cfg
(`CampaignLib.ghostTrialCfg`: eps 4 both, Lane Blotto contention duels,
noLearnMask 3), 8 races per attempt seeded `base + r*977` as in
`CommunityCampaign._ghostRace`. Arms x 5 seeds x 40 attempts: BLIND
(untrained), MEMORIZER (4800 races on one 8J rung only), INTENDED (the
W5DeliverySim tabular-star curriculum), ORACLE (2400 races on the trial).
Ghosts: B0 BRAIN untrained, B1 BRAIN mid (prelude + 400 pool races), B2 BRAIN
strong (full INTENDED protocol, own walk), B3 BRAIN oracle (trained on the
trial — the poster knows it), B4 = B2 at ghost eps 0, S0 SCRIPTED BFS
time-optimal (33 ticks), S1 SCRIPTED speed-1 path (54 ticks, par 52), S2 =
S0's path + an adversarial duel stream (split 5 forever).

**Read from code before running (not a prediction):** `BrainStore.
breedBrains` copied only the movement brain, never `rpsQ`/`blotQ` (changed
after this measurement, owner ruling 2026-09-28 — flag (b) in §10.5; the
sim's pets never duel, so their buds' duel brains are still blank). Every bud
and every frozen clone therefore has a BLANK duel brain; community training
is solo; the ghost trial sets noLearnMask 3. A bud's duel play is uniform
random forever, and so is a BRAIN ghost's. The sim asserts the blank brain.

**Predictions.**
- P1 (the bar is the grind-proofing): WITH the bar, BLIND and MEMORIZER pass
  0/200 attempts against every ghost at every k in 4..8.
- P2 (the ghost alone is not): WITHOUT the bar, MEMORIZER passes > 0 against
  B0 and S1 at k = 6.
- P3 (unbeatable posts exist): against B3 and S0, INTENDED passes <= 5% of
  attempts at k = 6 with the bar.
- P4 (duel stream matters): S2 lowers the INTENDED arm's race-win rate
  versus S0 by >= 20 points.
- (Not a prediction: the duel-exploitation pilot, `test_duel_exploit`, ran
  BEFORE this was written, so its result is reported in 10.2 as observed.)

**Acceptance rule for a recommendation (per ghost kind).** Pick the
SMALLEST k (N = 8) such that (i) with the bar, BLIND and MEMORIZER pass
0/200 against every ghost of that kind, and (ii) INTENDED passes >= 90% of
attempts against the weakest ghost of that kind (B0 / S1). If (i) holds for
every k, the head-to-head count adds no grind-proofing and the rule is
chosen for what it certifies: "strictly better than the ghost". Alternative
N are evaluated from the same logged races (per-race data; binomial model
checked against the empirical N = 8 grid).

**Pre-registration addendum (written after the contact grind, BEFORE the
no-contact variant ran).** The contact grind (10.2) showed the scripted
ghost's race is decided by the start-cell duel. Variant NC: the same grind
with `cfg.noContactTiles = 255` (no contention anywhere — a true
non-colliding "ghost car"). Predictions:
- NC1: zero duels in every race; S2 results identical to S0.
- NC2: against S0 (33 ticks) no arm wins a race (the best bud finish seen
  solo is ~36 ticks): 0/200 for every arm and k.
- NC3: against S1 (54 ticks) INTENDED wins >= 90% of races and passes >= 90%
  of attempts at k = 6 with the bar.
- NC4: against BRAIN ghosts INTENDED's race-win rate stays within 10 points
  of its contact value (B2: 66.6%).

### 10.2 Results — the old rule (CONTACT, 6/8 + bar)

Run: `test_seed0..4` (5 x ~80 G gas, 9 min wall on 4 cores). Passes are of
200 attempts (5 seeds x 40); "k" = races the bud must win of 8.

Solo context (no ghost; the same arms at bar 650): BLIND 0/40 every seed;
INTENDED 40/40 every seed (means 362-623); MEMORIZER per seed 0, **40, 16**,
0, 0; ORACLE per seed 40, 39, 0, 40, 0 (2400 cold races on the trial do not
always learn it). So on this trial two of five tabular single-rung
memorizers GENERALIZE and pass the solo bar, and two cold oracles fail it.
(The W1 650 bar was measured grind-proof with NN kind-2 memorizers, #32; for
tabular brains on this trial it is not. This is a bar finding, not a ghost
finding.) Ghost solo means: B0 1000, B1 487, B2 552, B3 843 (the cold
oracle ghost is WEAK), B4 501; scripts S0 33 ticks, S1 54 ticks.

| Ghost | arm | race-win % | passes, bar, k=4..8 | passes, NO bar, k=4..8 |
|---|---|---|---|---|
| B0 untrained | BLIND | 50.8 | 0 0 0 0 0 | 127 75 34 8 2 |
| | MEMORIZER | 100 | 54 54 54 54 54 | 200 x5 |
| | INTENDED | 100 | 200 x5 | 200 x5 |
| B1 mid | MEMORIZER | 19.2 | 27 15 5 2 0 | 34 15 5 2 0 |
| | INTENDED | 66.5 | 156 123 87 72 44 | same |
| B2 strong | MEMORIZER | 21.0 | 36 23 16 6 0 | 44 23 16 6 0 |
| | INTENDED | 66.6 | 157 124 91 72 44 | same |
| | ORACLE | 44.8 | 101 86 75 56 25 | 102 86 75 56 25 |
| B3 oracle-ghost | INTENDED | 90.4 | 200 199 187 165 95 | same |
| B4 strong, eps 0 | INTENDED | 49.2 | 85 79 75 66 44 | same |
| S0 optimal script | MEMORIZER | 54.2 | 42 28 15 7 1 | 143 94 43 11 2 |
| | INTENDED | 53.9 | 142 91 42 12 1 | 143 92 42 12 1 |
| | ORACLE | 51.8 | 81 51 18 8 4 | 138 84 25 9 4 |
| S1 mediocre script | MEMORIZER | 65.9 | 56 56 55 48 28 | 159 136 93 60 28 |
| | INTENDED | 96.2 | 199 199 197 191 152 | 200 200 197 191 152 |
| S2 optimal + adversarial stream | every arm | 0-3.1 | 0 everywhere | 0 everywhere |

BLIND passes 0/200 with the bar against every ghost at every k (and 0 without
it against every ghost but B0).

**What the grind shows (contact rule).**
1. **The bar does all the grind-proofing.** With the bar, every arm-seed
   that fails the SOLO bar (BLIND x5, MEMORIZER seeds 0/3/4, ORACLE seeds
   2/4) passed 0/40 against every ghost at every k. Every memorizer pass
   above comes from the two generalizing seeds. Without the bar, a blind car
   beats an untrained BRAIN ghost 6/8 in 37.5% of attempts, and a memorizer
   beats it 8/8 every time. **P1 refuted as written** (the memorizer arm
   contains solo-bar passers); **P2 confirmed**, and more strongly than
   predicted (even BLIND passes).
2. **A scripted ghost's race is decided by the start-cell duel.** Both cars
   start on one cell, so the first move is a contention. Against S0 the bud
   won the race in 100% of races where it won most duels and **0%** where it
   lost them (n = 854 / 688). A lost duel holds the script one tick, and a
   fixed script that is one tick out of phase walks into walls and DNFs. The
   outcome is a per-race coin (~54% win) for EVERY finishing arm: the
   MEMORIZER (54.2%) = INTENDED (53.9%) = ORACLE (51.8%). The k-of-8 count
   measured duel luck, not skill.
3. **An authored duel stream makes a script unbeatable.** S2 is S0 plus a
   stream of split 5 (3,1,2), the best response to uniform play. It won 97%
   of duels and 0 of 800 attempts passed, for every arm, at every k, with or
   without the bar. A blank duel brain plays uniformly at random, so no
   challenger can adapt. **P4 confirmed** (race-win 54% -> 3%). **P3:**
   refuted for B3 (the cold oracle ghost is weak: INTENDED 187/200) and
   confirmed-by-luck for S0 (91/200 at k=6: beatable only through duel
   coins).
4. **BRAIN ghosts: duels are blank-vs-blank coins.** Bud duel-win was 47-51%
   everywhere. Duels still swing races (INTENDED vs B2: 83% race-win when it
   won the duels, 51% when it lost them), so contact adds unbiased noise.
5. **Ghost nerves matter.** The same brain at eps 0 (B4) instead of eps 4
   (B2) cuts INTENDED's race-win from 66.6% to 49.2%. Its advertised solo
   strength would then not describe the ghost the challengers face.
6. **Duel exploitation of a fixed script** (`test_duel_exploit`, pure
   QRulesV1Duel, Lane Blotto; it ran before 10.1 was written). On the live
   path it is IMPOSSIBLE: bud duel brains are blank and never learn (the
   blank-brain assertion held for all 20 buds). A blank brain wins 40/2000
   duels against the constant-5 stream (2%) and 1085/2000 against the default
   rotation (54%). Counterfactually, a LEARNING brain wins 23-25 of its first
   25 duels against either stream and 24-25/25 thereafter. It learns within
   1-2 duels (alpha 0.25 per round, 3+ rounds per duel), because the
   rotation is fully predictable from the last split and a constant is
   countered by split 6 (4,2,0). A fixed script's stream can never survive a
   learner, and it cannot be beaten by a non-learner.

### 10.3 The no-contact variant (the "ghost car")

Run: `test_nc_seed0..4` (`noContactTiles = 255`: no contention anywhere).

**NC1-NC4 all confirmed.** There were 0 duels in 51,200 races, and S2
matched S0. Against S0, no arm passed an attempt: INTENDED won 2 of 1600
races. Against S1, INTENDED won 93.9% of races and passed 194/200 at k=6
with the bar. Against B2, INTENDED's race-win was 65.8% (contact: 66.6%).

| Ghost | arm | race-win % | passes, bar, k=4..8 |
|---|---|---|---|
| B0 | INTENDED / MEMORIZER / BLIND | 99.9 / 100 / 51.1 | 200x4 199 / 58 x5 / 0 |
| B1 mid | INTENDED / ORACLE / MEMORIZER | 66.7 / 45.4 / 19.8 | 151 127 93 70 41 / 94 85 77 59 34 / 34 20 6 0 0 |
| B2 strong | INTENDED / ORACLE / MEMORIZER | 65.8 / 44.0 / 20.7 | 149 115 90 73 45 / 94 84 75 54 27 / 38 21 13 3 0 |
| B3 oracle-ghost | INTENDED | 90.5 | 200 199 189 162 98 |
| B4 eps 0 | INTENDED | 43.6 | 79 78 76 66 38 |
| S0 = S2 | every arm | <= 0.1 | 0 everywhere |
| S1 mediocre | INTENDED / ORACLE / MEMORIZER | 93.9 / 56.6 / 31.1 | 199 199 194 179 131 / 120 119 110 96 62 / 57 52 44 40 29 |

Without contact, a scripted ghost is exactly a deterministic time: the bud
wins a race iff it finishes before the script's validated `ghostTicks` (a
dead heat breaks on the seeded tie). The contact effect on the MEMORIZER vs
S1 (66% race-win with contact, 31% without) was derailing, not racing.

### 10.4 The k window (grind-proof reading, from the logged races)

With free, unlimited attempts, the question for k is not whether a luck arm
passes (the bar already stops them). It is whether "certified" still means
"beats the ghost": a bar-passing bud that loses most races to the ghost
should not grind through. The analysis takes the bar-eligible bud/ghost
pairs (solo >= 20/40) and splits them by race-win against that ghost: WEAK
< 50% (29 pairs under no contact), STRONG >= 75% (39 pairs). It then
bootstraps each pair's 320 races into attempts of N (the empirical N = 8
grid agrees; `scripts/ghost-pass-rule-analyze.py`).

| N | k | WEAK: worst P(pass) per attempt | WEAK: worst P(pass within 40) | STRONG: mean P per attempt | STRONG: worst P (expected attempts) |
|---|---|---|---|---|---|
| 8 | 6 (old) | 12.5% | 99.5% | 95.3% | 75% (1.3) |
| 8 | 7 | 3.1% | 72% | 84.7% | 44% (2.3) |
| **8** | **8** | **0.43%** | **16%** | **61.3%** | **15% (6.8)** |
| 12 | 11 | 0.30% | 11% | 75.1% | 22% (4.5) |
| 16 | 14 | 0.13% | 5% | 81.8% | 29% (3.4) |
| 16 | 15 | 0.03% | 1.3% | 67.3% | 12% (8.6) |

The contact data gives the same picture: 6/8 leaks 12.8% per attempt, and
8/8 leaks 0.37%. Empirically, under no contact, no WEAK pair passed at
k = 8 in its 40 attempts (0/29). At k = 6, 6 of 29 did, and at k = 7, 3 did.

**Cost of N.** Eight head-to-head races on this 7 x 53 trial cost about
42 M gas (5.2 M each), so N = 16 would double an already block-sized settle.
14/16 beats 8/8 on both sides of the table, but it is priced out for now.

### 10.5 Recommendation (applied in code)

**Both head-to-head kinds (BRAIN and SCRIPTED):**
- **No contact**, via `CampaignLib.ghostTrialCfg` with `noContactTiles` set
  to `GHOST_NO_CONTACT_TILES = 255`. The ghost becomes a true non-colliding
  ghost car.
  - It removes the duel lottery. A script can no longer be derailed, and an
    authored stream can no longer lock the pot.
  - It makes BRAIN results independent of blank-vs-blank coins.
  - It makes SCRIPTED an honest, advertised time: `scriptedGhostTicks`.
  - It also neutralizes any future change that lets duel brains be
    inherited. A BRAIN ghost would otherwise carry the poster's trained duel
    brain against blank buds.
- **k = 8 of N = 8** (`GHOST_WINS_NEEDED` 6 -> 8), measured in 10.4. This is
  the strict edge of the measured gap, matching the 2026-09-05 TRIAL-BAR
  ruling.
  - Buds that clearly beat the ghost (>= 75% race-win) pass 61% of attempts
    on average; the worst such pair needs about 7 free attempts.
  - A bar-passing bud that loses to the ghost leaks at <= 0.43% per attempt.
- **The bar stays mandatory.** Without it, BLIND beats an untrained ghost
  and memorizers beat every weak ghost.
- **Equal nerves, eps 4 both.** Unchanged. An eps-0 ghost is a different,
  harder ghost (49% vs 67% race-win).

**Not poster-set.** The poster already has two dials: the ghost itself
(which brain or script, and so its strength and time) and the bar (from the
TIME_BAR calibration bands). The number of wins is what makes "beat the
ghost" true. Below 8 of 8, a bud that LOSES to the ghost certifies within 40
free attempts (72% at 7/8, 99.5% at 6/8). If the owner wants poster choice
anyway, the only defensible band is {7, 8}.

**Poster calibration.** Scripted and BRAIN ghosts should be calibrated the
same way as TIME_BAR bars. Run `test/GhostPassRuleSim.t.sol` with the
poster's own ghost in place of B0-S2 (or `CalibrateTrialSim` against
`scriptedGhostTicks * 10` for a script: under no contact a script is a
per-race time bar). A ghost that INTENDED cannot beat, like S0 here, locks
the pot forever. That is already the accepted "unbeatable ghost" residual in
section 6. Under no contact it is at least visible up front, as a time.

> **SUPERSEDED for SCRIPTED (2026-09-28, §5b):** a scripted ghost is now a
> multiple of its validated time, scored per race over 8 SOLO races — at
> 1.00x the same "8/8 against a no-contact ghost of that time", without
> racing the script. The rule below now applies to BRAIN ghosts only.

**Deviation from the pre-registration (declared).**
- Criterion (i) is satisfied by the BAR at every k once the two solo-bar
  generalizing memorizer seeds are excluded, and fails at every k with
  them. So the pre-registered "smallest k" rule selects nothing.
- k = 8 was then chosen with the 10.4 window, a criterion defined after the
  contact results.
- Criterion (ii) (INTENDED >= 90% per attempt against the weakest ghost) is
  met at k = 8 against B0 (199/200). Against S1 it is NOT met: 131/200 =
  65.5%. Every INTENDED seed still passes S1 within its 40 attempts (13-40
  of 40).
- k = 7 is the compromise if the owner weights (ii): 179/200 against S1,
  with a WEAK leak of 72% within 40 attempts.

**Owner flags.**
- (a) The W1 650 bar is not grind-proof for TABULAR single-rung memorizers
  on this trial (2 of 5 seeds pass solo).
- (b) ~~Duel brains are never copied by `breedBrains`, so every bud, ghost
  clone and WagerEscrow frozen clone duels with a blank brain~~ RULED +
  APPLIED 2026-09-28 ("buds and clones copy duel brains too"):
  `BrainStore._inheritDuel` — an exact clone copies both duel brains
  byte-exact; a bud takes each of the 13 duel rows from parent A or B by a
  seeded coin, with the movement brain's mutation; the young-brain discount
  (`inheritPct`) is not applied to duel rows (FLAGGED) and the win/loss/draw
  record is not inherited. The WagerEscrow bracket tie-break now reflects
  trained duel skill (`test_tie_break_reflects_trained_duel_skill`: a
  Blotto-trained clone wins 14/16 tie-breaks vs a blank one; blank vs blank
  7/16). The ghost trial is unaffected: it is no-contact (no duel occurs),
  which is exactly what keeps a BRAIN ghost's inherited trained duel brain
  out of the trial. (The measurement above ran before the change; its buds'
  parents never dueled, so their duel brains were blank either way.)
- (c) An optimal script (S0) is unbeatable under no contact (as it was, up
  to duel luck, before). This is the "unbeatable ghost" residual; a poster
  can disclose or avoid it with the calibration.

Code (2026-09-28):
- `src/CampaignLib.sol`: `GHOST_NO_CONTACT_TILES`; `ghostTrialCfg` sets
  `noContactTiles`.
- `src/CommunityCampaign.sol`: `GHOST_WINS_NEEDED = 8`.
- `test/IGScripted.t.sol`: `test_ghost_trial_is_no_contact`. The duel-stream
  test now pins the engine mechanism with contact explicitly on.
- Contract sizes: CommunityCampaign 14,402 B, InvertedGhost 13,958 B.

## 11. W1 Trial luck-proofing (owner ruling 2026-09-28, MEASURED)

Ruling: "luck-proof W1's 650 bar" — §10 found 2 of 5 single-rung tabular
memorizers passing the W1 Trial solo. Harness: `test/W1TrialGrindSim.t.sol`
(sims profile), the #32 grind on the W1 world AS REGISTERED
(`WorldBuilder.build`: 11 rungs incl. the two venturi M4 rungs; the exact
WorldCampaign trial cfg — 8 races, eps 4, DNF 100, 100 ticks, seeds
`base + r*977`), every arm raised once per seed and ground 40 times on
every candidate trial.

### 11.1 Pre-registration (written before the first grind)

- Arms: BLIND; MEMORIZER on ONE rung, the adversary's choice (3J, pool 6J,
  7J, 8J, venturi A, ROOKIE; 4800 races tabular / 2400 NN); INTENDED (the
  registered curriculum: ROOKIE 360 / 1J 360 / 3J 1200 gated, then the 8
  later rungs round-robin to an all-finish gate, <= 4800, <= 2 imprints);
  GENESIS (5 buds — `CampaignLib.bud` — of each founder line in
  `script/data/genesis-stars.json`). Tabular >= 5 seeds (ran 8), NN kind 2
  (the Genesis kind) as many as affordable.
- PASS for a (trial, bar): (i) BLIND and every MEMORIZER arm pass 0/40 on
  every seed; (ii) INTENDED certifies reliably: every gate-passing seed
  passes >= 1/40, aggregate >= 90%; (iii) desired: the ladder founder's
  buds keep certifying (the Genesis product path).
- Bar rule: the strict edge of the measured gap (2026-09-05 ruling), rounded
  to a round number inside it.
- Predictions: on the bare ladder some ladder memorizers pass 650 and no bar
  separates; on a trial needing >= 2 rung families, ladder memorizers fail.

### 11.2 Why the bare ladder cannot be luck-proofed by a bar

A tabular state is 4 look-ahead flags. The old W1 trial (the 7J ladder
0x21) uses 12 states and ANY single >= 3J ladder rung contains all 12
(static vocabulary check), so memorization transfers by construction.
Measured (tabular, 8 seeds x 40, bar 650; passes per seed):

| arm | old trial T0 | seeds certifying |
|---|---|---|
| MEM 3J | 40 40 40 39 0 0 40 0 | 5/8 |
| MEM 6J / 7J / 8J | 4/8, 3/8, 4/8 seeds (40/40 each, 8J one at 17) | |
| MEM venturi / ROOKIE / BLIND | 0 | 0/8 |
| INTENDED | 40 40 40 40 40 0 0 40 | 6/8 |

Memorizer best mean 368 < INTENDED worst certifying mean 627: no bar
separates them (pre-registered prediction confirmed).

### 11.3 Geometry: candidates and measurement

Round 1 (tabular, 4 seeds): horizontal JOGS between ladder segments (T1,
T3, T5) and GOO junction rows (T2) killed the memorizers AND the
curriculum (INTENDED 97-100% DNF): a jog junction is a local state that
ladder-raised brains resolve inconsistently (they never use the junction
centre), so it traps. Rejected.

Round 2 was screened OFFLINE before any grind: `test_dump*` dumps every
seen tabular Q row of 8 seeds x 8 arms; a Python emulator of the engine's
movement + eps-4 choice replays each policy on candidate grids. It showed
the only 8/8-consistent non-ladder states the curriculum teaches are the
ROOKIE/venturi corridor states (walls above+below, road left+right ->
RIGHT; goo behind -> RIGHT), which no ladder contains. Hence the LEAD-IN
LADDER (`WorldBuilder.buildLeadLadder(7, 0x21, L)`): the start at the west
end of an L-cell corridor on row 1 (goo behind the start), a drop into the
unchanged 0x21 ladder. Measured on chain (8 tabular seeds x 40):

| arm | T6 (L = 4) passes/40 at 700 | best / worst mean |
|---|---|---|
| INTENDED | 40 40 40 40 40 40 0 40 | 403 / 661 (certifying seeds) |
| MEM 3J / 6J / 7J / 8J / venturi / ROOKIE (48 brains) | 0 everywhere (<= 800) | best 803; DNF 92-100% |
| BLIND | 0 | 1000 |
| GENESIS ladder founder, 5 buds | 39 40 40 40 40 (650: 39 40 39 39 36) | 511 / 715 |
| GENESIS ring / balanced | 0 (as on the old trial) | |

T7 (L = 7) separates too (memorizer best 867) but costs the curriculum
more (INTENDED at 650: 39/40 on one more seed; founder 33-39/40), so T6.
The one failing INTENDED seed (6) fails the OLD trial as well (DNF 61%) —
the weak all-finish gate, not the geometry; on T6 seed 5 (which failed the
old trial) certifies.

**Decision (applied):** W1 Trial = `buildLeadLadder(tm, 7, 0x21, 4)`
(9 x 54, time-optimal 37 ticks vs 33), bar **700** / DNF 100 / engine
ticks (`WorldBuilder.W1_TRIAL_BAR_X10`, registered via `registerWorldFull`;
`WorldCampaign.TRIAL_BAR_X10` 650 is unchanged for other callers). The gap
is (661, 803); 700 is its strict edge rounded up so the Genesis ladder
founder keeps 199/200 (at 650 it drops to 193/200). Criteria: (i) met
(0/1920 memorizer attempts, BLIND 0); (ii) met for 7/8 seeds, aggregate
280/320 = 87.5% — BELOW the pre-registered 90% because of seed 6, which
fails the old trial too (declared deviation); (iii) met.

**NN kind 2 (the Genesis kind; 5 seeds x 40).** Blank NN arms do not
learn W1 under this protocol (INTENDED 67% DNF on the old trial, 94% on
T6; 0-1 passes of 200 on either), so the NN measurement is a
counterfactual: a BLANK NN pet is not obtainable on the product path
(`createPet` hatches tabular; NN pets come only from Genesis / breeding,
i.e. from certified stock — measured above as the GENESIS arm). The blank
NN memorizers: 8J never certifies; 3J grinds a luck tail — at bar 700,
8/200 attempts on the old trial (4 of 5 seeds) vs 1/200 on T6 (1 seed;
median mean 1000, DNF 78% vs 50%); at 650, 2/200 vs 1/200. **Owner
flag:** the geometry closes the TABULAR hole (the createPet path) and cuts
the blank-NN tail 8x, but NN generalizes across the lead-in, so a blank-NN
3J memorizer is not strictly 0 — no current product path produces one.

### 11.4 W2-W6 spot-check

- **W2 Venturi (bar 600): same hole, worse.** Tabular memorizers trained
  only on ONE W2 rung (venturi 0x0A / 0x2D, 4800 races) grind the W2
  trial (venturi 0x0C) at 40/40 on 4/5 and 5/5 seeds (means 200-238 — the
  curriculum's own level; the Q-emulator agrees: the venturi family is one
  ~18-state vocabulary). No bar can separate; a geometry fix needs the
  §11.3 method on the venturi family. NOT fixed (not cheap) — owner flag.
- W3 Jumping / W4 Shooting: measured against movement-only promoted pets
  (ungrindable), never against a single-hurdle/-crate-rung memorizer
  (kind-3 NN, expensive) — unmeasured.
- W5 Delivery: measured, MEMORIZER (R0-only) max 7 vs bar 12, 0/40 — OK.
- W6 Farm: known hole (coop-farming.md: "a one-lane memorizer passes like
  an intended bud") — unchanged.

## 12. The probe-gated curriculum on community + IG-entry worlds (owner ruling 2026-10-03 B)

**Ruling.** "Do these entries have in place a way to reduce overtraining,
similar to how we have rungs set in the campaign? If not then that becomes an
aspect we are forcing each entry to simulate for no reason." They did not:
`CommunityCampaign.train` was ungated (any rung, any count, full TD;
research/design-vs-implementation.md item 14), so every entrant would have had
to rediscover the measured NN training procedure (stop rule, rehearsal, alpha
drop) by trial and error.

**Mechanism (code, this lane).**
- `src/FamilyTracks.sol` (new): the campaign's track FAMILIES as public on-chain
  content — `draw(family, kind, seed)` registers one draw (cached; FLOW / SPEED
  / HURDLE / CRATE = `FlowTracks.tiles(kind, seed)`, DELIVERY / FARM kind 0 =
  `WorldFamilyGen.generate`; integration 2026-10-04: DELIVERY also takes the
  W5 flow kinds DSLOW 22 / DLANE 23 / DTRIAL 24 and FARM the W6 kinds FFIELD
  25 / FTRIAL 26, drawn as `FlowTracks.tiles(kind, seed)` — campaign-trials.md
  §23-§24), `buildPool(family, kind)` the family's canonical
  PROBE POOL (the first 8 tile-distinct draws from seed 100 — the campaign's
  `PROBE_SEED0` / `PROBE_POOL` rule), built once and shared by every world.
- `WorldRegistry`: a RUNG may be a FamilyTracks draw (public content, no
  author) instead of the registrant's own Workshop track (`setFamilyTracks`,
  set-once by the deployer). Trials stay Workshop tracks.
- `CommunityCampaign.armCurriculum(world, families[], Gate)` (superseded
  2026-10-04 by arming at registration, §13): the world's
  CREATOR arms the gate once, before any training race in the world. Each
  rung declares its probe source: `family << 8 | kind` (the canonical pool,
  minus any draw whose tiles equal a rung — CurriculumLib's tile guard; packed
  with each draw's optimal time by `CurriculumLib.storePool`) or `0` = SELF (a
  fixed Workshop rung probed on HELD-OUT race seeds at >= eps 4). Then exactly
  the campaign's semantics (`WorldCampaign.Gate`, same fields): a rung
  graduates on a probe (probeRaces on its pool, every race within probeMultBps
  x the draw's optimal time — EVENT_COUNT: an event minimum — plus reviewRaces
  over the graduated rungs' pools), a graduated rung is LOCKED, rungs graduate
  in order, the STOP RULE (`PROBE_DUE` 16 races between probes, probe before
  switching), REHEARSAL 1 in rehearseEvery on a graduated rung, NN alpha drop
  to alphaAfterPpm after the first graduation, and the Trial — solo or the IG
  ghost trial — LOCKED until every rung graduated. Ungated worlds are
  byte-exact unchanged.
- `InvertedGhost.enroll`: family-draw rungs claim nothing in the content ledger
  (public content; `TrialCopy` still applies).

### 12.1 Pre-registration (written and committed BEFORE the held-out run)

**Question.** On the real product path — Genesis NN starters (kind 2, all three
founder lines: a bud of the founder, `Genesis.mintStarter`'s op) budded into an
IG ENTRY built from FAMILY rungs with the campaign's measured gate — do buds
graduate and beat a TIME_BAR IG ghost, is overtraining prevented, and do the
control arms fail?

**Setup (twin = byte-exact engine twin, `qeng.so`; harness
`scratchpad/igc/study.py`, mirroring `CommunityCampaign` seed for seed).**
- IG world 1: trial = a Workshop-publishable FLOW mini-trial (par 20, 9 x 18,
  optimal 20 ticks): `paint([lead 2, J(stride 5, fast lane west, fast/road),
  jog 2, run 1, J(stride 5, west, road/goo)])` — chosen on CALIBRATION (below);
  ghost = TIME_BAR at **1.30x** (bar ceil(20 x 1.3) = 26 ticks), 8 solo races
  at eps 4, maxTicks 100, every race within the bar.
- GATED entry 2: rungs = the W1 lessons as family draws (FLOW TURNS 16, J3 25,
  GOO 9), probe sources = their canonical FLOW pools, gate = the campaign's
  measured gate (6 probe / 8 review races, probe eps 0, rehearse 1 in 4, 1.50x,
  alpha 6_250 -> 3_125). The GOO canonical pool loses 1 draw to the tile guard
  (7 draws).
- Arms per starter (line, seed): GATED = the documented player (per rung: train
  16 + probe until it graduates; 800 races on one rung -> rebirth; <= 8 lives;
  then <= 5 ghost attempts); MATCHED = an UNGATED entry with the same rungs and
  the SAME per-rung race counts the GATED bud spent (no lock, no rehearsal, no
  alpha drop); NAIVE = ungated, 400 races per rung in order; MEM0/1/2 = 1200
  races on one rung only (TURNS / J3 / GOO); OFF = 600 + 600 races on the
  retired W2 venturi ring lessons (off-world content); BLIND = no training.
  Every ungated arm takes <= 5 ghost attempts; under the gate every control is
  TrialLocked by construction (pinned on chain by test/CommunityGate.t.sol).
- HEALTH (overtraining / forgetting): greedy runs on 8 fresh draws of EACH rung
  family (seeds 5000+, tile-distinct from rungs and pools); healthy iff every
  run of every family is within 1.5x its optimal time.

**Calibration (seeds 0-29 per line, 90 starters; used to pick the trial among
56 publishable two-junction mini-trials and the multiple).** GATED: 90/90 graduated every
rung (76 in one life, max 5 lives; mean 822 races); 90/90 certified at 1.30x;
88/90 healthy. MATCHED 4/90 certified, 3/90 healthy; NAIVE 5/90, 4/90; MEM0 0,
MEM1 1, MEM2 6 (all ring-line seeds: GOO memorizers that generalize); OFF 0;
BLIND 0. Gate-saved (GATED certified + healthy while its MATCHED twin is not):
85/90; the reverse: 0. No publishable mini-trial (par <= 24) separates the GOO
memorizer better than 6/90 at any multiple that keeps GATED >= 95%.

**Held-out population: seeds 700-759 per line (180 starters), never used by
any earlier study.** Predictions (PASS iff every one holds):
- **P1 (gated buds graduate + beat the ghost):** >= 95% of starters graduate
  every rung within 8 lives, and >= 95% certify the IG ghost within 5 attempts;
  >= 90% on EACH line.
- **P2 (no overtraining under the gate):** >= 90% of GATED buds are HEALTHY.
- **P3 (the same budget without the gate collapses):** MATCHED healthy <= 15%
  and certified <= 20%; NAIVE healthy <= 15% and certified <= 20%; >= 80% of
  starters are GATE-SAVED vs MATCHED (GATED certified + healthy, MATCHED not),
  and the reverse (MATCHED ok, GATED not) <= 2%.
- **P4 (controls fail):** BLIND 0 and OFF 0 certified; MEM0 and MEM1 <= 2%;
  MEM2 <= 12% (the calibrated generalizing-memorizer residual — an ungated
  world's exposure; under the gate it is TrialLocked).
- **P5 (twin == chain):** an on-chain sim (`test/IGGatePathSim.t.sol`, sims
  profile; the deployed CommunityCampaign / InvertedGhost / FamilyTracks /
  WorldRegistry) on the first held-out seed of each line reproduces the twin's
  PROBE / LIFE log lines exactly and its ghost-trial verdicts given the logged
  seed block hash.

### 12.2 Results (held-out seeds 700-759 per line, 180 Genesis NN starters)

Twin run `study.py held 700 760` (all arms, 5 ghost attempts each), trial =
the pre-registered mini-trial, TIME_BAR 1.30x (bar 26 ticks):

| arm | certified (<= 5 attempts) | attempts passed | HEALTHY (all 3 families) | per line certified (ladder / ring / balanced) |
|---|---|---|---|---|
| **GATED** | **179/180 (99.4%)** | 752/900 | **172/180 (95.6%)** | 60 / 60 / 59 |
| MATCHED (same race budget, ungated) | 20/180 (11.1%) | 78/900 | 12/180 (6.7%) | 1 / 17 / 2 |
| NAIVE (400 races per rung, ungated) | 14/180 (7.8%) | 64/900 | 6/180 (3.3%) | 4 / 5 / 5 |
| MEM0 (TURNS only, 1200) | 3/180 (1.7%) | 9/900 | 3/180 | 1 / 2 / 0 |
| MEM1 (J3 only, 1200) | 3/180 (1.7%) | 7/900 | 1/180 | 2 / 0 / 1 |
| MEM2 (GOO only, 1200) | 18/180 (10.0%) | 74/900 | 11/180 | 6 / 8 / 4 |
| OFF (W2 venturi ring lessons) | 0/180 | 0/900 | 0/180 | 0 / 0 / 0 |
| BLIND (no training) | 0/180 | 0/900 | 0/180 | 0 / 0 / 0 |

GATED graduated every rung on 180/180 starters (148 in one life, max 7
lives; mean 906 races, max 7,344). GATE-SAVED (GATED certified + healthy
while its MATCHED twin — the same starter, the same per-rung race counts,
no lock / rehearsal / alpha drop — is not): **161/180 (89.4%)**; vs NAIVE
166/180; the reverse (MATCHED ok, GATED not): **0**.

**Verdict against §12.1:** P1 PASS (180/180 graduate, 179/180 = 99.4%
certify, every line >= 59/60); P2 PASS (95.6% healthy); P3 PASS (MATCHED
6.7% healthy / 11.1% certified, NAIVE 3.3% / 7.8%, gate-saved 89.4%,
reverse 0); P4 PASS (BLIND 0, OFF 0, MEM0 1.7%, MEM1 1.7%, MEM2 10.0% <=
12%); P5 below.

**What it means.** The anti-overtraining set is the difference: the SAME
starter trained for the SAME number of races per rung, in the same order,
keeps every lesson 96% of the time with the gate and 7% without it (the
later rungs overwrite the earlier ones: without rehearsal + the halved
alpha, and with no lock, NN buds forget). An entrant no longer has to
rediscover this: arming the gate (or choosing a gated entry) is enough.
Under the gate every control is TrialLocked (test/CommunityGate.t.sol and
the sim's first-life lock check), so the MEM / OFF / BLIND rows describe
what an UNGATED entry exposes: a GOO-only memorizer that generalizes still
certifies 10% of the time on a Workshop-sized (par <= 24) trial — a content
property of short trials (§11), not of the gate.

**P5 (twin == chain): PASS.** `FOUNDRY_PROFILE=sims forge test --match-path
test/IGGatePathSim.t.sol -vv` (the deployed WorldRegistry / FamilyTracks /
CommunityCampaign / InvertedGhost / Workshop; the first held-out seed of each
line) against `igc/twin_path.py`: **138 / 138 PROBE and LIFE lines identical**
(every probe's race count, graduation and lifetime races; per-line totals 352 /
240 / 1,568 races in one life — the twin's held-out numbers) and **4 / 4 ghost
attempts identical** (races within the bar and the verdict, re-scored by the
twin from each settle's logged blockhash): ladder and ring certified on
attempt 1, balanced on attempt 2 (7/8 then 8/8). The first-life TrialLocked
check held on all three. `test/CommunityGate.t.sol`
(`test_gated_ig_entry_end_to_end_nn`, default suite) pins the ring starter's
exact per-rung counts 16 / 176 / 48 and its certification.

**Gas (on chain, from the sim).** A probe costs 1.8M gas when its first race
misses (races are capped at their bar), 8.8M for a full 6-race probe and
22M with 8 review races; a ghost-trial settle ~12M. `FamilyTracks.buildPool`
(once per family, shared by every world) registers 8 draws. A 16-race NN
TRAIN tx on these W1-sized flow tracks costs 268-285M gas — the engine's
existing per-race cost (the same tracks and cfg as the campaign's W1), not
something the gate adds; flagged for the owner (block gas limits).

**Sizes (runtime bytes, EIP-170 limit 24,576).** CommunityCampaign 22,223;
CommunityLoops 22,206; WorldRegistry 19,869; InvertedGhost 16,472;
FamilyTracks 11,152.

**Deviations (declared).** None from the pre-registered protocol or numbers.
Calibration (seeds 0-29) chose the trial among 56 two-junction mini-trials
and the 1.30x multiple before the held-out run. The `health` metric is a
coarse greedy check (each family passes 8/8 or fails as a block on most
buds), so it is reported as a rate, not per-draw.

## 13. The probe gate is MANDATORY on IG entries, armed atomically at registration (owner ruling 2026-10-04)

**Ruling.** "Make the probe gate mandatory for inverted-ghost entries, armed
ATOMICALLY at entry registration: entry registration must take the curriculum
(family rungs + gate settings) and arm it in the same tx; ungated IG entries
impossible." Plain community worlds: decide.

**The bug it fixes (a front-run grief, READ FROM CODE at d1c133b5).**
`CommunityCampaign.armCurriculum` was a SEPARATE creator tx and refused to arm
a world that had trained (`WorldInPlay`: "rules never change under
players"). Budding is free on community worlds, so anyone could bud into a
freshly registered entry and train ONE race before the creator's arm tx
landed (same block via the mempool, or any block before it): the arm then
reverted forever and the entry stayed ungated — the §12 failure mode (3-7%
of ungated NN buds keep every lesson vs 96% gated) forced on its author.

**Mechanism (code, this lane).**
- `src/CurriculumGate.sol` (new): the shared `CurriculumGate` struct (same
  six fields as `WorldCampaign.Gate`) and the `ICurriculumArm` hook, so
  WorldRegistry and CommunityCampaign need not import each other.
- `WorldRegistry.registerEntryWorld(openWorldId, rungs, name, families,
  gate)`: after writing the entry, `_arm(worldId, families, gate, true)`
  calls `curriculumArm.armAtRegistration` IN THE SAME TX. `gate.probeRaces
  == 0` reverts `BadCurriculum` (ungated entries are impossible); a refused
  curriculum (`BadGate`, `NoPool`, a families/rungs length mismatch) reverts
  the whole registration — the entry never exists ungated, not even for one
  block.
- `WorldRegistry.registerWorldFull(..., dailies, families, gate)` (plain
  community worlds): the DECISION — the gate stays OPT-IN (an authored world
  may be a sandbox, a speed-run course or a non-NN world where the probe
  rules do not fit), but it is armed the same way, atomically at
  registration; `probeRaces == 0` with no families = ungated (families
  without a gate revert `BadCurriculum`). There is no separate arm tx left to
  front-run. `registerWorld` / `registerModeWorld` remain the ungated
  shortcuts. Open worlds have no curriculum to gate.
- `WorldRegistry.setCurriculumArm` (deployer, set-once; DeployStack wires
  CommunityCampaign). A registry without the hook refuses entries and gated
  worlds (`BadCurriculum`).
- `CommunityCampaign.armCurriculum` is REMOVED; `armAtRegistration` (callable
  only by the registry: `NotRegistry`) runs the unchanged validation and pool
  building (tile guard, SELF rungs). `NotCreator` / `WorldInPlay` are gone
  (the world is in the middle of its registration tx: no player can have
  touched it).
- InvertedGhost: unchanged code (enrolment already reads the entry from the
  registry; every enrollable entry is now gated by construction).
- UI (`ui/campaign.js`) + demo mirror (`demo/net-campaign.js`): the entry
  form's gate checkbox is forced on ("required for entries"); both forms send
  the families + gate inside the registration call (pools built first); the
  arm call is gone.

**Tests.** `test/CommunityGate.t.sol`: `test_gate_armed_at_registration_guards`
(BadGate / NoPool / BadCurriculum unwind the registration; only the registry
arms, once; an entry cannot register ungated; a registry without the hook
refuses; an opted-out plain world trains ungated as before),
`test_entry_gated_from_its_first_block` (the griefer's very next tx is under
the stop rule and the Trial lock), and the §12 NN end-to-end (unchanged
numbers: 16 / 176 / 48). Every IG test registers its entries through the
shared `_regEntry` helper (a lenient SELF gate: one held-out race within 5x
the rung's optimum) and trains by the documented protocol (`_train`: 16
races, probe, stop at graduation). Consequences pinned in the IG suites
(final pass of this lane): a bud must graduate the entry's rung before its
ghost Trial opens (`TrialLocked` otherwise), so the scripted-ghost and
pending-freeze tests graduate first (`IGBase._graduate`: probe, train 16 on
a failed probe); the end-to-end leaderboard reads the gate's race counts
back (16 / 16 per certifying bud, 16 / 48 per entry) instead of the
pre-gate hard-coded 96 / 80 / 112. `test/RulesPinning.t.sol`'s v2 entry
(a test rules module that cuts every race at 6 ticks) now shows the other
side: its probes run v2 and cannot finish the rung, so the Trial stays
locked — an entry whose rungs are unfinishable under its own rules can never
open its Trial (the gate refuses nothing at registration; the probe bar is
per rung, measured at arm time).

**Sizes** (runtime bytes, `forge build --sizes`, EIP-170 24,576): WorldRegistry
19,869 -> 22,019 (+2,150: the arming hook + the two widened registration
signatures), CommunityCampaign 22,223 -> 22,756 (+533), InvertedGhost 16,472
(unchanged); WorldLoops 19,674 -> 17,411 (-2,263, the retired trial-track
wager), WorldDailyMaze 12,197 -> 13,114 (+917, the keyed draw).
