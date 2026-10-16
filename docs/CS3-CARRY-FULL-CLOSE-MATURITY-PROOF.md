# Carry full-close maturity: reachable-state argument and bounded queue model

**Date:** 2026-10-16. **Status:** source-linked induction reviewed; both Quint files typecheck, seven directed model runs pass, bounded simulation finds no violation at a 20,000-sample budget, and five intentional negative controls fail their expectations. Historical dynamic-mode validation remains qualified: original 49 passed with selected-input metadata matching, but runtime resolution/executed bytes remain unproven; candidate stopped after 42 passes at the disk guard. Four subsequent native diagnostics passed, with selected source/metadata/saved-template verification and extracted replay complete ([native validation](CS3-CARRY-NATIVE-MATURITY-VALIDATION.md)). Installed immutable-runtime equality and broader integration remain unproven. This is not an all-source machine-checked proof, a Solidity mutation kill rate, or production adoption.

The question is whether the existing full-close path can fail its post-expiry `fromMature > _matureExposure` guard on an initialized, valid reachable ledger, and whether its final state matches the proposed immediate reset. Merely assuming `m + p = beforeExposure` does not answer that question: the queue must inductively establish that expiration removes a nonnegative prefix amount at most `p`, while finite-width intermediates remain valid.

The source baseline is `contracts/vaults/CuratorCarryLedger.sol`, SHA-256 `fec1a31a6931c482f8c92aca32c366a65790624b949a8c1a4ce581c232b7cba8`. The scratch candidate SHA is `49d785b0ec4081db10e018ccf6824dd8907dc0881e2b65c9cc135adf57cc0c13`; it inserts the zero-after specialization **after** the tracked-before validation. Source line references below refer to that original baseline. Production Solidity and existing tests are outside this artifact's edit scope.

## Claim, premises and representation

Consider initialized zero storage and any finite sequence of successful Registry-authenticated exposure checkpoints with nondecreasing EVM timestamps. Preserve the outer timestamp/exposure cap/before-state/integral checks, Solidity checked arithmetic and transaction rollback. Exclude arbitrary storage corruption, upgrades/delegate writes and alternate mutation entry points. The claim concerns successful reachable state; it does not remove any caller validation or grant new authorization (`initialize`:183–202; `recordExposureCheckpoint`:411–445).

Write `h`, `t`, `L`, `B`, `V`, `m` for head, tail, physical lot list, amount base, weighted-timestamp base and stored mature exposure. A physical lot has timestamp `τᵢ`, cumulative amount `Cᵢ` and cumulative timestamp amount `Wᵢ`. Define `C₋₁ = W₋₁ = 0`, `dᵢ = Cᵢ − Cᵢ₋₁`, and `p = Cₜ₋₁ − B` for a nonempty active queue, else zero. `E` is latest live exposure.

The induction invariant is the following **representation**, not only an accounting equality:

1. `0 ≤ h ≤ t ≤ |L|`. Empty means the canonical reset form `h=t=B=V=0`; physical `L` need not be empty. No condition requires inactive entries at indices `i ≥ t` to be zero or sorted (`_resetMaturing`:977–982).
2. The **entire retained logical prefix `[0,t)`**, including expired entries before `h`, has strictly increasing uint64 timestamps and strictly positive integer increments `dᵢ ≥ 1`. For every prefix entry, `Wᵢ − Wᵢ₋₁ = dᵢ τᵢ`. All prefix timestamps are at most the latest accepted checkpoint time. This is stronger than ordering only `[h,t)`.
3. For nonempty state, `B=Cₕ₋₁`, `V=Wₕ₋₁`; at `h=0` both bases are zero. Thus `p=Σᵢ∈[h,t) dᵢ` and `pendingTimestampAmount=Σᵢ∈[h,t) dᵢτᵢ`. The source totals are the same telescoping differences (`_maturingTotals`:969–975).
4. `0 ≤ B ≤ m` and `m+p=E`. Therefore, while nonempty, `Cₜ₋₁=B+p ≤ m+p=E ≤ CAP`, where `CAP=uint256.max/uint64.max` (`:22–23,413–415`). Every earlier retained cumulative amount is at most the last one. Bases and mature/pending are nonnegative.

Initialization leaves these fields/arrays zero and records no exposure checkpoint (`:183–202`). Equal before/after calls validate and return without modifying maturity/history (`:419–425`); this includes zero-to-zero. The original tracked-before check remains mandatory (`:836–839`). The argument does not assert that arbitrary storage satisfying only the tracked-before equality satisfies the stronger representation.

