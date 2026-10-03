# Rules modules + permanent BrainStore (2026-09-27)

Owner direction (2026-09-27): **moddability on a live game** — brains must
outlive rule changes, and new actions/verbs must ship without redeploying brain
storage. Owner ruling (same day): **rules-module registration is
PERMISSIONLESS**. Owner ruling 2026-09-28: **learners and brain kinds are
permissionless too** (§4b) — rules, learners and kinds are all open, and all
are protected by the same thing: bud-binding. This memo records the architecture that shipped with the
EIP-170 split of `QRaceEngine`, its trust model and invariant, the measured gas,
and what a v2 (new action, new brain kind) looks like — with the SCRIPTED ghost
as the worked example.

## 1. Why the shape changed

`QRaceEngine` had grown to **59,742 bytes** of runtime code — 2.4x the EIP-170
limit (24,576). It could not deploy on mainnet or any L2 enforcing EIP-170.
The code is now split by **role**, and the split doubles as the mod boundary:

| Contract | Role | Runtime bytes |
| --- | --- | ---: |
| `QRaceEngine` | orchestrator: auth, rules registry + per-car binding, LastRace, every external entry point (brain views/ops forwarded verbatim) | 11,123 |
| `BrainStore` | PERMANENT home of every brain (tabular Q, NN words + kind, duel brains + record, scripts). Non-upgradeable, no rules. Created by the engine (its writer); owner = engine deployer | 19,386 |
| `BrainLearner` (lib, linked into BrainStore) | v1's learning rule (TD(0) reverse pass, NN train steps, reward table) — runs in the store's own storage (the protocol's trusted path) | 9,700 |
| `TDLearner` (contract, §4b) | the same rule as a PURE/VIEW permissionless learner returning a diff — the reference/template third-party learners fork | see §4b |
| `QRaceRunner` (lib) | race orchestration: setup, module call, ranking, learn/commit, LastRace + `RaceReplay`, resumable begin/step/finish, script validation | 22,849 |
| `QRaceCkpt` (lib) | checkpoint codec of resumable races (SSTORE2 blobs) | 4,368 |
| `QRulesV1` (lib) | **rules version 1** = today's exact tick rules (observe, choose incl. NN forward, fire/jump/dodge, L2 plot/carry/ram/draft, contention, tile effects) | 23,524 |
| `QRulesV1Duel` (lib) | rules v1 duel (RPS / Lane Blotto), PURE | 4,247 |

`QRaceBase.sol` holds the shared file-level constants and pure helpers (compiled
into each user). Engine initcode (incl. the BrainStore it creates) is 31,382 B
(< the 49,152 EIP-3860 cap). All 34 pre-split engine selectors and the
`RaceReplay` event are unchanged; storage layout is new (nothing is deployed).

## 2. One race, end to end

```
caller ──runRace──▶ QRaceEngine ──DELEGATECALL──▶ QRaceRunner.run            (engine storage)
                                   │  setup: track, overlays, cars; brains READ via
                                   │         BrainStore views (brainKind/getNNBrain/scriptOf)
                                   ├─STATICCALL─▶ rules module .loop(image)   (reads BrainStore:
                                   │              qWord / duelBrain; writes NOTHING)
                                   ├─ rank; verify car set/ids; recompute write gate
                                   ├─CALL─▶ BrainStore.learn(image) ─DELEGATECALL─▶ BrainLearner.train
                                   │        (training races, v1 / no learner; in-place SLOAD/SSTORE)
                                   │   or ─STATICCALL─▶ learnerOf[v].learn(image) → diff (30M cap)
                                   │        ─CALL─▶ BrainStore.applyLearned(v, writable ids, diff)
                                   ├─CALL─▶ BrainStore.commitDuels(overlay)   (in-race duel learning)
                                   └─ LastRace + emit RaceReplay (engine address)
```

**Memory-image handoff.** The race state (`QRaceEngine.Sim`, a pointer graph) is
never ABI-encoded (the codec alone was ~8 KB per side and ~5% gas). The runner
builds it above a fixed base (`IMG_BASE = 0x1000`) and sends the raw bytes
`[IMG_BASE, fmp)` as trailing calldata; the callee copies them to the SAME
addresses, so every pointer is valid, runs, and returns the mutated image. The
one invariant: the callee mutates image objects in place and never stores a
pointer to its own allocations into the image (the Q-row cache holds packed
values; non-training local caches are reset before returning). The parity
harness is the referee.

**In-race duel learning without writes.** A STATICCALLed module cannot write, so
v1 keeps a per-race DUEL OVERLAY (`Sim.duelOv`: per car id the packed RPS +
Blotto brains, dirty bits, record deltas) loaded from `BrainStore.duelBrain` on
a car's first duel; every later duel reads/learns against it (so in-race
learning is seen exactly as the old in-place writes were, incl. same-id cars),
and the runner commits it after the race.

