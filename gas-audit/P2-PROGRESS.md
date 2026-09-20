# P2 — behaviour-CHANGING proposals, batch 2 (owner ruling pending)

Worktree `.claude/worktrees/gas-audit-liquidation`, branch
`proposal/liquidation-gas-behavioral`, continuing from `290d8996`
(P1 = D1/D2/D10/D14 already committed).

**Nothing on this branch is merged.** Each item is its own commit, independently
revertible, and does not depend on a later item. Items change behaviour ON
PURPOSE; every edited or removed test assertion is listed in its commit body.

Items: **D3** engine result handoff via EIP-1153 transient storage ·
**D4** per-liquidation oracle price cache in Cdp transient storage.

Baseline for gas: `gas-audit/results/membrane-isolate-P1-D14.json` at `290d8996`
(S2 steady **629,870** · S2 steady fee0 **613,079** · S1r steady 678,819 ·
S1r steady fee0 **662,028** · S7d **689,892**). The `--isolate` snapshot is
ALREADY net of EIP-3529 refunds — never subtract `__refund` from it.

## Status

| item | code | build/sizes | ABI | suites | traces | gas | deploy sims | commit |
|---|---|---|---|---|---|---|---|---|
| D3 | done | done | done | done | done | done | done | see below |
| D4 | done | done | done | done | done | done | done | see below |

**Headline for the ruling:** D3 is a clean −28,482 on every scenario. **D4 is
oracle-dependent and is a REGRESSION against a cheap oracle** — −22,097 on the
real Oracle + ChainlinkAdapter stack (S7d), but **+1,129 on the gas suite's stub
oracle** (S2 / S1r) and **+22,580 on the 20-position batch**. The memo's
bookkeeping costs a measured 3,602 gas per liquidation; it only pays when the 7
redundant reads it removes cost more than that, i.e. above ~515 gas per oracle
read. Details in the D4 section.

## Environment notes (carried from P1, re-confirmed)

- Every `forge` command needs `--skip CuratorAprRate.t.sol`. ONE forge process at
  a time; a full build here ran ~18 min this session.
- `forge inspect <C> storageLayout` INVALIDATES the build cache — run it LAST,
  after the gas snapshot, the traces and the full suite.
- A full `forge test` OVERWRITES the un-suffixed `gas-audit/results/attr-*.json`
  and `slots-*.jsonl` baselines. Restore with `git checkout --` after every run.
- Data volume: 1.8 GiB free at session start and still 1.8 GiB after the D3
  build. Watch it (N2 lost an hour to a solc OOM-kill at 100%).
- `--match-test` matches the full signature: anchor as `^test_NAME\(\)`, not
  `^test_NAME$` (the `$` form silently matches nothing).

---

## D3 — hand the liquidation result over in EIP-1153 transient storage

### Design

`LiquidationResult internal _lastResult` (6 persistent slots: `positionId`,
`owner`, `debtRepaid`, the packed `{fullyLiquidated, valid, timerOnly}` byte
triple, and the two dynamic-array heads) is replaced by seven `transient`
scalars plus a manual transient element layout for the two arrays, exactly the
pattern `contracts/LqProfileRegistry.sol:1083-1110` ships for the draw session
(`transient` is value-types-only in solc 0.8.28):

```
uint256 transient _lrPositionId   address transient _lrOwner
uint256 transient _lrDebtRepaid   bool    transient _lrFullyLiquidated
bool    transient _lrValid        bool    transient _lrTimerOnly
uint256 transient _lrRemLen       elements at _LR_{DENOM,AMOUNT}_BASE + i
```

One length serves both arrays because they are only ever pushed in lockstep.
The bases are keccak-derived, so they are disjoint from the compiler-assigned
sequential transient slots of the seven scalars AND from
`ReentrancyGuardTransient`'s own keccak-derived guard slot.

### Write sites — 1:1 map, nothing else touched

| before | after | branch |
|---|---|---|
| `:993` `_lastResult.valid = false` | `_lrValid = false` | top of `_runLiquidation`, every call |
| `:1022-1029` 6 field writes + 2 `delete`s | 6 scalar writes + `_lrRemLen = 0` | timer-only / SavedByDelay early exit |
| `:1051-1056` 6 field writes | 6 scalar writes | `_stashLiquidationResult` |
| `:1086-1092` `delete` ×2 then `push` ×n | `_lrSet` ×n then `_lrRemLen = m` | `_stashLiquidationResult` array rebuild |

