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
| D4 | — | — | — | — | — | — | — | — |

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
