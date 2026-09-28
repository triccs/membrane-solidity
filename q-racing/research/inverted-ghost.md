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
>    head-to-head like BRAIN (bud must win >= 6/8 and meet the bar). Its duel
>    stream is honoured (test/IGScripted.t.sol).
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
> 6. **ENTRY WORLDS GET THEIR OWN DAILIES** (owner ruling 2026-09-28, later
>    the same day): `WorldRegistry.registerEntryWorldFull(openWorldId, rungs,
>    name, DailiesTerms)` — the entry's AUTHOR chooses the terms (same
>    validation as `registerWorldFull`); the entry has its own permissionlessly
>    fundable pot and the entry author accrues the owner fee.
>    `registry.dailiesWorld(w) == w` for every world. Plain
>    `registerEntryWorld` = no dailies (no inheritance). An open world carries
>    no dailies (`registerOpenWorldFull` with enabled terms reverts
>    `BadDailies` — its pot would be unreachable). Fee phases for an entry:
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
| entry | `registerEntryWorld(openWorldId, rungs, name)` | the entrant (their own Workshop tracks) | INHERITED verbatim from the open world: trial track, bar/DNF/ticks, ModeSpec, ghost |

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
| `TIME_BAR` (0) | **LIVE** | The ghost is a target time on the trial track: the open world's registered Trial spec (bar / DNF / tick budget), which is the existing Trial mechanism. The track's BFS par is recorded at posting (`trialPar`) as the reference the bar is read against. It runs as solo eval races, and no brain is needed. |
| `SCRIPTED` (1) | **APPROVED; SEAM until the engine side lands** (reverts `GhostKindDisabled`) | The poster submits a move sequence, which is validated once by simulation. The challenger races head-to-head against the scripted car. The engine-split lane is building the scripted car as a brain kind in a rules module; the interface needed is below. |
| `BRAIN` (2) | **LIVE** (owner ruling: "see what people do with it"; constructor flag `brainGhostEnabled` = true at deploy, kept as a kill-switch) | A frozen exact clone (mutate 0, inherit 100) of a brain the poster controls: an owned pet, their community bud, or their WorldCampaign bud. Provenance is recorded. It races head-to-head with `noLearnMask` 3. The bud must win ≥ `GHOST_WINS_NEEDED` (6/8) races AND meet the bar. Tests run with the flag on. |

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
- If the challenge is live (posted and unwon), and the entry is enrolled
  and not copied, the fee is pulled from the player. Players approve
  InvertedGhost.
- The MEASURED balance delta is split:
  - `ownerFeeBps` goes to the poster, accrued PULL-style in
    `owed[openWorld][poster]`;
  - the rest goes to the pot.
- CDT and BYTES are not fee-on-transfer, so the delta equals the nominal
  amount today. Measuring it is kept as cheap defense in depth, so the pot
  can never promise more than it holds.
- Otherwise the IG does not charge: the entry is an ordinary community
  world and its OWN dailies terms apply (§9; free if it has none).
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
- ~~Bud fees stop once the challenge is won~~ SUPERSEDED 2026-09-28: after
  the win a bud into an entry follows the ENTRY's own dailies terms (entry
  owner share + entry pot), or charges nothing if the entry has none
  (§0 item 6).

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

## 6. Exploits and guards

| Exploit | Guard | Residual |
|---|---|---|
| Curriculum author trains on the exact trial track | Registry `TrialInRungs` against the inherited trial id. `enroll` also rejects any rung whose CONTENT (keccak(w,h,tiles)) equals the trial (`TrialCopy`), which catches republished copies. | Near-copies (one tile changed, mirrored) are not detectable on-chain. The v2 fix is a generator-drawn trial (WorldRegistry header). |
| Train on a trial copy in ANOTHER world, then branch in | Only buds rooted directly from a PetNFT pet score (`fromPet`). | A pet's own brain is trained only on owner-set PocketGP content. |
| Copying another entry's tracks | Id reuse: the registry `NotPublisher` gate. Content reuse: a per-challenge ledger in which the first enroller owns the content, but an enroller who published it STRICTLY EARLIER on Workshop takes it over and disqualifies the copier (`copied`). A copied entry never scores and stops taking IG fees. | If a copier wins BEFORE the original author enrols, the award stands. Authors should enrol right after registering. |
| The poster knows the trial first | Allowed by ruling. `creatorAdvantageWarning` discloses the publish-to-register gap. | The poster's head start in curriculum design is inherent to posting. |
| Grinding the luck tail with free retries | Trials stay free and unlimited for CERTIFICATION, but only a bud's first 3 ghost attempts SCORE. A re-bud for fresh scored attempts pays the IG fee, INTO THE POT, so grinding funds the prize. | The poster must still set a grind-proof bar. The #32 protocol measured 650 on W1-family tracks; other tracks are unmeasured. |
| Pre-simulating trial seeds | Two-phase trial; the bud is frozen before `blockhash(targetBlock)` is known. | A block proposer's influence over one blockhash. |
| Pulling fees from approved players | `onBud` is callable only by CommunityCampaign, with a reentrancy lock on both contracts. The fee asset is CDT or BYTES only. | — |
| Poster rugs entrants (raises the fee or owner cut after entries join) | Fee asset, amount, owner fee and scored attempts are immutable once posted. | The owner fee may be anything up to 100% (ruling), but it is visible before anyone buds. |
| Posting an unbeatable world to farm owner fees | The sanity band rejects PROVABLY impossible bars. Budders see the terms, the trial and (off-chain) its calibration before paying. | **Owner flag:** a hard-but-possible world with a high owner fee still farms fees. There is no deadline and no cap. |
| Selection bias in "fewest races" (many parallel buds, only the lucky one counts) | The IG fee per bud. | **Owner flag:** the alternative metric is cumulative entry races. |
| Unbeatable ghost / bar | The on-chain sanity band rejects physically impossible TIME_BAR bars. | A merely brutal bar, or an unbeatable BRAIN ghost, locks its pot forever (no deadline, by ruling). |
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
   buds pay the entry's dailies terms. OPEN (flag): a won entry WITHOUT
   dailies charges nothing extra (default) vs the poster's owner share.
6. **BRAIN ghost pass rule** (6/8 wins + bar) and ghost nerves (eps 4):
   unmeasured.
7. **SCRIPTED kind**: LIVE 2026-09-28. Its pass rule (6/8 head-to-head
   wins + bar, like BRAIN) needs calibration.
8. **Mode worlds**: allowed. The calibration tool supports them via
   `_mode()`.
9. ~~GhostChallenge.sol~~ RETIRED 2026-09-28 (deleted).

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
  `registerEntryWorldFull(openWorldId, rungs, name, DailiesTerms)`;
  validated (`BadDailies`): asset 0/1, ownerFeeBps <= 100%, 1 <= claimBps
  <= budgetBps <= 100%. Disabled terms store all-zero.
  `registerOpenWorldFull(..., ModeSpec, DailiesTerms)` accepts only
  DISABLED terms (an open world has no curriculum, so no daily).
- Each ENTRY world has its OWN terms, pot and owner-fee accrual (to the
  entry author) — `registry.dailiesWorld(w) == w` for every world; the daily
  race runs on the entry's rungs; one paid claim per wallet per world per
  day. A plain `registerEntryWorld` entry has no dailies.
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