The array rebuild publishes the length LAST instead of zeroing it first. That is
indistinguishable to every reader: the only reader walks `i < _lrRemLen`, this
function makes no external call after `_collateralValueTotal`, and `liquidate`
is `nonReentrant` — so nothing can observe the intermediate state. A shorter
result still hides the tail an earlier liquidation in the same transaction left,
exactly as `delete` did.

**Batch safety** (the case the instruction singles out): `_lrValid = false` runs
at the top of EVERY `_runLiquidation`, and both stash sites re-stamp all six
scalars plus the length. Cdp only trusts a result when
`valid && rPid == positionId && rOwner == positionOwner`, which is the same
three-way guard as before. Nothing from position *n−1* can be mistaken for
position *n*.

### The ONE observable change

After the transaction ends, `lastLiquidationResult()` returns the empty/invalid
tuple `(0, address(0), 0, false, false, false, [], [])` instead of the last
liquidation's record. Signature, mutability and in-transaction values are
unchanged; `Cdp.sol:2122` reads it back in the same transaction and is
unaffected (confirmed in the traces — the `lastLiquidationResult()` staticcall
frame and its return value are byte-identical).

### Readers, swept before editing

- **On-chain:** `Cdp.sol:2122` only, via the inline `ILiquidationEngineResult`
  interface (`Cdp.sol:126-140`), inside the `try` whose `catch` is the
  legacy/mock full-close fallback. Same transaction, immediately after
  `liquidationEngine.liquidate(...)` returns. Unaffected.
  Nothing in `contracts/lens/`, `contracts/invariants/` or `script/` reads it.
- **`test/Cdp.t.sol:247-256` and `test/UsdcBlacklistAuction.t.sol:132-140`** are
  LOCAL MOCK engines' own implementations of the getter — the real engine is not
  involved and neither test body calls it directly. **Unaffected**, as the
  instruction predicted.
- **`test/W6Stage3LqVirtualBid.t.sol:581`** is the only after-the-fact reader of
  the REAL engine:
  `(,, uint256 debtRepaid,,,,,) = engine.lastLiquidationResult();` several lines
  after `engine.liquidate(...)`. **It still passes in the repo's default
  (non-isolate) mode** — the whole test function is one transaction, so the
  transient record is still live. Suite 13/13 green.
  **It only passes because of non-isolate mode**, and that is measured, not
  assumed: `forge test --match-path test/W6Stage3LqVirtualBid.t.sol --isolate`
  gives `12 passed / 1 failed`, the failure being
  `test_DebtDecrement_BacksTheBurn_ThroughTheRealCascade`:
  `debt repaid = escrowed bid + virtual fill: 0 != 76000000000000000000`.
  No assertion was weakened to hide this — it is reported as-is for the ruling.
  (The suite is never run under `--isolate` in CI; only `test/gas-audit/*` is.)

### Storage-layout move and the one test constant

`_lastResult` occupied slots 4-9, so every engine variable after it moves DOWN
by six. Confirmed with `forge inspect LiquidationEngine storageLayout` AFTER the
edit: `liqQueue`/`_residualDustValue` 10→4, `debtAuction` 11→5, `badDebtSink`
12→6, `transmuterAssign` 13→7, `positionView`/`_liqDebtMinimum` 14→8,
`collateralToken` 15→9, `feeExtractor`/`_liqFee` **16→10**, `ltvDiscoContract`
17→11, `cdtToken` 18→12, `protocolFeeRecipient`/`_liquidationDelay` 19→13,
`creditDenom` 20→14, `_timers` 21→15, `_instantMode` 22→16,
`lastLiquidationTimestampForAsset` 23→17. Slots 0-3 (the `MembraneAccessControl`
base) are unmoved. No proxy or upgrade path exists.

Repo-wide sweep for hard-coded ENGINE slots: exactly **one** —
`test/gas-audit/MembraneLiquidateGas.t.sol:203`
`ENGINE_FEE_EXTRACTOR_LIQFEE_SLOT`, updated **16 → 10**. That is the only test
edit in this commit. Its two `require`s (`engine.liqFee() == 0` and
`feeExtractor` preserved) make a wrong index a loud failure, and both fee0
scenarios pass — which is the runtime proof the new index is right.
`CDP_ORACLE_SLOT`, `COLLATERAL_DISCO_ORACLE_SLOT` and `test/Cdp.t.sol`'s
`_SLOT_FREEZE_TIMER` are not engine slots and were NOT touched. `script/` has no
`vm.store`/`vm.load`/`stdstore` at all.

