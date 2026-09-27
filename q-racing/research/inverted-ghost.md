# Inverted Ghost as a world toggle + the Community Campaign (design memo, 2026-09-27)

Status: BUILT.
- Code: `src/CommunityCampaign.sol`, `src/InvertedGhost.sol`,
  `src/CampaignLib.sol`, plus additive surfaces in `src/WorldRegistry.sol`.
- Tests: `test/CommunityCampaign.t.sol`, `test/InvertedGhost.t.sol`.
- Not yet wired into the deploy scripts. Another lane owns them; see
  Follow-ups.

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
- The only fee: a bud into an enrolled entry of a live (unwon) IG pot
  world pays that challenge's bud fee (§4).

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
| `BRAIN` (2) | **BUILT, DISABLED** (constructor flag `brainGhostEnabled`; false for production pending owner) | A frozen exact clone (mutate 0, inherit 100) of a brain the poster controls: an owned pet, their community bud, or their WorldCampaign bud. Provenance is recorded. It races head-to-head with `noLearnMask` 3. The bud must win ≥ `GHOST_WINS_NEEDED` (6/8) races AND meet the bar. Tests run with the flag on. |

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
- **Owner fee:** `ownerFeeBps`, the poster's share of each bud fee, capped
  in code at `MAX_OWNER_FEE_BPS` = 5000 (50%). **Owner flag.**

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
- Otherwise the bud is free: the entry is an ordinary community world.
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
- There is no protocol rake. The poster's declared, capped owner fee is
  the only cut.

**No deadline** (owner ruling): the pot runs until someone wins.
- Enrolment never closes, and certifications always score (if eligible).
- Rationale: deadlines incentivize posting unbeatable worlds.
- Consequence, accepted: the pot of a truly unbeatable world is locked
  forever. The poster still keeps the owner fees they accrued.
- Bud fees stop once the challenge is won; entries are then free ordinary
  worlds.

## 5. Scoring rules (on-chain)

**Winner.** The first lineage (entry) to certify, among eligible
certifications, wins.

**Leaderboard.** `fewestRaces(openWorld)` ranks by fewest training races:
the minimum, over scored certifications, of the certifying bud's own
training races in its entry.
- Ties go to the earlier certification.
- Entries later disqualified as copies are skipped.
- Every scored certification is listed (`certCount` / `certAt`).

**Eligibility.** A certification scores only if all of these hold:
- the entry is enrolled and not copied;
- the bud was rooted DIRECTLY from a PetNFT pet (`fromPet`);
- the attempt number is ≤ `SCORED_ATTEMPTS` (3) for that bud.

**The poster.** The poster MAY enter, both as an entry author and as the
certifying player (owner ruling).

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
| Poster rugs entrants (raises the fee or owner cut after entries join) | Fee asset, amount and owner fee are immutable once posted. The owner fee is capped at 50% in code. | A poster can still pick a high but capped owner fee up front; it is visible before anyone buds. |
| Posting an unbeatable world to farm owner fees | Budders see the terms and the trial before paying. | **Owner flag:** with no deadline, a poster earns owner fees from every bud into an unwinnable world. Worth watching; the 50% cap bounds it. |
| Selection bias in "fewest races" (many parallel buds, only the lucky one counts) | The IG fee per bud. | **Owner flag:** the alternative metric is cumulative entry races. |
| Unbeatable ghost / bar | None needed: it is a challenge. | No deadline (ruling), so its pot is locked forever. |

## 7. Owner decisions flagged

1. **Owner-fee cap**: `MAX_OWNER_FEE_BPS` = 5000 (50%). Note the pairing:
   no deadline + an owner fee lets a poster farm fees from an unwinnable
   world, bounded only by the cap and budders' judgment.
2. **Locked pots**: with no deadline, an unbeatable world's pot never
   pays out. Accepted per ruling; recorded here.
3. **Scored-attempt cap**: 3 per bud. Certification stays free and
   unlimited, so the "Trials free forever" ruling is intact. Confirm that
   limiting what SCORES is acceptable.
4. **TIME_BAR bar calibration**: the poster sets the bar freely. Consider a
   registry-side minimum relative to BFS par, or a measured grind-proof
   default.
5. **Fewest-races metric**: per certifying bud (as built), or cumulative
   per entry.
6. **BRAIN kind**: stays disabled (the constructor flag). If ever enabled,
   the pass rule (`GHOST_WINS_NEEDED` 6/8 + bar) and the nerves are
   unmeasured.
7. **SCRIPTED kind**: approved; waiting on the engine-side interface (§3).
   Once the ghost is head-to-head, the pass rule (reuse 6/8 wins + bar?)
   needs calibration.
8. **Mode worlds**: ELIMINATION / EVENT_COUNT open worlds are allowed.
9. **GhostChallenge.sol** (owner-posted, TRACK-as-ghost): superseded in
   design by this toggle. Retire it or keep it as a platform-run variant;
   it is not touched here.

## 8. Follow-ups (files owned by other lanes)

**WorldCampaign.**
- Migrate `train`/`trial` onto `CampaignLib.trainCfg` / `trialCfg` /
  `raceScore` / `passesBar`.
- Point its free `eventTally` at `CampaignLib.eventTally`.
- This is a pure refactor with byte-identical cfgs, and it removes the
  lockstep copy.

**Deploy scripts** (Deploy.s.sol / DeployMainnet.s.sol):
1. Deploy `CommunityCampaign(engine, worldRegistry, petNFT,
   worldCampaign)`. It takes no fee arguments.
2. Deploy `InvertedGhost(engine, worldRegistry, workshop, trackManager,
   petNFT, communityCampaign, worldCampaign, cdt, bytes, false /* BRAIN
   disabled */)`.
3. Call `communityCampaign.setInvertedGhost(ig)`. It is set-once and
   deployer-only.
4. Call `engine.setCaller(communityCampaign, true)`.
5. Call `engine.setCaller(ig, true)`. This is only needed if BRAIN is
   enabled, because TIME_BAR never writes the engine from IG.

**Rules modules.**
- Forward the world's pinned rules version at `CommunityCampaign._mode`.
- SCRIPTED: implement the §3 interface, then fill the stubbed branch in
  `InvertedGhost.postChallenge` (≈10 lines) and enable the kind.

**WorldLoops.**
- A daily or wagered ghost for community worlds is possible:
  `CommunityCampaign.budInfo` has the same shape as WorldCampaign's.
- It needs a registry-aware worldInfo adapter.
- It also needs its OWN sybil gate, because community budding is free
  (§2).

**WorldRegistry header.**
- It still says "has NO consumer yet", but WagerEscrow and now
  CommunityCampaign consume it.
- Doc fix only; left alone to keep this edit additive.