## Induction over actual queue mutations

| Source transition | Preservation argument |
|---|---|
| New-timestamp append (`_appendMaturityLot`:900–920) | For positive added amount `a`, append at `t`, or overwrite the first inactive slot if physical capacity remains. The new cumulative pair is prior pair plus `(a,a·now)`. If the queue was empty, reset supplies zero bases. If nonempty and timestamp differs from the previous tail, nondecreasing checkpoint time makes it strictly greater. Earlier logical prefix entries are unchanged. `m` and `B` do not decrease; `p` and `E` increase by `a`. |
| Same-timestamp merge (`:902–908`) | Only the final cumulative pair increases by `(a,a·now)`. Its timestamp and predecessor pair do not change, so the final increment remains positive and its weighted identity remains exact. All earlier prefix entries remain valid. This also holds after a partial tail truncation. |
| Expire prefix (`_matureExpired`:857–870) | Ordered timestamps make `_firstMaturityAfter(cutoff)` select exactly `[h,k)`. Put `q=Cₖ₋₁−B=Σᵢ∈[h,k) dᵢ`. Positivity gives `0≤q≤p`. The surviving queue has new bases `(Cₖ₋₁,Wₖ₋₁)` and head `k`, pending `p−q`, mature `m+q`; `m+p=E` and `B≤m` are preserved because base and mature increase by the same `q`. If all expire, reset zeroes the bases/head/tail instead. Array entries are untouched. |
| Consume zero pending (`_consumeNewest`:923–927) | Returns zero with no queue change. Canonical empty state is retained. |
| Consume all pending (`:928–931`) | Resets the four queue scalars and returns the entire pending amount, without writing `L`. If further removal reaches mature exposure, it happens only **after** this reset, so `B=0≤m` still holds when mature decreases. |
| Consume a proper newest suffix (`:932–945`) | Remaining `r` satisfies `0<r<p`, hence target `T=B+r` lies strictly above base and below the last cumulative amount. The first cumulative amount at least `T` is an active boundary `i`. Exact-boundary consumption only lowers `t`. Otherwise source sets `Cᵢ=T` and **recomputes** `Wᵢ=Wᵢ₋₁+(T−Cᵢ₋₁)τᵢ`, using base when `i=h`. The boundary increment stays positive; the shortened logical prefix preserves timestamp order and weighted identities. `m` and bases remain unchanged; remaining pending and `E` decrease by the same amount. Stale physical entries beyond new tail are retained. |

The `B≤m` clause is load-bearing: mature exposure cannot decrease while pending survives, because newest pending is consumed first. Prefix cumulative coordinates therefore **do not grow without bound independently of current exposure**. Their bound follows from this invariant, not from the exposure cap alone.

A partially shortened boundary followed by a same-timestamp merge preserves its recomputed weight, including `h>0`. A subsequent different-timestamp append overwrites only the first inactive slot. After a full reset, refill starts at index zero with zero prior pair; later stale physical slots remain inaccessible until overwritten. These transitions establish the whole-prefix invariant by induction, rather than assuming valid prefix differences as an initial algebraic premise.

## Full close and the skipped guard

For a changed checkpoint with `afterExposure=0`, let pre-state be `(m,p)` and let `q` be the expired prefix established above. The outer before check and tracked-before check supply `removed=beforeExposure=m+p`. Expiry produces `m'=m+q`, `p'=p−q`.

```text
q ∈ [0,p]                 from the positive ordered prefix invariant
removed = m+p ≥ p−q       since m,q ≥ 0
fromMaturing = p−q        Math.min consumes every remaining pending unit
fromMature = (m+p)−(p−q) = m+q = m'
old guard: fromMature > m' is false by equality
final mature = 0; head = tail = base = weightedBase = 0
```

No partial boundary write can occur in this full-close path. Expiry writes only scalar metadata; consuming all pending resets scalars; consuming zero pending is inert. Thus **the entire physical lot list is unchanged**, including its inactive contents and length. The candidate resets the same scalars, sets mature to zero and also leaves that same physical array untouched. This is stronger than comparing only visible exposure totals, and makes subsequent overwrite/refill behavior identical (`:857–870,923–945,977–982`).

Both full-close paths preserve grace fields. An increase initializes grace only if `graceStartedAt==0`; a timestamp-zero increase can leave that sentinel zero, allowing later reinitialization. This existing sentinel behavior is preserved. For nonzero initialized grace, close/refill does not restart it. The model includes timestamp zero and separately tests a nonzero grace latch (`:844–847`). The checked `now + MATURATION_DURATION` overflow near uint64 maximum remains an accepted-increase precondition, not a relaxed policy; full close does not perform that addition.