### Results

**Sizes** (real `forge build --sizes --skip CuratorAprRate.t.sol`)

| contract | before (P1-D14) | after (P2-D3) | Δ |
|---|---:|---:|---:|
| **LiquidationEngine** | 21,784 | **21,565** | **−219** |
| Cdp | 54,297 | 54,297 | 0 |
| Debt | 7,193 | 7,193 | 0 |
| LiqQueue | 21,881 | 21,881 | 0 |
| LiquidationEscrow | 3,057 | 3,057 | 0 |
| LqProfileRegistry | 20,468 | 20,468 | 0 |

Engine ceiling 22,500 → **935 B of headroom**, and 686 B below where the engine
started this branch (22,251). `audit/size-baseline.txt` NOT touched: the engine
shrank again, and its baseline line is part of the known-stale pair in
GAS_DECISIONS P2.

**ABI** — `abi-LiquidationEngine-{before,after}-P2-D3.json`, 116 entries each.
Compared on full signatures (type + name + input types + output types +
mutability), sorted: **byte-identical, zero delta**, as expected.

**Gas** — `--isolate`, `membrane-isolate-P2-D3.json` vs `…-P1-D14.json`:

| scenario | P1-D14 | P2-D3 | Δ |
|---|---:|---:|---:|
| **S2 bandBreach steady** | 629,870 | **601,388** | **−28,482** |
| **S2 steady fee0** | 613,079 | **584,597** | **−28,482** |
| **S1r registryWired steady** | 678,819 | **650,337** | **−28,482** |
| **S1r steady fee0** (production shape) | 662,028 | **633,546** | **−28,482** |
| **S7d oracle real Chainlink adapter** | 689,892 | **661,410** | **−28,482** |
| S1 timerExpiry steady | 704,264 | 585,198 | −119,066 |
| S2 virgin | 879,954 | 703,988 | −175,966 |
| S3 3slots virgin | 1,100,929 | 924,963 | −175,966 |
| S3b walk30 virgin | 893,938 | 717,972 | −175,966 |
| S5 smallPosition steady | 598,537 | 570,055 | −28,482 |
| S6 batch N1 / N5 / N20 | 651,582 / 1,876,866 / 6,471,624 | 623,100 / 1,844,856 / 6,426,384 | −28,482 / −32,010 / −45,240 |
| S7b / S7c | 638,410 / 650,957 | 609,928 / 622,475 | −28,482 ea |
| C0 / C1 controls | 21,191 / 4,057 | 21,191 / 4,057 | **0** |

Against GAS_DECISIONS' −30,700 estimate for D3; measured **−28,482** net.

**REFUNDS MOVE, and that is expected** (same shape as P1-D2): the persistent
struct earned EIP-3529 `x→0` refunds when `_stashLiquidationResult`'s `delete`
cleared the array heads inside the same transaction. Removing the persistent
writes removes those refunds: **73,700 → 62,500** on every steady scenario
(−11,200), 1,474,000 → 1,250,000 on S6-N20. The `--isolate` snapshot is ALREADY
net, so this is fully priced into the −28,482; the gross saving was −39,682.
Virgin scenarios save far more (−175,966) because on a virgin engine all six
slots are fresh `0→x`; S1 timerExpiry saves −119,066 because that lane stashes
on both the arm and the expiry pass. Batch scenarios do NOT scale linearly: the
slots go warm after the first position, so N20 saves only −45,240.

**Traces** — `--isolate -vvvv`, all three scenarios, diffed against fresh
`-P2-BASE` traces generated at `290d8996` with bracketed gas / `gas:` /
wall-clock stripped. S2 505 lines, S1r 592, S7d 692.
**In all three, exactly four lines differ**, and they are all the harness's own
readout: the gas-measurement `Return`, the `(balance, gas, 0, refund, balance)`
tuple, and the `snapshotValue(..."__refund")` argument (73,700 → 62,500).
**No call line disappears** — D3 removes storage writes, not calls; the
`LiquidationEngine::lastLiquidationResult()` staticcall frame is still present
with an identical return value. Every call target, function, argument, `emit`
and protocol return value is identical.

