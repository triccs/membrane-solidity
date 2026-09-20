# Morpho Blue `liquidate` gas measurement — provenance

Everything a reader needs to reproduce the numbers in `results-isolate.json`
and `results-noisolate.json`, and to know what those numbers do and do not
include.

Measured: 2026-09-15.

---

## 1. Toolchain

```
$ forge --version
forge Version: 1.5.1-stable
Commit SHA: b0a9dd9ceda36f63e2326ce530c10e6916f4b8a2
Build Timestamp: 2025-12-22T11:41:09.812070000Z (1766403669)
Build Profile: maxperf
```

Solc: **0.8.19** (pinned by the profile, not by the machine's default).

## 2. Measured subject

```
$ git -C lib/morpho-blue rev-parse HEAD
55d2d99304fb3fb930c688462ae2ccabb1d533ad

$ git -C lib/morpho-blue describe --tags
v1.0.0
```

`lib/morpho-blue` @ `55d2d99304fb3fb930c688462ae2ccabb1d533ad`, tag **v1.0.0** —
the audited, mainnet-deployed Morpho Blue release.

### Interest-rate model

The real mainnet IRM **was** used, in addition to Morpho's own `IrmMock`:

```
$ git -C lib/morpho-blue-irm rev-parse HEAD
0717a375d1d48a6c37743f5e6d1569a42eb247b5
```

`lib/morpho-blue-irm` @ `0717a375d1d48a6c37743f5e6d1569a42eb247b5`
(`https://github.com/morpho-org/morpho-blue-irm`, shallow submodule), giving
`src/adaptive-curve-irm/AdaptiveCurveIrm.sol`. It is `pragma solidity 0.8.19`
and compiles unmodified under `[profile.morpho]` — **no shape/approximation
mock was needed**.

Two wiring notes, both non-invasive:

* `AdaptiveCurveIrm` imports morpho-blue through its own nested submodule path
  (`../../lib/morpho-blue/src/...`). Rather than fetch a second copy of
  morpho-blue, `lib/morpho-blue-irm/lib/morpho-blue` is a **symlink** to
  `lib/morpho-blue`. The bytes compiled are therefore identical to the pinned
  v1.0.0 subject.
* `remappings.txt` gained exactly one line, `morpho-blue-irm/=lib/morpho-blue-irm/src/`,
  so the test file can import the IRM.
* Because that symlink sits where morpho-blue-irm's own index expects a
  gitlink, `git status` refuses to recurse into the submodule
  (`expected submodule path 'lib/morpho-blue' not to be a symbolic link`). The
  submodule is therefore registered with `ignore = all` in `.gitmodules`. Side
  effect a reviewer should know: git will not report drift *inside*
  `lib/morpho-blue-irm`; the pinned SHA above is the authority for what was
  measured.
* Consequence of the symlink: solc sees that nested path as a **second source
  unit**, so `Id`/`MarketParams` exist twice and are mutually type-incompatible
  across the boundary. This is harmless (Morpho calls the IRM across an ABI
  boundary, where only the encoding matters), but it is why
  `test_M1_partial_adaptiveIrm` reads `rateAtTarget[id]` via `vm.load` on the
  raw slot instead of calling the generated getter.

## 3. Build profile

`foundry.toml`, `[profile.morpho]`:

| setting | value |
|---|---|
| `src` | `lib/morpho-blue/src` |
| `test` | `gas-audit/morpho` |
| `script` | `gas-audit/morpho` |
| `out` | `out-morpho` |
| `cache_path` | `cache-morpho` |
| `libs` | `["lib"]` |
| `solc_version` | `0.8.19` |
| `via_ir` | `true` |
| `optimizer` | `true` |
| `optimizer_runs` | `999999` |
| `evm_version` | `paris` |
| `dynamic_test_linking` | `false` |

`via_ir` + `optimizer_runs = 999999` + Paris matches how Morpho Blue v1.0.0 was
actually compiled and deployed, so the measured bytecode is representative
rather than a debug build.

## 4. Exact commands

Run from the repository root.

```sh
# (a) same-transaction / warm-slot pass  -> results-noisolate.json
#     ATTR_SUFFIX routes the test_attr_* twins' JSON to
#     attr-morpho-<scenario>-noisolate.json so this pass cannot clobber (b)'s.
rm -f snapshots/morpho.json
ATTR_SUFFIX=-noisolate FOUNDRY_PROFILE=morpho forge test --match-path 'gas-audit/morpho/*' -vv
cp snapshots/morpho.json gas-audit/morpho/results-noisolate.json

# (b) standalone-transaction pass        -> results-isolate.json  (PRIMARY)
rm -f snapshots/morpho.json
ATTR_SUFFIX=-isolate FOUNDRY_PROFILE=morpho forge test --match-path 'gas-audit/morpho/*' -vv --isolate
cp snapshots/morpho.json gas-audit/morpho/results-isolate.json

# (c) per-scenario call traces -> gas-audit/results/trace-morpho-<scenario>-isolate.txt
for S in M1_partial_cold M1_partial_adaptiveIrm M5_fullClose_noBadDebt M5b_fullClose_badDebt \
         M6_batch_N5 M7_callbackLiquidator M7b_oracleChainlinkShape M7c_oracleTwapShape; do
  FOUNDRY_PROFILE=morpho forge test \
    --match-path 'gas-audit/morpho/MorphoLiquidateGas.t.sol' \
    --match-test "test_${S}\(" --isolate -vvvv \
    > "gas-audit/results/trace-morpho-${S}-isolate.txt" 2>&1
done
```

`ATTR_SUFFIX` is read by `GasAttribution.attrStop` (`gas-audit/lib/GasAttribution.sol`) via
`vm.envOr("ATTR_SUFFIX", "")` and appended before `.json`, so every
`test_attr_*` twin's output is mode-tagged:
`attr-morpho-<scenario>-noisolate.json` / `attr-morpho-<scenario>-isolate.json`.
An `attr-morpho-<scenario>.json` file with no mode suffix is stale (predates
this convention) and should not be read as either mode's numbers.

## 5. Results files

| file | mode | how to read it |
|---|---|---|
| `results-isolate.json` | **PRIMARY** — `--isolate` | Each top-level call is executed as its own transaction, so every storage slot and account starts **cold**, exactly as a standalone liquidation transaction on mainnet would find them. |
| `results-noisolate.json` | SECONDARY — no `--isolate` | **Same-transaction warm/dirty-slot numbers, NOT standalone liquidations.** The whole test (including `setUp`) runs as one transaction, so the market/position/token slots the liquidation touches were already warmed by the setup that created them. These are a *floor*, useful only for reading the marginal cost of logic with the cold-access tax removed. Do not quote them as the cost of a liquidation. |

### What is inside the measured window

Measurement is `vm.snapshotGasLastCall(group, name)` placed immediately after
the measured call — forge records the gas of the last external call **from the
callee's perspective**. So the number is the gas burned *inside* the called
frame.

Every scenario also snapshots a `<name>__refund` entry alongside the headline
figure: `vm.lastCallGas().gasRefunded` for that same call, sampled immediately
after `vm.snapshotGasLastCall` (both read the same last-call register, and
cheatcode frames in between do not overwrite it — see `_snap` in
`MorphoLiquidateGas.t.sol`). An SSTORE nonzero -> zero accrues a 4,800 gas
refund, capped at `gasUsed / 5` by EIP-3529, so `M5_fullClose_noBadDebt`,
`M5b_fullClose_badDebt` and `M7_callbackLiquidator` (the scenarios that zero
out a position or round-trip collateral through a swap) all carry a nonzero
`__refund`; every other scenario's is `0`. The headline number is what the
EVM charges the caller BEFORE the refund is credited back at the end of the
transaction — `__refund` makes explicit that it is not the same thing as what
the liquidator is ultimately billed.

Inside:

* the entire `Morpho.liquidate` frame — `_accrueInterest` (including the
  external `IIrm.borrowRate` call and its storage writes), the oracle `price()`
  external call, the health check, the liquidation math, every `position` /
  `market` SLOAD and SSTORE, the `Liquidate` event, the collateral
  `safeTransfer`, the optional `onMorphoLiquidate` callback, and the loan-token
  `safeTransferFrom` pull-back;
* for `M6_*` / `M7_*`, the outer liquidator-contract frame instead — its loop or
  callback plumbing **plus** every nested `liquidate` frame it triggers.

Outside:

* ABI encoding of the arguments and the CALL opcode's own gas;
* the `MarketParams` storage reads needed to build the argument — every scenario
  copies the storage struct into a `MarketParams memory` local **before** the
  measured call, so those 5 SLOADs cannot leak into the window;
* all setup: market creation, supply, borrow, price moves, `skip`.

### The 21,000-gas intrinsic cost, and why `C0` exists

In `--isolate` mode a state-changing top-level call becomes a real transaction,
so its recorded gas **includes the 21,000 intrinsic cost plus calldata cost**.
A `view` call stays a staticcall in-frame and does not.

The two controls pin this down exactly:

| control | isolate | no-isolate | reading |
|---|---|---|---|
| `C0_noopCall` (empty external fn, state-changing) | 21,169 | 105 | 21,000 intrinsic + 64 calldata (4 nonzero selector bytes × 16) + 105 execution. Confirms isolate numbers carry intrinsic + calldata. |
| `C1_ownerView` (`Morpho.owner()`, view) | 2,676 | 676 | No intrinsic (staticcall). The +2,000 is the cold-vs-warm SLOAD delta. |

So for any state-changing `--isolate` figure below, **subtract ~21,000 plus that
call's calldata cost** to get pure EVM execution. `liquidate`'s calldata is ~292
bytes (a 5-word `MarketParams` plus three words plus the `bytes` tail), so the
intrinsic + calldata overhead is roughly 22.9k.

## 6. Modelling choices a reader must know

* **Interest accrual really runs.** Every scenario does exactly one
  `skip(1 days)` after the price move and before the measured call, so
  `elapsed != 0` and `_accrueInterest` (Morpho.sol:484-485) does not take its
  early return. The traces show `IIrm::borrowRate` and a nonzero-interest
  `AccrueInterest` event inside the `liquidate` frame. Exactly **one** warp per
  test is deliberate: under via-ir, repeated `block.timestamp` reads in one
  function are common-subexpression-folded, so a second `skip`/`warp` can
  silently land on the same timestamp.
* **Market fee is 0.** `setFee` is never called, so `_accrueInterest` skips the
  `feeRecipient` supply-share minting branch. This matches mainnet, where the
  large majority of Morpho Blue markets run fee 0 — fee-share minting is not
  part of the typical liquidation cost. A fee-bearing market would add one
  SSTORE-heavy branch on top of every number here.
* **`ERC20Mock`, `OracleMock` and `IrmMock` are Morpho's own mocks**
  (`lib/morpho-blue/src/mocks/`), used by Morpho's own test suite — not bespoke
  harness tokens. `ERC20Mock` is a plain 18-decimal ERC20 with no
  fee-on-transfer and no transfer hooks, i.e. the cheapest realistic transfer
  shape.
* **`IrmMock` is trivially cheap** (one pure computation, zero storage;
  ~1.0k gas in-window). `M1_partial_adaptiveIrm` re-runs M1 against the real
  `AdaptiveCurveIrm` (~10.1k gas in-window, +9.1k on the total) — that is the
  accrual cost a mainnet liquidation actually pays, and `rateAtTarget[id]` is
  pre-seeded nonzero so its SSTORE is the steady-state nonzero → nonzero write,
  not a one-off first-touch.
* **`StubSwap` is not a DEX route.** It is exactly two `ERC20Mock` transfers (a
  `transferFrom` in, a `transfer` out) — no pool, no curve, no rate lookup, no
  slippage check, no routing hop. A real bot's swap leg (Uniswap v3
  `exactInput`, a 1inch/CoW route, a Curve exchange) costs substantially more,
  so `M7_callbackLiquidator` is a **lower bound** on the callback shape: it
  isolates Morpho's callback plumbing from swap-venue gas.