After old full close, `_maturityStateAt(now)` has zero stored mature and zero pending/weighted totals, so it returns `(0,0,0,0)` and the old maturity event is `MaturityExposureUpdated(now,0,0,0)`, exactly the candidate event. Its interval checks cannot newly fail at this cutpoint: the outer validated timestamp is the current block time and no earlier than the last checkpoint. No intermediate expiry event exists (`:853–855,873–898`).

## Finite-width intermediates and common outer behavior

Let `U=uint256.max`, `T=uint64.max`. The invariant gives `Cᵢ≤Cₜ₋₁≤E≤CAP` for retained prefix entries. Positivity and `0≤τᵢ≤T` give `Wᵢ=Σⱼ≤ᵢ dⱼτⱼ≤T·Cᵢ≤T·CAP≤U`. New append/merge coordinates obey the same bound using **post-change** capped exposure. Partial truncation reduces cumulative coordinates; expiry takes valid prefix differences. Moreover `m+q≤m+p=E≤CAP`. Thus the old full-close expiry intermediates and tracked-before sum cannot overflow on this representation.

Pending timestamp differences and expired-prefix differences are sums of nonnegative active terms, each at most `p·T≤U`. For unexpired amount `y`, exact weighted age is `Σ dᵢ(now−τᵢ)`, with `0≤now−τᵢ<D`, so `0≤age≤yD` and eligibility `mature+floor(age/D)≤E`. The actual multiplication `y·now` is bounded by `CAP·T≤U`; its timestamp-sum subtraction cannot underflow. This proves the skipped final full-close view has no arithmetic failure on reachable state, not merely that its mathematical result is zero.

Binary search midpoint bounds need **retained-prefix** order, not active-only order. Strictly increasing timestamps from `0..T` give `t≤T+1`, hence `h+t≤2(T+1)<2^256`. Independently, positive integer increments give `t≤Cₜ₋₁≤CAP` while nonempty, so `h+t≤2CAP<U`. Midpoints and `mid+1` therefore fit. The source binary searches maintain the usual half-open interval; strictly increasing timestamp/cumulative prefixes ensure the selected cutoff/boundary exists as used above (`:948–967`). The model implements the actual binary update, not merely a linear search oracle.

Outer exposure history/integral checks execute before either inner path. Timestamp cap, exposure cap, before-state equality, elapsed multiplication and cumulative-integral overflow rejection are unchanged (`:411–436`). A close can still be rejected by these common checks; this argument does not waive them. After equivalent inner state, same-time history coalescence versus later append is the same shared code, followed by the same `ExposureCheckpointed` event (`:437–445`). Source event order is maturity update before outer exposure update. The model retains both event payload lists plus an alternating event-kind stream, and exact same-time/history projections; because outer code is deliberately shared in the model, that projection is not independent verification of its Solidity implementation.

## Executable model, catalogue and observed checks

The new [carry_full_close_maturity.qnt](../specs/quint/solidity_lift/carry_full_close_maturity.qnt) retains physical lots, logical head/tail, both bases, mature/live exposure, grace, history and event streams. It uses exact integers, duration `D=4`, amount domain `0..6`, time `0..12`, physical capacity five, and random traces of a separately chosen finite length. It models valid accepted exposure transitions and time advance; arbitrary invalid callers/storage, non-maturity ledger state, gas and custody are outside scope. Candidate checked-output bounds gate acceptance; **the old full-close guard/output bound is not an action precondition** and is checked by invariants instead. In particular, `uints(candidate)` filters shared coordinate/history bounds, so `inv_uint_bounds` is not independent evidence that shared append/partial arithmetic cannot overflow; the source-linked induction above carries that finite-width bridge.

The formal-verification property catalogue was read before authoring. It has no queue/maturity reachability theorem. Existing `specs/quint/solidity_lift/carry_spine.qnt` models coverage accrual and gain splits, not this representation. The existing eight Solidity equivalence tests cover sampled real-ledger behavior but do not themselves establish inductive reachability. No catalogue/skill file is modified by this scoped artifact.