**Suites** — full run, `forge test --skip CuratorAprRate.t.sol`:
**4,179 passed / 9 failed / 3 skipped (4,191 total)** — byte-identical counts to
the P1-D14 baseline, and the 9 failures are the documented PRE-EXISTING set
(8 × `UsdcBlacklistAuction` `AssetTokenAlreadyWired(USDC)` + 1 ×
`CoverageContainmentInvariants::test_handlerReachesRealCoverage_andIsBlockedOnTheDV`).
Named suites green: Cdp 127 · CdpInvariants 27 · LiquidationEngine 64 ·
LiquidationEngineInvariants 28 · LiquidationQueueWiring 3 ·
N1CdpThresholdToDelay 3 · Oracle 65 · OracleAdapters 18 (+1 skipped, pre-existing) ·
W6Stage3LqVirtualBid 13 · gas-audit 30.
**One test edit, zero assertion edits**: `ENGINE_FEE_EXTRACTOR_LIQFEE_SLOT`
16 → 10, forced by the storage-layout move.

**Deploy sims** — `DeployLiquidationCore.s.sol` and `DeployFullSystem.s.sol`
both print "Script ran successfully".

---

## D4 — per-liquidation oracle price cache in Cdp transient storage

### The waste, measured on the trace

One single-collateral liquidation made **11 oracle reads for 2 denoms**
(6 `getPrice` + 5 `isPriceSafe`), spread over four frames:

| where | reads | first or redundant |
|---|---|---|
| `liquidate` STEP 2b `_resolvePrices` | `getPrice(WETH)` | first |
| `liquidate` STEP 3 `_requirePriceSafe` | `isPriceSafe(WETH)` | first |
| engine → `accrueAndReadDebt` → `_creditPriceWithSource` | `isPriceSafe(CDT)`, `getPrice(CDT)` | first |
| engine → `positionCollateral` → `_liquidationPrices` + `_isPriceSafeView` + `_creditPriceForController` | `getPrice(WETH)`, `isPriceSafe(WETH)`, `isPriceSafe(CDT)`, `getPrice(CDT)` | **4 redundant** |
| `liquidate` tail `_assertPositionSolventPostOp` | `isPriceSafe(CDT)`, `getPrice(CDT)`, `getPrice(WETH)` | **3 redundant** |

On S7d those 11 frames cost **69,895 gas** (exactly the figure in the brief); the
7 redundant ones are **25,699** of it.

### Design — no oracle call is added, moved, or reordered

The memo lives in EIP-1153 transient storage, keyed by
`keccak256(base, epoch, denom)`; `_liqMemoEpoch` is non-zero ONLY while
`liquidate` is in flight. Every read helper therefore starts with one TLOAD and,
when the epoch is 0, falls straight through to the call it made before — so
`deposit`, `withdraw`, `increaseDebt`, `repay` and every view called outside a
liquidation are behaviourally untouched.

The critical constraint is that `tstore` is not allowed in a `view` function, and
every resolver (`_resolvePrices`, `_resolvePricesView`, `_requirePriceSafe`,
`_isPriceSafeView`, `_creditPriceWithSource`, `_assertPositionSolventPostOp`) is
`view`. The first cut solved this with three non-`view` twin functions and cost
**+1,407 B** on Cdp. That was thrown away for a form that adds no new resolution
logic at all: **every resolving call stays exactly as it is**, and the memo is
seeded from what those calls ALREADY returned —

- STEP 2b still calls `frozen ? _liquidationPrices(p, positionId) : _resolvePrices(p)`
  (same function, same branch, same `OracleNotSet`, same oracle-revert
  propagation); a following loop writes the returned `prices[i]` into the memo.
- STEP 3 still calls `_requirePriceSafe(d)`; *reaching the next line* is itself
  the verdict "safe" (or "no oracle wired", whose `true` is what
  `_isPriceSafeView` already returns), so that is what the memo records.
- `accrueAndReadDebt` calls `_creditPriceWithSource()` instead of its bare
  forwarder `_creditPriceForController()` — identical oracle calls in an
  identical position — and memoises only on `CreditPriceSource.Oracle`, which
  means `isPriceSafe` returned true AND `getPrice` returned non-zero in that very
  call.

Halved the growth to **+722 B**.

**Encoding.** Price: the raw price, `0` = not memoised. Safety: `0` = not
memoised, `1` = safe, `2` = unsafe (only `1` is ever written today, since the two
writers both write on a "safe" observation).

**Unsafe-price and reverting-oracle paths are preserved by NOT memoising them.**
A revert is never recorded on either axis and a zero price is never recorded, so
every degraded path re-queries the oracle and produces exactly the revert or
fallback it produces today. That is the "do not memoise failures" option from the
brief, chosen because it needs no extra sentinel and is trivially
behaviour-preserving: a miss is indistinguishable from today.