## 3. Trust model (permissionless registration)

- **Registry** (`QRaceEngine.registerRules(module)`): anyone; version =
  append-only index; the module address AND its `extcodehash` are pinned and
  re-checked before every race (`RulesCodeChanged`). Version 1 = `QRulesV1`,
  registered by the constructor.
- **Modules are STATICCALLed**: a module can read any brain (brains are public
  anyway) and decide the outcome of races run under it — nothing else.
- **Binding** (`bindRules(carId, version)`): callers-gated (world contracts),
  once per car, and ONLY for a car with no brain state at all
  (`BrainStore.isFresh`) — i.e. a fresh bud or frozen clone. Unbound cars are
  version 1. Scripted cars must be unbound (always v1).
- **Write gate** (the invariant): *a race run under version V writes a car's
  brain only if that car is bound to V* (`Sim.writable`, recomputed by the
  runner AFTER the module returns, from storage — never from the image). The
  learner skips non-writable cars; the duel overlay is committed only for
  writable ids, keyed from the caller's `carIds`, never from the image.
- **Tamper guard**: after the module returns, the car set and every car id must
  equal the caller's (`RulesTampered`), so a module cannot redirect a write.
- **Gas cap**: versions >= 2 run under a 30M-gas STATICCALL cap (above the
  measured worst legitimate race, `test/TrackCeiling.t.sol`); a module that
  burns gas or reverts fails only its own world's races.

Hence (owner rationale): a pet only ever runs under a new world's rules as a
BUD (`budFromPet`/`budFromBud` copy the parent into a fresh keccak id) and
wagers race frozen clones, so a bad module can at worst corrupt its own world's
buds — never an existing pet.

**The same argument now covers learners and brain kinds (§4b).** All three
extension points are permissionless, append-only, codehash-pinned and
gas-capped, and none of them ever gets write power: modules and learners are
STATICCALLed; a learner's output is a DIFF that the BrainStore itself filters
by the binding (`carRules(id) == version`, re-read from the engine — not
trusted from the writer), and a kind codec's output only ever lands on the one
car a world asked for, which must be bound to a version >= 2. So the worst an
experimental rules module + learner + kind can do is corrupt the buds of the
worlds that chose to pin that version.

**Invariant tests** (`test/RulesModules.t.sol`):
`test_other_version_never_writes_a_v1_pet` (v2 training/duel races leave a v1
pet and an unbound car byte-identical; a v2-bound bud trains under v2 and is
never written by v1), `test_bind_rules_guards`,
`test_gas_cap_fails_only_the_hostile_version`,
`test_image_tamper_cannot_redirect_writes`,
`test_v1_is_registered_and_registry_is_permissionless`.

## 4. Extensible action heads

An MLP brain is a TRUNK (W1 72x16, b1) plus an ACTION HEAD (W2 16xout, b2);
kinds 2/3/4 differ only by `out` (4/9/10), so the layout is fully described by
data: `QBrainLib.mlpParams(out)`. `BrainStore.registerKind(kind, out)` (owner,
append-only, immutable once set) adds a width; `promoteHeads(parent, child,
toKind, seed)` grows any MLP brain into a wider head — trunk and existing
columns byte-exact, new columns 0 (argmax preserved, the 2->3 / 3->4 proof).
Test: `test_generic_promote_matches_promote_and_extends` (generic 2->3 and
3->4 equal promoteBrain / promoteToDodge word for word; 3->5 with a registered
12-wide head keeps trunk + columns).

**How a v2 adds an action** (e.g. deathmatch target choice): (1) register the
new head width (`registerKind`); (2) ship a rules module whose forward pass +
legal mask know the new column (a new `QRulesV2` library, registered
permissionlessly); (3) worlds that want it pin v2; their buds are promoted into
the new kind with `promoteHeads`. Brain storage is untouched. The former
"gap before mainnet" (per-width learner kernels linked into the permanent
store) is CLOSED by §4a.