| New model predicate | Obligation |
|---|---|
| `inv_representation`, `inv_mass` | Canonical empty state, whole-prefix order/positive weighted increments, exact active sums and tracked mass |
| `inv_expiry_prefix` | `0≤q≤p`, expiry preserves representation and tracked mass |
| `inv_prefix_arithmetic_bounds`, `inv_uint_bounds`, `inv_prefix_time_bound` | `B≤m`, capped cumulative amount/weighted bounds and safe index domain |
| `inv_weighted_age` | Nonnegative weighted age and eligibility no greater than live exposure |
| `inv_history`, `inv_event_order` | Integral/coalescence relationships and maturity-before-exposure order |
| `inv_equivalence`, `inv_full_guard`, `inv_full_backing_grace` | Exact old/candidate state equality; skipped guard equality; physical backing array/scalars/grace preservation |

Seven deterministic positive runs cover merge; expired-prefix plus head-relative partial boundary and merge; mixed-expiry full close; same-time close/refill; fully expired close and later refill; exact-boundary truncation/stale-slot reuse; exact expiry/history coalescence. They end in `Test`. Five deliberately failing runs live separately in [carry_full_close_maturity_negative.qnt](../specs/quint/solidity_lift/carry_full_close_maturity_negative.qnt): bad base, timestamp prefix, reset backing-array deletion, dropped event and grace reset. These are **model fault injections**, not Solidity mutants and not a Solidity mutation kill-rate claim.

Local tool inspection found Quint at `/opt/homebrew/bin/quint`; parent independently checked version 0.32.0. Lean/lake proxies are unusable with the present toolchain access; no installation or Lean build is proposed. No Z3/CVC5/Apalache executable is available on PATH. The parent executed the checks with a 128 MiB Node heap and the TypeScript backend where applicable; the author did not launch a model runner/compiler. Raw outputs remain outside canonical generated artifacts. The observed commands were:

```sh
NODE_OPTIONS=--max-old-space-size=128 /opt/homebrew/bin/quint typecheck specs/quint/solidity_lift/carry_full_close_maturity.qnt
NODE_OPTIONS=--max-old-space-size=128 /opt/homebrew/bin/quint typecheck specs/quint/solidity_lift/carry_full_close_maturity_negative.qnt
NODE_OPTIONS=--max-old-space-size=128 /opt/homebrew/bin/quint test specs/quint/solidity_lift/carry_full_close_maturity.qnt --backend=typescript --seed=1475 --max-samples=1
NODE_OPTIONS=--max-old-space-size=128 /opt/homebrew/bin/quint run specs/quint/solidity_lift/carry_full_close_maturity.qnt --backend=typescript --invariant=safety --max-samples=20000 --max-steps=20 --seed=1475
```

Each negative control ran independently with an **expected nonzero exit caused by its expectation**, not a parser/runtime error:

```sh
NODE_OPTIONS=--max-old-space-size=128 /opt/homebrew/bin/quint test specs/quint/solidity_lift/carry_full_close_maturity_negative.qnt --backend=typescript --seed=1475 --max-samples=1 --match=badBaseCounterexample
NODE_OPTIONS=--max-old-space-size=128 /opt/homebrew/bin/quint test specs/quint/solidity_lift/carry_full_close_maturity_negative.qnt --backend=typescript --seed=1475 --max-samples=1 --match=badPrefixCounterexample
NODE_OPTIONS=--max-old-space-size=128 /opt/homebrew/bin/quint test specs/quint/solidity_lift/carry_full_close_maturity_negative.qnt --backend=typescript --seed=1475 --max-samples=1 --match=badResetBackingCounterexample
NODE_OPTIONS=--max-old-space-size=128 /opt/homebrew/bin/quint test specs/quint/solidity_lift/carry_full_close_maturity_negative.qnt --backend=typescript --seed=1475 --max-samples=1 --match=badEventCounterexample
NODE_OPTIONS=--max-old-space-size=128 /opt/homebrew/bin/quint test specs/quint/solidity_lift/carry_full_close_maturity_negative.qnt --backend=typescript --seed=1475 --max-samples=1 --match=badGraceCounterexample
```

The parent observed both typechecks exit 0, all seven directed positive runs pass, and simulation exit 0 after 131.08 seconds with seed 1475, `--max-samples=20000` and `--max-steps=20`. **20,000 is the configured sample budget, not an independently counted number of completed traces.** Each of the five selected negative controls exited 1 with `QNT508` at its expectation. The isolated `badPrefixPreconditionsWitness` passed, separately establishing that the corrupted-prefix example still satisfies its weighted identity, mass and uint predicates before the representation failure. That scratch witness does not change the canonical model pins.