**Nothing leaks.** A fresh epoch per `liquidate` call means a batch re-reads once
per position. `_liqMemoEpoch = 0` at both normal exits (the `clearRecoveredTimer`
early return and the tail) means a later call in the same transaction never
consults the memo; a revert rolls the transient writes back on its own.

### The ONE observable change

Later reads within the same liquidation reuse the first read instead of
re-querying the oracle. Identical for Chainlink and TWAP sources (they cannot
move intra-transaction). It differs only where an oracle's answer could move
mid-transaction — e.g. an ERC-4626-unwrap source whose `convertToAssets` a venue
callback moves during the engine's Step-1.5 recall — and there it closes a
mid-transaction manipulation window rather than opening one.

### Results

**Sizes** (real `forge build --sizes --skip CuratorAprRate.t.sol`)

| contract | before (P2-D3) | after (P2-D4) | Δ |
|---|---:|---:|---:|
| **Cdp** | 54,297 | **55,019** | **+722** |
| LiquidationEngine | 21,565 | 21,565 | 0 |
| Debt | 7,193 | 7,193 | 0 |
| LiqQueue | 21,881 | 21,881 | 0 |
| LiquidationEscrow | 3,057 | 3,057 | 0 |
| LqProfileRegistry | 20,468 | 20,468 | 0 |

**Cdp GROWS by 722 B**, reported as instructed. Context for the ruling: Cdp is
30,443 B over EIP-170 already, `scripts/check-sizes.sh` is red for it on master
regardless, and P1's policy question P1 (may neutral gas edits grow Cdp?) is
still open. The smallest correct form was chosen — the first working
implementation was +1,407 B. `audit/size-baseline.txt` NOT touched (its Cdp line
is the other half of the known-stale pair in GAS_DECISIONS P2).

**Storage layout** — UNCHANGED. `transient` state variables do not occupy
persistent slots, and the runtime proof is that `CDP_ORACLE_SLOT = 29` in
`test/gas-audit/MembraneLiquidateGas.t.sol` still satisfies `_pointCdpAtOracle`'s
`require` in all 30 gas scenarios.

**ABI** — `abi-Cdp-{before,after}-P2-D4.json`, 254 entries each, **identical** on
sorted full signatures. `LiquidationEngine`'s ABI is unchanged by D4 too.

**Gas** — `--isolate`, `membrane-isolate-P2-D4.json` vs `…-P2-D3.json`.
**No refund changed on any scenario.**

| scenario | P2-D3 | P2-D4 | Δ | vs `290d8996` |
|---|---:|---:|---:|---:|
| **S7d oracle real ChainlinkAdapter** | 661,410 | **639,313** | **−22,097** | **−50,579** |
| S7c oracle TWAP shape | 622,475 | 618,493 | −3,982 | −32,464 |
| S7b oracle Chainlink shape | 609,928 | 608,644 | −1,284 | −29,766 |
| **S2 bandBreach steady** | 601,388 | **602,517** | **+1,129** | −27,353 |
| **S2 steady fee0** | 584,597 | **585,726** | **+1,129** | −27,353 |
| S1r registryWired steady | 650,337 | 651,466 | +1,129 | −27,353 |
| **S1r steady fee0** | 633,546 | **634,675** | **+1,129** | −27,353 |
| S1 timerExpiry steady | 585,198 | 586,327 | +1,129 | −117,937 |
| S2 virgin / S3 / S3b | 703,988 / 924,963 / 717,972 | 705,117 / 926,092 / 719,101 | +1,129 ea | −174,837 ea |
| S5 smallPosition steady | 570,055 | 572,602 | +2,547 | −25,935 |
| S6 batch N1 / N5 / N20 | 623,100 / 1,844,856 / 6,426,384 | 624,229 / 1,850,501 / 6,448,964 | +1,129 / +5,645 / **+22,580** | −27,353 / −26,365 / −22,660 |
| C0 / C1 controls | 21,191 / 4,057 | 21,191 / 4,057 | **0** | 0 |

**The crossover, derived from the traces (this is the number the ruling turns
on).** The item removes the SAME 7 reads everywhere; only their price differs.

| | 7 removed reads cost | net Δ | ⇒ memo bookkeeping |
|---|---:|---:|---:|
| S2 (stub `RW_Oracle`) | 2,473 | +1,129 | 3,602 |
| S7d (real `Oracle` + `ChainlinkAdapter`) | 25,699 | −22,097 | 3,602 |