* **Oracle shapes.** `OracleMock` is one SLOAD. `ChainlinkShapedOracle` is one
  external call plus two SLOADs (the feed's stored `answer`, read in the callee
  frame, and the adapter's own `scale`). `TwapShapedOracle` is two external
  calls and five SLOADs (a 4-slot simulated observation buffer plus the feed's
  `answer`). These are shapes, not the real Chainlink/Pendle contracts.
* **The liquidator holds pre-approved tokens.** `LIQUIDATOR` approves Morpho in
  `setUp`, and both liquidator contracts approve in their constructors, so no
  scenario pays a fresh-approval SSTORE inside the window.
* **Steady-state liquidator: pre-existing collateral balance.** `setUp` gives
  `LIQUIDATOR` a pre-existing `1e18` `collateralToken` balance, and
  `_setupBatch` / `_setupM7` do the same for the batch liquidator, the
  callback liquidator and `StubSwap` respectively — a liquidator, batch
  contract or swap venue that has genuinely never held the collateral token
  before is not the representative case. Without this, `liquidate`'s
  collateral `safeTransfer` pays a one-off zero -> nonzero SSTORE (~20k gas)
  on the recipient's balance slot that a repeat liquidator never pays.
  Verified via the attribution output: `collateralToken.sstoreZeroToNonzero`
  for `M1_partial_cold` was `1` before this change and is `0` after (see
  `attr-morpho-M1_partial_cold-{noisolate,isolate}.json`), with the freed
  slot showing up as an extra `sstoreNonzeroToNonzero` instead.
* **The measured-path liquidator contracts are storage-free.** An earlier
  revision of `MorphoCallbackLiquidator` stashed the pending seized amount in a
  storage slot before calling `liquidate`, putting a ~22k zero → nonzero SSTORE
  of pure harness overhead inside the window. The amount now round-trips through
  the `data` bytes Morpho hands back to `onMorphoLiquidate`, which is also what
  real liquidation bots do.

## 7. Scenario map

| scenario | what it measures | Membrane analogue |
|---|---|---|
| `M1_partial_cold` | partial liquidation repaying ~25% of debt, cold slots | S2 — band-breach partial |
| `M1_partial_prewarm` | M1 with every touched slot pre-read | Membrane warm-path partial |
| `M1_partial_adaptiveIrm` | M1 with the real mainnet `AdaptiveCurveIrm` | accrual-cost control |
| `M5_fullClose_noBadDebt` | full close by `repaidShares`, collateral still covers debt | S5 — small-position full close |
| `M5b_fullClose_badDebt` | all collateral seized, debt remains → socialization branch | bad-debt cascade entry |
| `M6_batch_N1/N5/N20` | N liquidations in ONE external call → marginal cost of the Nth | S6 — batch |
| `M7_callbackLiquidator` | liquidator with no loan tokens, repaying via `onMorphoLiquidate` | flash-style liquidation |
| `M7b_oracleChainlinkShape` | M1 through a Chainlink-shaped oracle | oracle-adapter overhead |
| `M7c_oracleTwapShape` | M1 through a heavier TWAP-shaped oracle | oracle-adapter overhead |
| `C0_noopCall` | empty external function — instrument floor | control |
| `C1_ownerView` | one warm SLOAD behind an external view — cheapest real call | control |

Each scenario's assertions prove the path actually ran: `M1*` asserts
borrowShares fell to ~75% of the pre-liquidation balance (2% tolerance) with
collateral and shares both still > 0; `M5` asserts shares == 0, collateral > 0
and `badDebtAssets == 0` parsed out of the `Liquidate` event via
`vm.recordLogs`; `M5b` asserts `badDebtAssets > 0` from the same event; `M6`
asserts **all** N borrowers' shares decreased.

`IsolateCalib.t.sol` was deleted — the `C0` / `C1` controls supersede it, and
they measure from the callee perspective rather than including the test frame's
own encoding overhead.