| Evidence | Local record and identity |
|---|---|
| Model inputs | Positive SHA-256 `df5390fc1138d1f21db7ead08f9403b1e15ba9ff1c9944730f1d101da295993b`; negative `f9dd4bb0caf323cef3d846e94ec9fd66594ebaede068a1adb4921f5421242e42` |
| Typechecks, positive runs, simulation and five negative controls | [Epoch 2 phase records](experiments/carry-maturity-proof/model/epoch2/); each JSON records the exact command, source pins, exit code, guard status and raw-log SHA-256. Positive log `7cca0611ed7df5b6dc1d5ac3395b1f03dec06260627a6b93d29dc02a148fd25c`; simulation log `995a55b49045c59fe057a2ac2cb028771b2991f1c6276375ee3f05d837cd6ee7` |
| Isolated prefix witness | [Parent result](experiments/carry-maturity-proof/model/prefix-witness/PARENT_RESULT.json), exit 0; witness SHA-256 `80898a8ec986a930a5a6d1515167cb78ebede6be20da80e0bbe4d97837bbc4b7`; log `05daca9248d49cb734bed1d61734043d2220004105008104dbcc927dea84d0a6` |

These are bounded checks of the written model within its domains and sampled execution budget. The source-linked induction supplies the reachable-state and finite-width argument; the machine checks do not independently prove that the model faithfully translates every Solidity transition. Separate review found no reachable counterexample, which is not an unbounded machine proof. Neither this evidence nor the existence of the files closes production substitution or broad validation gates.

## Preparation repair log

The parent positive-file typecheck exited 1 before model execution: six `QNT101` naming errors (helper `append` and five bindings named `next`) conflict with Quint built-ins. The helper is renamed `appendLot`, exposure bindings `nextExposure`; the two negative-module state bindings are proactively renamed `nextState` for the same namespace rule. No transition, assertion, bound or scenario was changed. Historical failed inputs and the raw failed check are copied under [failed-typecheck](experiments/carry-maturity-proof/model/failed-typecheck/); the raw log has SHA-256 `f998f1be979bc08a765dc6dbca90cf2219de56f35c4d4457a4043860f18102d5`. The failed epoch remains historical; the corrected inputs subsequently passed both parent typechecks as recorded above.

## Actual-ledger validation and remaining identity boundary

The new [CarryFullCloseMaturityInvariant.t.sol](../test/CarryFullCloseMaturityInvariant.t.sol) exercises an actual initialized ledger through an authenticated unit Registry/vault handler seam. Four stateful invariants inspect actual queue storage and independent live integration; three directed tests cover all six selected actions and fixture fault detectors. It does not claim production Registry/draw wiring or a Solidity mutation kill rate. Current test SHA-256 is `b9026b2ec8f30ae13670a9658a3c2a30609c5588e807ee920a94b4ce2415ca46`.

The first original run compiled, passed the existing 34 ledger tests and eight equivalence tests, then failed invariant setup with panic `0x32`: **42 passes and one setup failure**, not 49 executed results. A captured [setup trace](experiments/carry-maturity-proof/solidity/original-invariant-setup-trace.log) and [formatter before/after diff](experiments/carry-maturity-proof/formatter/carry-maturity-invariant-format-check.log) identified a formatter semantic defect: inline compound blocks lost braces, making the storage-lens return unconditional before lot-array allocation. Five other blocks also changed scope: young-only weighted age, failed-call return and three event early-return guards. Explicit multiline blocks restore the original grouping; a later cosmetic edit only braced the single mature increment. No assertion, production source, cap or size limit was weakened. Failed test SHA-256 `a03754047a9ed82decbb5b1c69cef146d4dfc1883960ed797759732b4d0d9e1a`, both 40-file input closures and raw logs remain in [failed-setup-before](/private/tmp/carry-maturity-focused-validation/failed-setup-before/); setup trace SHA-256 is `359b8bce00f110dd819221ea62d53ad9596a5bf384cd61e25feb2256d2ee5cc6`. The [six-block patch](experiments/carry-maturity-proof/solidity/control-flow-repair/repair.patch) and [manual cosmetic patch](experiments/carry-maturity-proof/solidity/manual-cosmetic-format/manual-format.patch) preserve all non-brace tokens. The parent [reproduced the inline-control-flow defect separately](experiments/carry-maturity-proof/formatter/reproduction/PARENT_RESULT.json); production files were not formatted in this work.