The bookkeeping is a constant **3,602 gas** per liquidation (2 epoch TSTOREs at
entry + 1 at exit, 4 memo writes, 11 memo reads, each read/write paying a TLOAD
for the epoch plus a 3-word keccak). D4 therefore pays **iff a redundant oracle
read costs more than ~515 gas**. The gas suite's stub oracle charges 327-373 per
warm read and loses; the real Chainlink stack charges 3,655-3,693 and wins by
~9x; GAS_DECISIONS notes a Pendle-PT source is several times heavier still.
The batch scenarios lose most because the memo cost is per POSITION while the
stub's reads are warm across the whole transaction.
GAS_DECISIONS estimated "−~50,000 with the real Chainlink adapter stack;
−~7,000 on the stub" — **the real-stack figure was ~2.3x too optimistic and the
stub figure had the wrong SIGN.** Both estimates predate this measurement.

**Traces** — `--isolate -vvvv`, all three scenarios, diffed against the
`-P2-D3` traces (the commit before this item) with gas stripped.

| | removed lines | added lines |
|---|---:|---:|
| S2 | 24 | 2 |
| S1r | 24 | 2 |
| S7d | 68 | 2 |

The 2 added lines in each are the harness's own gas-measurement `Return` and its
`(balance, gas, 0, refund, balance)` tuple. **Every removed line is an oracle
frame or its return** — S2/S1r lose 6 `RW_Oracle::getPrice` + 5
`RW_Oracle::isPriceSafe`; S7d loses 6 `Oracle::getPrice` + 5
`Oracle::isPriceSafe` and with them 11 `ChainlinkAdapter::readPrice` and 11
`GasAuditAggregator::latestRoundData` sub-frames. **Zero non-oracle lines
differ**: no emit, no protocol return value, no other call target or argument.
Counted inside the MEASURED `Cdp::liquidate` frame, both S2 and S7d go from
**11 oracle reads (6 getPrice / 5 isPriceSafe) to 4 (2 / 2)** — one `getPrice`
and one `isPriceSafe` per denom.

**Suites** — full run, `forge test --skip CuratorAprRate.t.sol`:
**4,179 passed / 9 failed / 3 skipped (4,191 total)** — byte-identical to D3 and
to the P1-D14 baseline; same documented pre-existing 9 failures.
**ZERO test edits for D4.** Oracle-adjacent suites all green: Oracle 65 ·
OracleAdapters 18 (+1 skipped, pre-existing) · Oracle4626Adapter 19 ·
TwalOracle 42 · Cdp 127 · CdpInvariants 27 · LiquidationEngine 64 ·
LiquidationEngineInvariants 28 · W6Stage3LqVirtualBid 13 ·
N1CdpThresholdToDelay 3 · LiquidationQueueWiring 3 · gas-audit 30 ·
all 45 Stream1/Stream4/DeploymentVault/regression suites.

**Deploy sims** — both print "Script ran successfully".

---

## Cumulative, both items, against `290d8996`

| scenario | 290d8996 | after D4 | Δ | % |
|---|---:|---:|---:|---:|
| **S2 bandBreach steady** | 629,870 | **602,517** | **−27,353** | −4.34% |
| **S2 steady fee0** (owner-ruled production fee) | 613,079 | **585,726** | **−27,353** | −4.46% |
| **S1r steady fee0** (production shape) | 662,028 | **634,675** | **−27,353** | −4.13% |
| **S7d real Chainlink adapter** | 689,892 | **639,313** | **−50,579** | −7.33% |
| S1 timerExpiry steady | 704,264 | 586,327 | −117,937 | −16.75% |
| S2 virgin | 879,954 | 705,117 | −174,837 | −19.87% |
| S6 batch N20 | 6,471,624 | 6,448,964 | −22,660 | −0.35% |
| C0 / C1 controls | 21,191 / 4,057 | 21,191 / 4,057 | 0 | 0 |

Sizes: LiquidationEngine 21,784 → 21,565 (**−219**), Cdp 54,297 → 55,019
(**+722**); Debt, LiqQueue, LiquidationEscrow and LqProfileRegistry
byte-identical throughout.

Both commits are independently revertible: D3 touches only
`LiquidationEngine.sol` (+ the one slot constant), D4 only `Cdp.sol`. Neither
depends on the other, and reverting either in any order is conflict-free —
verified with `git show <sha> -- contracts/ test/ specs/ | git apply --check -R -`
from the branch tip.