## 4a. Pluggable learner + kind codec (closes the mainnet blocker, 2026-09-28)

**What was width/rules-specific inside the permanent BrainStore** (audit of
`BrainStore` + linked `BrainLearner` + `QBrainLib` as linked into it):

1. The TD kernels: `QBrainLib.trainStepMLP` / `trainStepMLP9` /
   `trainStepMLP10` hard-code OUT (4/9/10), the W2/B2 offsets and the
   legal-column handling; `BrainLearner.applyQUpdates` dispatches on kind
   1/2/3/else(4). A kind-5 car would be run through the 10-wide kernel and then
   `flush(kind 5)` reverts ("kind").
2. The learning RULE itself, not just widths: `actionReward` / `eventReward`
   / `defCredit` read the rules-v1 memory image (`QRaceEngine.Sim` layout,
   `ModeSpec` reward table, per-step histories). A v2 module with a different
   image layout or reward model could not be trained correctly by it at all.
3. The brain CODEC for ops: `QBrainLib.paramsOf` / `initModel` / `load` /
   `flush` / `breed` know kinds 1-4 only, and `setBrainKind` required
   `kind <= 4`. So a registered kind could be reached only by `promoteHeads`
   and could then never be reset, budded (`setBrainKind` + `breedBrains`),
   frozen-cloned or weight-imported — i.e. a certified v2 bud could not branch.
4. Views `nnQRow/9/10` are width-specific (harmless: read-only; a v2 UI reads
   `getNNBrain` words and runs its own forward pass).

**Fix (no redeploy needed for a new kind or rule set):**

- `BrainStore.setLearner(version, learner)` — owner, SET-ONCE, version >= 2.
  `learn` now receives the race's rules version (the runner passes it as the
  image header word, `imgSend(..., version, s)`) and DELEGATECALLs
  `ILearner(learner).learn(brainsSlot, simPtr, len)` instead of the linked
  `BrainLearner.train` when one is registered. v1, and any version without a
  learner, keep the linked `BrainLearner` — byte-exact (DemoParity 8/8,
  ResumableRace, RulesModules unchanged).
- `BrainStore.setKindOps(kind, ops)` — owner, SET-ONCE, registered kinds only
  (`registerKind` first). `setBrainKind` / `resetBrain` (via
  `IBrainKindOps.init`), `breedBrains` (via `IBrainKindOps.breed`) and
  `setNNBrainWeights` (length = the codec-sized `nnW`) now work for kind >= 5.
- `Brains.ext` (carId => key => word) + `extWord` view: extension storage for a
  future kind whose state does not fit `nnW`, written only by a registered
  learner/codec, readable by rules modules.
- ~~Trust: a learner/codec is DELEGATECALLed with the store's full write
  power, so registration is owner-only.~~ SUPERSEDED 2026-09-28 by §4b:
  learners and codecs are pure/view, registration is permissionless.
- Tests: `test/BrainStorePlug.t.sol` — guards; a registered v2 learner runs
  for v2 races only, never touches a v1 car in a mixed v2 field, and a version
  without one falls back to TD; a 12-wide kind 5 with a codec supports
  set / reset / bud / exact clone / mutation / weight import.

**How a v2 adds a brain kind now:** (1) register the v2 rules module
(`registerRules`, permissionless — you become `rulesAuthor(v2)`); (2)
`registerKind(k, out)` (permissionless — you become `kindAuthor(k)`); (3)
deploy the pure kind codec and the pure v2 learner, `setKindOps(k, codec)` +
`setLearner(v2, learner)` (as the kind's / version's registrant); (4) worlds
pin v2 (§7.1); buds (bound to v2 first) enter kind k via `promoteHeads` or
`setBrainKind`. No BrainStore redeploy, no owner involvement.

## 4b. Permissionless PURE learners + kind codecs (owner ruling 2026-09-28)

Owner ruling: open `setLearner` / `setKindOps` (and `registerKind`) to
anyone, for the same reason rules modules are permissionless — pets only enter
a version's world as BUDS, so experimental learning logic cannot poison core
brains. Made safe BY CONSTRUCTION:

**Learners are PURE/VIEW.** `ILearner.learn(address store, uint256 simPtr,
uint256 len) view returns (uint256[] diff)` is STATICCALLed by the race runner
(`QRaceBase.imgLearn`) after every TRAINING race of its version, with the race
memory image (history, rewards inputs, `Sim.order`, `Sim.writable`, NN models)
as trailing calldata; it reads current brain words through the store's views
(`qWord`, `getNNBrain`, `extWord`). It returns a flat DIFF of 3-word records
`[carId, tag << 248 | key, value]`: tag 1 = tabular Q row (key = state hash;
the store sets the seen bit and pushes `qStates` at first sight), tag 2 = NN
word (key < the car's current `nnW` length), tag 3 = extension word.

**The store filters every record** (`BrainStore.applyLearned(version, ids,
diff)`, writers only): applied only if the car is in `ids` (the race's writable
ids, taken by the runner from the caller's `carIds`, never from the image),
is bound to `version` in the ENGINE's binding (`binder.carRules(id) ==
version`, re-read by the store) and is not scripted; unknown tags and
out-of-range keys are skipped. A v1/core brain, another version's brain, or a
same-version bud outside the race can never be written — the attempt is a
no-op.

**Registration.**
- `setLearner(version, learner)`: only `QRaceEngine.rulesAuthor(version)`
  (whoever registered that rules module — so the slot is permissionless but
  cannot be front-run/squatted by a third party); version >= 2; SET-ONCE
  (a version's learning semantics can never be swapped after pets trained
  under it); `learnerHash` pins the codehash, re-checked every race
  (`learnerFor` reverts `CodeChanged`).
- `registerKind(kind, out)`: anyone, free kind ids 5..254 (not 255 =
  SCRIPTED), immutable; the caller becomes `kindAuthor(kind)`.
- `setKindOps(kind, ops)`: only `kindAuthor(kind)`; SET-ONCE; codehash
  pinned (`kindOpsHash`).
- The store owner keeps ONLY `setWriter` (authorizing a future engine).

**Kind codecs are PURE/VIEW** too: `IBrainKindOps.init(store, carId, kind,
seed) view returns (words)` / `breed(store, a, b, child, kind, seed,
mutatePct) view returns (words)`, STATICCALLed under `KIND_GAS_CAP` (10M),
returndata bounded (`MAX_KIND_WORDS` 1024). The store writes the returned
words to the ONE target car only, and only if that car is bound to a rules
version >= 2 (`CoreBrain` otherwise) — so a third-party kind can never be put
on a v1/core brain, even by a buggy world.

**Gas caps.** A learner runs under `LEARNER_GAS_CAP` = 30M (the module cap)
and may return at most `MAX_LEARNER_RET` = 256 KiB — checked BEFORE the
returndata copy, so a returndata bomb costs the caller nothing. A reverting,
gas-bombing or oversized learner reverts the race with
`LearnerFailed(learner)`: only its own version's TRAINING races fail (its
eval races, v1 and every other version are unaffected).

**v1 stays on the trusted path — chosen by gas.** v1's learner is the
protocol's own code (the linked `BrainLearner`, DELEGATECALLed in place,
byte-exact: DemoParity 8/8). To measure the alternative, `src/TDLearner.sol`
re-expresses BrainLearner as a pure learner (same reverse pass/rewards/F1
math over a memory overlay of `qWord` reads, diff in first-write order) and
trains BYTE-IDENTICALLY to the in-place learner on the same car id and races
(`test_td_learner_parity_and_gas`, tabular solo + 2-car field + NN kind 2).
Gas per training race, rookie track (same races, same car id):

| field | in-place (v1 today) | pure learner path | delta |
| --- | ---: | ---: | ---: |
| tabular, solo (12 races) | 3,397,241 | 3,509,857 | +112,616 (+3.3%) |
| tabular, 2-car (6 races) | 4,513,770 | 4,685,245 | +171,475 (+3.8%) |
| NN kind 2, solo (6 races) | 12,591,478 | 12,881,499 | +290,021 (+2.3%) |

(a v2 clone with NO learner — in-place fallback — costs 3,396,668/race: the
v>=2 module overhead is noise, so the delta is the learner path itself: the
view reads of the rows, the diff encode/decode and the second pass that
applies it.) +2-4% per training race for no safety gain on the protocol's own
code, so v1 (and any version without a registered learner) keeps the in-place
path; only third-party learners take the pure path.

**Tests** (`test/BrainStorePlug.t.sol`): registration is permissionless for
the version author only / set-once / v1 never replaceable / codehash pinned;
a third-party learner trains only its version's buds (a v1 pet in a mixed v2
field untouched; eval races never call it; a version without a learner falls
back to TD); a HOSTILE learner emitting writes for a v1 tabular pet, a v1 NN
pet, another version's buds (in and out of the race), a same-version bud
outside the race and garbage tags/keys changes none of them (and even the
writer's own direct `applyLearned` cannot land a v2 diff on a v1 car); a
gas-bomb and a returndata-bomb learner fail only their own version's training
races; the TD parity + gas test above; a permissionless 12-wide kind with a
pure codec supports set / reset / bud / exact clone / mutation / weight
import on v2 buds and reverts `CoreBrain` on a v1 car; a gas-bomb codec fails
only its own kind (`KindOpsFailed`). `test/RulesModules.t.sol`: registerKind is
permissionless; `rulesAuthor` recorded.

**Sizes after the change** (runtime, EIP-170 24,576): BrainStore 22,765 B
(1,811 B headroom; was 20,724; 23,334 B / 1,242 headroom after duel-brain
inheritance, `_inheritDuel`, owner ruling 2026-09-28), QRaceEngine 11,466 (initcode incl. the store
35,220 < 49,152), QRaceRunner 19,305, TDLearner 10,719, BrainLearner 9,700
(unchanged).

## 5. Gas (measured, forge test, same seeds)

| Test | pre-split | this design | delta |
| --- | ---: | ---: | ---: |
| `QRace.t.sol::test_pbp_positions_valid` (4-car race, 113 duels) | 12,439,554 | 12,548,018 | +0.87% |
| `QRace.t.sol::test_game_flow` | 357,149,677 | 349,628,608 | −2.11% |
| `QRace.t.sol::test_learning_improves_finish` (160 solo training races) | 171,455,137 | 167,469,289 | −2.32% |
| `TrackCeiling.t.sol::test_max_cells_race_under_budget` | 92,914,890 | 91,650,235 | −1.36% |
| whole matched default suite (325 tests) | 122.00 G | 122.55 G | +0.45% |

Outliers:
- `DuelGame.t.sol` bars, +46–116%. These drive the `duelOnce` measurement
  harness thousands of times. Each call now reads both whole duel brains from
  the BrainStore and commits them back. This is not the race path.
- Small ReplayMode tests, +9–12%. They deploy the engine inside the test
  body, and the constructor now also creates the BrainStore.

Where the overhead goes and why it nets out near zero: one STATICCALL per
unique tabular state read (~+0.5k each, the SLOAD itself is unchanged), one per
duel (pure lib, ~9k compute + call) and one duel-overlay commit per race (fewer
SSTOREs than the old per-round writes); the image round trips cost one memory
expansion of the race state per frame. Offsetting savings: the Q-row cache is
packed (1 word/row instead of 5), non-training races allocate no history and
keep their cache out of the image, and training runs in a frame without the
tick loop's temporaries.

## 6. Worked example: the SCRIPTED brain kind (first brain mod)

A scripted car's policy is a fixed per-tick action list (a posted ghost), stored
in the BrainStore as data. Brain kind `SCRIPTED_KIND = 255`.

- **Script bytes** = MOVES (1..100 bytes, 0-3 move, 4-7 move+fire, 8 jump,
  9 dodge; action t is played at tick t) optionally followed by `0xFF` and a
  DUEL stream (0..128 bytes, 0-7): one choice per duel ROUND the car plays, in
  order (used mod 3 in RPS, mod 8 in Lane Blotto). Default when absent or
  exhausted: ROTATE — round k (k-th round the car plays this race) plays
  `k mod actions`. Challengers can learn to counter a fixed pattern (intended).
- **Race semantics** (rules v1): move t at tick t, no epsilon (raceEps
  ignored), no brain, no seed; after the last move the car HOLDS its cell (no
  action, no move — still occupies/contends like a stuck car); contention,
  duels, contact and cover apply exactly as to any car; it never learns
  (excluded from the write gate: no TD, no duel-brain/record commit) regardless
  of training/noLearnMask. Its path is independent of cfg.seed except through
  seeded contention outcomes and the seeded START-SLOT shuffle (D10) on
  multi-start tracks — author trial tracks accordingly (validateScript runs the
  single-car start assignment).
- **Surface** (engine, for InvertedGhost — wire it as an engine caller):
  - `registerScriptedCar(uint256 carId, bytes script)` — callers only; car must
    be fresh and unbound; immutable; the id domain is the caller's (e.g.
    keccak "IG.ghost").
  - `validateScript(uint256 trackId, bytes script, RaceCfg modeCfg) view
    returns (bool legal, bool finishes, uint16 finishTicks, uint16 illegalAt)`
    — solo simulation under v1 (`validateScriptRules(..., uint16 version)` for
    another version); legal = every played move was in that tick's legal set
    (movement always; fire iff a target is in cone; jump iff a hurdle is
    jumpable; dodge iff threatened) and moves <= the tick budget; illegalAt =
    first offending tick (1-based, 0 = none).
  - `scriptOf(carId)`, `brainKind(carId) == 255`; `setBrainKind`,
    `breedBrains`, `resetBrain`, `setNNBrainWeights`, `promote*` REVERT
    `BrainStore.ScriptedCar(carId)`; `bindRules` reverts `BrainNotFresh`.
  - Use as any `carIds[i]` in `runRace` / `runRaceRules`.
- **Tests**: `test_scripted_register_and_validate`,
  `test_scripted_car_refuses_brain_ops`, `test_scripted_vs_learned_race`
  (replay lastAction nibble == script, contends with a learned bud, ghost data
  byte-identical after training races), `test_scripted_duel_stream` (authored
  RPS choices decide every contention; swapping streams flips them).

It is also the template for "a v2 adds a brain kind": a kind id + its data in
the BrainStore, a setup hook in the runner (what to load), a policy branch in
the rules module, and exclusion from (or a rule for) learning.

## 7. What remains to fully open modding

1. ~~World pinning wiring~~ DONE 2026-09-28 — see §7.1 below.
2. ~~Learner generalization for new head widths~~ DONE 2026-09-28 — §4a.
3. Off-chain: each rules version needs its JS twin + a parity scenario (the
   DemoParity pattern) so replays render and can be audited.
4. Resumable races are BUILT: `beginRace` / `stepRace(raceId, maxTicks)` /
   `finishRace` (the IResumableRace surface WagerEscrow.setResumable
   expects).
   - Between transactions only the MUTABLE race state is kept, in a
     checkpoint made of SSTORE2 blobs (QRaceCkpt). The checkpoint holds per
     car the 32 scalar fields in 32-bit lanes plus the tabular Q-row cache,
     and for the race the pbp/rps prefix, the class overlays and the duel
     overlay.
   - Everything else is rebuilt from the recorded inputs with runRace's own
     setup. NN memo caches are recomputed on demand.
   - A chunk runs the same module with `cfg.maxTicks` lowered to the chunk
     end. Only non-training races are supported, where maxTicks only bounds
     the loop.
   - `test/ResumableRace.t.sol` proves the chunked run BIT-IDENTICAL to
     runRace, at chunk sizes 1, 7 and all, on:
     - a mixed field: trained tabular, NN, fresh, Lane Blotto, opponent
       sense;
     - a crate + plot EVENT_COUNT field.
     Checked: return tuple, every RaceReplay byte, LastRace plus all
     readouts, and every brain write.
   - 8-NN-car GOOWEAVE: 31.9M one-shot. In 20-tick chunks there are 5 steps
     and the largest call is 11.2M. At 25 ticks it is 12.6M. Each step
     carries about 3M of fixed overhead (rebuild, image round trips,
     checkpoint blob).
   - Precondition: the cars' brains must not change while a race is open.
     This holds for frozen clones; it is documented, not locked.
   - Training races revert with `ResumableTraining`: their histories are
     too large to checkpoint.


## 7.1 World pinning (BUILT 2026-09-28)

- `WorldRegistry.ModeSpec.rulesVersion` (uint16, appended LAST; 0 == 1).
  Pinned at registration through `registerModeWorld` / `registerOpenModeWorld`
  (validated: `engine.rulesModule(v)` must exist, else `UnknownRules`), frozen
  with the spec; `registerEntryWorld` copies the parent spec, so entries
  inherit the open world's version. `worldRules(worldId)` view. WorldCampaign:
  the same field through `registerWorldMode`, `worldRules(worldId)` view.
  (A plain racing world that wants v2 registers an all-zero mode + the pin.)
- `CampaignLib.rulesOf / bindTo / race`: every car a world CREATES is bound to
  its version while fresh (`bindRules`, skipped for v1 and on rebirth into the
  same world-keyed id) and every race runs `runRaceRules(v)`; v1 keeps the
  exact old calls (`runRace`, no bind) — every existing world is byte-exact.
- Wired in: WorldCampaign (bud/train/trial), MirrorChapter (world's version),
  WorldLoops (daily; ghost wager — a pinned world uses its own frozen-clone
  slot `frozenCarIdFor(player, v)` because a binding is permanent per car),
  CommunityCampaign (`_mode` seam: bud/train/trial/ghost trial),
  CommunityLoops (daily), InvertedGhost (BRAIN clone bound; SCRIPTED validated
  with `validateScriptRules(v)`), WagerEscrow (content `worldId` -> the world's
  version snapshotted at propose/create; clones bound; every 1v1 and bracket
  match via `runRaceRules`). The engine also gained `beginRaceRules`
  (chunked race under a pinned version; each chunk re-checks the module
  codehash and runs under the 30M cap). CAVEAT: the chunk loop's stop rule
  (`QRaceRunner._allDone`) is v1's — a module with a different end condition
  would need a runner change to be chunkable (WagerEscrow no longer chunks).
- Scripted cars stay unbound (always v1-bound); in a v2 world the v2 module
  runs them (it must implement the scripted policy or refuse them).
- Tests: `test/RulesPinning.t.sol` (registry validation + inheritance; CC v2
  world binds + trains/trials/daily under v2 while the same content unpinned
  stays v1; IG BRAIN ghost + entry buds bound; WorldCampaign; a HOSTILE v2
  module that forges every write flag and forces duel learning cannot change
  the v1 world ghost or the pet through WorldCampaign + WorldLoops; WagerEscrow
  1v1 + bracket match run the pinned version; beginRaceRules chunked ==
  one-shot).

## 7.2 v1 amended in place, pre-deploy (2026-09-30)

Nothing is deployed, so these NN / carry fixes changed rules v1 directly (the
§7.1 "ship as a pinned version" advice applies once v1 is live). Every one is
mirrored in demo/engine.js ENGINE.chain (DemoParity byte-exact) and measured
in research/dailies-difficulty.md §5:
- NN decode (QBrainLib): route flag 7 -> Normal + per-direction WORK column
  (59 + 4d); carry holding bit -> HOLD col 57 (research/sensor-abi-v1.md).
  Observations without flag 7 / bit 16 decode identically; Genesis starters'
  W1/W2 driving is byte-identical (test/SenseFix.t.sol, pinned digest).
- Per-car items under ACTOR deliver credit (QRaceRunner alloc, QRulesV1
  itemLayer); TEAM credit keeps one shared layer.
- CARRY WORK DONE (QRulesV1): empty hands + empty item layer -> the car is
  done; an EVENT_COUNT race ends when every car is done (loop and the chunked
  `_allDone` agree).
- Learner (BrainLearner + TDLearner): pickup hindsight credit (a delivered
  item pays deliverReward/2 to its pickup step, ACTOR credit); kinds 0-2 drop
  the P1 final-wall stamp in EVENT_COUNT races (`p1Wall`).
- Ranking (QRaceRunner.rankCars, EV_DELIVER): equal deliveries -> done first.

## 7.3 v1 learner amended in place: lower-bound JUMP target (2026-10-03)

Pre-deploy, like §7.2; mirrored in demo/engine.js (DemoParity byte-exact);
measured and pre-registered in research/campaign-trials.md §22.
- Learner (BrainLearner + TDLearner): the NN reverse pass also accumulates
  the realised discounted return of the race (`QBrainLib.returnStep`, the TD
  target's own scale and rounding) and hands it to `trainStepMLP9`.
- `QBrainLib.trainStepMLP9`: under a nonzero nnTrainMask, a masked-in JUMP
  step (action 8) trains toward max(TD target, realised return) — a lower
  bound on Q* in a deterministic solo race. Its bootstrap otherwise reads the
  frozen movement heads at the landing cell, whose observation is aliased with
  a W1 start cell. Every other column, every frozen step, mask 0, kinds 0-2
  and kind 4 are unchanged, so W1 / W2 training and every non-JUMP verb are
  byte-exact (twin logs identical; W4 trains byte-identically).
- Retired after measurement (not shipped): the same lower bound on the fire
  columns, Monte-Carlo verb targets, lower-bounded sense rows, fire columns
  born as copies of the movement columns (with or without a bias toll),
  frozen cone rows, and a lower-bound or WORK-as-goal change for W5.