| Historical dynamic-mode parent validation | Observed boundary |
|---|---|
| Repaired original, canonical configuration | 49 passed, 0 failed, 0 skipped: 34 ledger + 8 equivalence + 7 invariant-suite tests. [Result](experiments/carry-maturity-proof/solidity/original-all49-repaired.json); raw log SHA-256 `fc2b1a13a4f6209160565658cb46377089a910393bbc8985fb3d159d48dabbe8` |
| Repaired candidate, same configuration | Guard exit 86 after 42 passes (34 ledger + 8 equivalence); **no completed invariant suite**. [Result](experiments/carry-maturity-proof/solidity/candidate-all49-repaired.json); raw log SHA-256 `2cdd971a5c18c8ce9f2a542920b4353499af1cfd4eec1093e1cdfca8b51be842` |
| Broader selected integration (212-fixture family inside the broader selection), parent session 2072 | Disk-guard abort before any runtime tests; no integration pass claim. Reviewed expected selection is 284, not an observed count |

Both focused result records pin [MANIFEST_REPAIRED.json](experiments/carry-maturity-proof/solidity/MANIFEST_REPAIRED.json), SHA-256 `44c1c98777cd7c23c25647d7ff61cb22ac7f86e4f85e4d06d4a63d6c11b5c51a`, and report source inputs unchanged afterward. Their command, from each variant root, was:

```sh
/Users/EBmic/.foundry/bin/forge test --offline -j 1 --fuzz-seed 0x5c3 --fuzz-runs 256 --match-contract '^(CuratorCarryLedgerTest|CarryFullCloseMaturityEquivalenceTest|CarryFullCloseMaturityInvariantTest)$' -vv
```

The canonical configuration enables `dynamic_test_linking=true`. A [new selected-input identity check](experiments/carry-maturity-preprocessor-identity/README.md) records the parent’s independent reconstruction using three Git-blob-pinned Foundry source files: the sole ledger constructor replacement plus the extracted helper template produce 19,262 bytes, SHA-256 `489574f6a20ab649a59689d36357bb0448b5d2898a1afb42c9b2bc245656d775`, whose Ethereum Keccak-256 matches the selected Test, Handler and helper49 metadata. The standalone Ledger metadata matches its original raw source. The HIR parameter 49 was observed, not independently numbered. The first replay-verifier run failed its whole-object metadata comparison: typed serialization omitted empty ABI outputs and root NatSpec strings, and rendered empty-context remappings without a leading colon. The [preserved failure and separate parent diagnosis](experiments/carry-maturity-preprocessor-identity/metadata-diagnosis/MANIFEST.json) establish that source hashes, compiler and other settings agree, and exact raw metadata binds to each selected saved runtime artifact’s CBOR/IPFS digest. The corrected verifier permits only those recorded normalization categories, checks all other fields, and requires that raw-metadata binding after its source-hash checks. The [parent then executed it](experiments/carry-maturity-preprocessor-identity/corrected-parent/PARENT_TESTS.json): the positive check exited 0 with exact processed-input identity, unchanged inputs and 14/11/12 Test/Handler/Ledger normalizations; a matching wrong source hash in both metadata representations exited 1 at the expected processed-source check, and a raw-NatSpec-only edit exited 1 at the saved-runtime CBOR/IPFS binding. These are selected saved-input/artifact checks, with no compiler or EVM execution. For those historical dynamic runs, runtime ledger artifact resolution, the bytes actually executed and all 49 dependency identities remain unproven. The historical original 49-pass observation remains configuration-scoped evidence, not fully authenticated execution or a stale-input proof. Four later native diagnostic runs passed: original/candidate all49 each pass 49, and original/candidate focused10k each pass 8. Their source-keccak/metadata/selected saved-template consistency checks and fresh extracted replay also pass, with explicit installed immutable-runtime and whole-project limits in the [current native validation memo](CS3-CARRY-NATIVE-MATURITY-VALIDATION.md). This later evidence does not retroactively authenticate the earlier dynamic runs. Broader integration remains uncompleted. Canonical production remains unchanged, the candidate is not adopted, and the six architecture gas failures remain open ([committed gas evidence](CS3-CARRY-COMMITTED-GAS-EVIDENCE.md)). The [selected evidence bundle](experiments/carry-maturity-proof/README.md) contains byte-exact records and a per-payload [origin/hash manifest](experiments/carry-maturity-proof/MANIFEST.json). The full80-file failed source closure remains local-only at the qualified `/private/tmp` link above; it is not included in that bundle. Internal absolute paths in copied records preserve provenance, not a portable execution environment.
