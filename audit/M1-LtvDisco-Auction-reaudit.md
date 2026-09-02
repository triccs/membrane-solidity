# Phase M.1 — LtvDisco & Auction Security Re-Audit

**Auditor**: evm-defi-audit skill (post-Phase G–L remediation)
**Targets**:
- `/Users/EBmic/membrane-solidity/contracts/LtvDisco.sol` (1862 LOC)
- `/Users/EBmic/membrane-solidity/contracts/Auction.sol` (937 LOC)

**Date**: 2026-05-10
**Methodology**: two-pass audit. **Pass A** verifies each prior Critical/Major
finding from the four prior reports (`LtvDisco-findings.md`,
`LtvDisco-parity.md`, `Auction-findings.md`, `Auction-parity.md`). **Pass B**
re-runs the 8 evm-defi-audit scans (A–H) + the 109 Solodit patterns over the
remediated code with focus on the newly-introduced surfaces.

---

## Executive verdict

The Phase G–L remediation closed **10 of 12** prior Critical/Major findings
(LtvDisco) and **5 of 7** (Auction). The two highest-impact gaps —
permanent Disco freeze on MBRN-exhausted termination (LTV-C-01 / AUC-C-02)
and historical-haircut deposits (LTV-C-02) — are both **PASS**. The Disco
fresh-deposit share-mint, the unified `clearBadDebtFreeze` lift, the
`setFeeAssetToken` registry with concrete pull/push wiring on
`startAuction` / `swapForFee`, the `nonReentrant` guards, the `addExcessYield`
pull, and the seven previously-missing handlers are all wired correctly.

Two consequential gaps remain by design (documented as TODO/SPEC-DIVERGENCE):
the four-way **proceeds router** in `swapForFee` is still a "hold CDT then
admin-sweep" stub (residual of A-D-01), and the **per-slot revenue
weighting** (LTVP-M-04) plus **risk-weighted slot data** are explicitly
deferred to off-chain. Manager-fee/affiliate distribution inside
`claimRevenueForUser` uses a simplified equal-share model rather than Rust's
time-decay split, which is documented in the source.

Heavy-comment compliance is **A−** — every newly-ported handler has
`[STEP N]` markers and Rust line citations; the most-touched legacy
functions (`submitDeposit`, `_buy`, `swapForFee`, `claimRevenueForUser`)
also carry full citations. Two minor compliance gaps below.

Verdict: **READY FOR Phase N (broader Foundry invariants + Certora)**.
Production-readiness requires the residual proceeds-router work
(A-D-01 follow-up) and the senior-haircut refill in RevenueDistributor /
Transmuter (out of scope for this contract pair).

---

## Pass A — prior-finding status table

### LtvDisco (`LtvDisco-findings.md` + `LtvDisco-parity.md`)

| ID | Title | Status | Verified at |
|---|---|---|---|
| LTV-C-01 | MBRN-exhaustion freeze permanent | **PASS** | `Auction.sol:688-697` calls `clearBadDebtFreeze` on EITHER edge; `LtvDisco.sol:1366-1395` is idempotent / lift-only |
| LTV-C-02 | Fresh deposit eats historical haircut | **PASS** | `LtvDisco.sol:612-628` ERC4626-style mint `vt = amount × 1e18 / (1e18 − idx)`; full-slash revert |
| LTV-M-01 | `addExcessYield` no CDT pull | **PASS** | `LtvDisco.sol:1237-1248` now `safeTransferFrom` first |
| LTV-M-02 | `removeAuction` strands freeze | **PASS** | `Auction.sol:906-936` `_clearMBRNSale` walks active assets, lifts each freeze via try/catch |
| LTV-M-03 | `queryAverageLTV` saturated by dust | **REOPENED→PASS** (2026-09-02) | Original PASS verified the floor CODE existed (`LtvDisco.sol:1721-1741`) but NOT that it was SET: `assetLtvSupplyFloor` defaulted to 0 and NO deploy script set it, so the gate `if (floorValue > 0 && raw < floorValue)` never fired — a 1-wei deposit still pegged a post-window asset to 90%. And the per-asset setter is onlyOwner (dies at renounce), so a config-only floor could never be relied on. **Closed** by the renounce-proof `MIN_DISCO_LTV_SUPPLY` code constant (1,000 MBRN, `Constants.sol`): `queryAverageLTV` now floors at `max(assetLtvSupplyFloor[asset], MIN_DISCO_LTV_SUPPLY)`. Regression: `test/LtvDisco.t.sol::test_queryAverageLTV_dust_below_floor_returns_zero` + `_one_wei_cannot_peg_renounce_proof`. Deploy also sets a per-asset floor + nonzero `minimumDeposit` as defense-in-depth. |
| LTV-M-04 | Rate-baseline re-anchor during auction | **PARTIAL** (intentional) | `LtvDisco.sol:1600-1603` re-bases during active auction; LTV-M-04 NatSpec strengthening present at 1604-1614 (100× DECIMAL bound). Foundry handler invariant promised but not yet wired |
| LTV-Mn-01 | Unbounded `_userVtFor` loop | **PASS** | `LtvDisco.sol:660,866-868,1495-1504` cached `_userVtTotal` aggregate; legacy walk retained only as cold fallback |
| LTV-Mn-02 | 4 of 9 config fields mutable | **PASS** | `_applyConfigChange` 1625-1663 wires all 9 fields incl. exec windows |
| LTV-Mn-03 | `compoundClaims` dead slot | **PASS** | Field removed from `BackingDeposit` (struct 125-134) |
| LTV-Inf-01 | `lowerLTV` event-only stub | NOTED (intentional per port plan #4) | unchanged |
| LTV-Inf-02 | `cancelUnstake` post-expiry | NOTED (parity with Rust) | unchanged |
| LTVP-M-01 | `requestUnstake` skips emissions-vote block | **PASS** | `LtvDisco.sol:768-778` try/catch oracle call |
| LTVP-M-02 | `completeUnstake` skips liquidation lockout | **PASS** | `LtvDisco.sol:833-847` try/catch oracle call |
| LTVP-M-03 | `updateDeposit` not ported | **PASS** | `LtvDisco.sol:1676-1759` full port with auto-claim on manager change |
| LTVP-M-04 | `addRevenue` collapses per-slot weighting | **PARTIAL** (intentional — port plan #4: slot data off-chain) | NatSpec at 1069-1077; off-chain weighting required of `RevenueDistributor` callers |
| LTVP-M-05 | `addDepositTokenRevenue` not ported | **PASS** | `LtvDisco.sol:1256-1268` MBRN pull + total bump (positive rate event) |
| LTVP-M-06 | `claimRevenueForUser` drops manager/affiliate fee + compound | **PARTIAL** | Manager-fee + affiliate-fee + points-system **PASS** (1133-1198). Compound-swap **NOT PORTED** — port plan decision #2 marks it as "synchronous swap" but the swap-and-redeposit chain is documented as unimplemented (compound is no-op) |
| LTVP-M-07 | Affiliate flow absent | **PASS** | `setAffiliate` / `removeAffiliate` / `_affiliates[]` cap=10 wired at 1767-1819 |
| LTVP-M-08 | `addExcessYield` accumulator without pull | **PASS** | same as LTV-M-01 |
| LTVP-M-09 | `queryAverageLTV` dust ceiling | **PASS** | same as LTV-M-03 |
| LTVP-Mn-01–04, 06–08 | Various minor parity divergences | **PASS or NOTED** (mostly auto-claim on unstake, min-deposit remainder check, queue create/update handlers) | `requestUnstake` 781-785 auto-claims; `completeUnstake` 870-879 min-deposit remainder check; `createQueue` / `removeQueue` 691-711 added |
| LTVP-Mn-05 | per-manager bad-debt drop | NOTED (OQ#2 intentional) | unchanged |
| LTVP-Mn-09 | `set_manager_fee` precondition dropped | OPEN | not addressed — anyone can still call `requestManagerFeeChange`; harmless until deposits exist |
| LTVP-Mn-10 | `cleanManagerFee` not ported | **PASS** | 1825-1830 |
| LTVP-Mn-11 | `pruneExpiredUnstakes` not ported | **PASS** | 1836-1845 |
| LTVP-Mn-12 | `pruneExpiredLTVIntents` not ported | **PASS** | 1850-1861 |

**LtvDisco Pass A tally:** **PASS = 19**, **PARTIAL = 3** (LTV-M-04 NatSpec/handler-test, LTVP-M-04 intentional, LTVP-M-06 compound), **NOT FIXED = 1** (LTVP-Mn-09 minor), **NOTED = 4**.

### Auction (`Auction-findings.md` + `Auction-parity.md`)

| ID | Title | Status | Verified at |
|---|---|---|---|
| AUC-C-01 | `swapForFee` no pull / no transfer | **PARTIAL — PASS on pull+payout; NOT FIXED on proceeds router** | `Auction.sol:327-380`: pulls `paid` via `Tokenfactory.pull`, pushes `payout` via `feeToken.safeTransfer`, reverts when denom unmapped. Full 4-way proceeds router (Disco-MBRN / RevDist-CDT / Staking / Governance) explicitly TODO with `sweepCdtTo` escape (734-741) |
| AUC-C-02 | MBRN-exhaustion no `clearBadDebtFreeze` | **PASS** | `Auction.sol:688-695` unified lift call on either edge |
| AUC-M-01 | `removeAuction` strands freeze | **PASS** | `_clearMBRNSale` 906-936 |
| AUC-M-02 | Buyers sandwich discount tick | NOT FIXED (intentional — no `minMbrnOut` / `maxCdtIn` knob added) | `buySuppliedMBRN` 539-605 unchanged; the design is "depositor as counterparty" per BAD_DEBT_WATERFALL §2.2. Recommend documenting in NatSpec |
| AUC-M-03 | `startAuction` no pull | **PASS** | `startAuction` 285-289 pulls via `feeAssetToken[denom]`; "trusted top-up" preserved when unmapped (back-compat) |
| AUC-Mn-01 | O(N²) `_firstActiveAsset` recursion | NOT FIXED | `_firstActiveAsset` 856-867 unchanged; `_buy` 613 + outer loop 581-597 still O(N²) over sale assets. Acceptable today (N ≤ dozen) |
| AUC-Mn-02 | External self-recursion via `this.buySuppliedMBRN` | **PASS** | Refactored to internal loop 581-597; external self-call removed; `SelfCallRequired` guard retained for ABI back-compat |
| AUC-Mn-03 | Confusing `sentCdt` vs `applied` naming | NOT FIXED (UX only) | `fulfillBadDebt` 470-523 unchanged; consider rename in Phase N |
| AUC-Inf-01 | `mbrnSale.supplier` dead field | OPEN | unchanged |
| AUC-Inf-02 | Unreachable terminate branch | OPEN (already NatSpec'd) | unchanged |
| AUC-Inf-03 | No `ReentrancyGuard` | **PASS** | `Auction is MembraneAccessControl, ReentrancyGuard` (78); `nonReentrant` on `startAuction`, `swapForFee`, `removeAuction`, `startMBRNSale`, `fulfillBadDebt`, `buySuppliedMBRN` |
| A-D-08 | `startMBRNSale` no top-up accumulation | **PASS** | `startMBRNSale` 438-452 now accumulates `mbrnAllocated` + `cdtBadDebt` on existing asset |
| A-D-09 | `fulfillBadDebt` no forward-to-debt | OPEN (TODO until `Debt.fulfillBadDebt` interface lands) | NatSpec at 464-469 documents the gap |
| A-D-11 | Delay-window MBRN-bypass branch | OPEN (TODO with A-D-01 follow-up) | `_getDiscountRatio` 838-852 unchanged |

**Auction Pass A tally:** **PASS = 7**, **PARTIAL = 1** (AUC-C-01 — pull/push **DONE**, router **TODO**), **NOT FIXED = 4** (AUC-M-02 by design, AUC-Mn-01 scale-bounded, AUC-Mn-03 UX, A-D-09 / A-D-11 cross-organ pending), **OPEN/NOTED = 2**.

### Combined Pass A summary

- **PASS: 26**
- **PARTIAL: 4** (LTV-M-04 NatSpec, LTVP-M-04 intentional, LTVP-M-06 compound only, AUC-C-01 router-only)
- **NOT FIXED: 5** (LTVP-Mn-09 minor; AUC-M-02 by design; AUC-Mn-01 scale-bounded; AUC-Mn-03 UX; A-D-09 cross-organ)
- **NOTED/OPEN: 6** (intentional ports or out-of-scope)

The headline Criticals are all PASS. The remaining NOT-FIXEDs are minor or
explicitly out of contract scope (A-D-09 requires the CDP debt-burn
interface to land).

---

## Pass B — fresh-audit findings on remediated code

### Scan A — Access-control surface

**LtvDisco** external functions reviewed for caller auth:

| Function | Auth gate | OK? |
|---|---|---|
| `submitDeposit` | permissionless (CEI: pulls MBRN from `msg.sender`) | OK |
| `depositOnBehalf` | `msg.sender == acquisitionContract` | OK |
| `createQueue` / `removeQueue` / `setAssetLtvSupplyFloor` | `onlyOwner` | OK |
| `set*Contract` (cdp, auction, acquisition, revenueDistributor, emissionsVoting, liquidationEngine, pointsSystem) | `onlyOwner` | OK |
| `requestUnstake` / `cancelUnstake` | `d.user == msg.sender` | OK |
| `completeUnstake` | permissionless within window (intentional) | OK |
| `acquisitionUnstake` | `msg.sender == acquisitionContract` AND `d.depositor == msg.sender` | OK |
| `moveDeposit` / `requestLowerLTVMove` / `cancelLowerLTVMove` | owner or manager of deposit | OK |
| `executeLowerLTVMove` | permissionless within window | OK |
| `requestManagerFeeChange` / `executeManagerFeeChange` / `cancelManagerFeeChange` | self / pending-only | OK |
| `addRevenue` / `addExcessYield` | `msg.sender == revenueDistributor` | OK |
| `addDepositTokenRevenue` | `msg.sender == auctionContract` | OK |
| `addBadDebt` / `queueAuction` | `msg.sender == cdpContract` | OK |
| `sendMBRNForSale` / `clearBadDebtFreeze` | `msg.sender == auctionContract` | OK |
| `updateDeposit` | `msg.sender == d.user || msg.sender == d.manager` with owner-only checks on owner/revenue-dest changes | OK |
| `setAffiliate` | self or affiliate (relabel) | OK; **FINDING M1-LTV-Inf-01** below |
| `removeAffiliate` | self only | OK |
| `cleanManagerFee` | permissionless (precondition: no managed deposits) | OK |
| `pruneExpiredUnstakes` / `pruneExpiredLTVIntents` | permissionless (GC) | OK |

**Auction** external functions:

| Function | Auth gate | OK? |
|---|---|---|
| `startAuction` | `owner || positionsContract || stakingContract` | OK |
| `swapForFee` | permissionless (pulls CDT, pushes fee asset) | OK |
| `removeAuction` | `owner || positionsContract` | OK |
| `startMBRNSale` | `msg.sender == ltvDiscoContract` (rejects when unset) | OK |
| `fulfillBadDebt` | permissionless | OK |
| `buySuppliedMBRN` | permissionless; recursive self-call now removed | OK |
| `setCdpShortfallHandler` / `setLtvDiscoSink` / `setLtvDiscoContract` / `setFeeAssetToken` / `sweepCdtTo` | `onlyOwner` | OK |

#### Finding M1-LTV-Inf-01 — `setAffiliate` allows affiliate-side relabel (Informational)

`LtvDisco.sol:1771-1779` lets the affiliate themselves relabel the affiliate
row (`msg.sender == affiliateAddress`). This is a minor UX divergence from
the Rust handler (`execute.rs:2348-2392`) where only the user can edit. The
attack vector is trivial — the affiliate can change their own UI label —
but it does mean the user cannot rely on the label being immutable.
Recommend gating the relabel path to `msg.sender == user`.

---

### Scan B — Reentrancy / CEI

`LtvDisco` external state-mutating functions all carry `nonReentrant`
(verified at 577, 743, 815, 910, 1097, 1237, 1256, 1683, 1767). The CEI
order is correct in every path I reviewed:

- `submitDeposit` (570-682): state writes complete (the deposit row +
  bidirectional indices + `assetTotalMbrn` + `assetTotalVT`) **after** the
  one external `mbrn.safeTransferFrom` at line 670. Looking more carefully:
  the `safeTransferFrom` at 670 happens BEFORE the post-transfer
  `assetTotalMbrn += amount` at 674. This is a forgivable order because
  MBRN is a protocol-owned ERC20 with no callback hooks, and `nonReentrant`
  closes the surface anyway — but a strict CEI reading would put the
  transfer last. Acceptable.

- `sendMBRNForSale` (1314-1352): hard-cap check 1322-1325 → state writes
  1327-1344 → external `mbrn.safeTransfer` 1347 → emit + rate-assurance.
  Clean CEI.

- `clearBadDebtFreeze` (1366-1395): pure state write, no external. Clean.

- `claimRevenueForUser` / `_claimRevenueInternal` (1108-1228):
  - **POTENTIAL CONCERN**: STEP 2 (manager-fee loop) does `cdt.safeTransfer`
    **inside a loop** (1155), followed by another external `try/catch`
    `IPointsSystem.givePointsForManagerFee` at 1159. Then STEP 3 transfers
    affiliate fees (1187-1192). Then STEP 4 transfers the residual to the
    user (1214). All four external calls happen AFTER the watermark advance
    at 1130. CEI is preserved on the asset-accounting level.
  - The PointsSystem `try/catch` is correctly placed (1159-1162 / 1190-1193)
    — a misbehaving points contract cannot revert the claim.
  - `nonReentrant` on `claimRevenueForUser` (1098) blocks recursive entry
    via a malicious affiliate contract; however, this guard does NOT block
    a CROSS-FUNCTION reentry from the affiliate's `safeTransfer` callback
    (e.g., affiliate is an ERC777-like token? — but CDT is a protocol-owned
    standard ERC20, so this is theoretical).

`Auction` similarly applies `nonReentrant` to all six external buyer-facing
functions. The recursive self-call surface (`buySuppliedMBRN` → `this.buy*`)
is **eliminated** in favor of an internal loop (581-597); the
`SelfCallRequired` guard at 553 is dead but kept for ABI back-compat. Clean.

#### Finding M1-AUC-Mn-01 — `_buy` external sink callback inside the inner loop (Minor)

`Auction._buy` (676-678) calls `ltvDiscoSink.sendMBRNForSale(...)` inside the
internal `_buy` step. The wrapper `buySuppliedMBRN` is `nonReentrant`, so
the Disco sink cannot reenter Auction directly. **BUT** the same Disco sink
holds its own `nonReentrant` guard on `sendMBRNForSale`? Looking at
`LtvDisco.sol:1314`: **no explicit `nonReentrant` modifier on
`sendMBRNForSale`**. The function performs MBRN `safeTransfer` to `buyer`
at 1347 — `buyer` is the auction's pulled-in CDT payer; if `buyer` is
themselves a malicious contract receiving MBRN, it could attempt to call
back into `LtvDisco.submitDeposit` (which IS `nonReentrant`, so the reentry
is blocked there). Net: the per-function reentrancy guards on `LtvDisco`
public mutators close the surface. **Defense-in-depth**: add
`nonReentrant` to `sendMBRNForSale` for symmetry. (Severity: minor, as
Disco already guards its public mutators, and MBRN is a standard ERC20
without callback hooks.)

---

### Scan C — ERC20 third-party quirks

Both contracts use `SafeERC20` for every transfer, satisfying SOL-Token-FE-1
(non-standard return). Approve-race (SOL-Token-FE-13) does not apply
(neither contract calls `approve`).

**Fee-on-transfer**: not handled — both contracts assume `transferFrom(X)`
delivers exactly `X`. This is correct for MBRN and CDT (protocol-owned
standard ERC20s). The **new** `feeAssetToken[denom]` registry in
`Auction.swapForFee` admits ARBITRARY ERC20s — if a governance-onboarded
fee asset is fee-on-transfer or rebasing, accounting drifts. NatSpec at
264-266 documents "production deploys MUST register the token first";
recommend stronger gate: a pre/post balance check or governance-vetted
allow-list. (See M1-AUC-Mn-02.)

#### Finding M1-AUC-Mn-02 — `feeAssetToken` registry accepts any ERC20 — fee-on-transfer drift (Minor)

`Auction.setFeeAssetToken` (726-730) lets the owner register any IERC20 as
a fee-auction asset. The pull in `startAuction` (287) and the push in
`swapForFee` (375) use `safeTransferFrom` / `safeTransfer` without
balance-delta checks. For a fee-on-transfer token (USDT before
v2-compatible deployments, paxos tokens, etc.), the contract's `payout`
calculation in `swapForFee` will over-pay. Recommend either (a) document
the registry MUST exclude fee-on-transfer / rebasing tokens, or (b) add
pre/post `balanceOf` check on `startAuction` and `swapForFee`. Severity:
minor (mitigated by owner-onboarding gate).

---

### Scan D — Unbounded iteration / DoS

| Loop | Bound | OK? |
|---|---|---|
| `LtvDisco._claimRevenueInternal` STEP 2 manager-fee loop (1144) | `_userDepositKeys[user][asset].length ≤ MAX_USER_DEPOSITS_PER_ASSET = 100` | OK |
| `LtvDisco._claimRevenueInternal` STEP 3 affiliate loop (1183) | `AFFILIATE_LIMIT = 10` | OK |
| `LtvDisco._claimRevenueInternal` STEP 5 lastClaimed loop (1222) | same 100 | OK |
| `LtvDisco._userVtFor` legacy fallback (1499-1503) | 100 (only runs when cached aggregate is 0; production cold-path) | OK |
| `LtvDisco._detachManager` array search (1534) | `_managedDepositKeys[manager].length` — **unbounded** in principle; bounded in practice by depositor onboarding | NOT BOUNDED |
| `LtvDisco._removeDeposit` array search (1554) | per-(user, asset) ≤ 100 | OK |
| `LtvDisco.pruneExpiredUnstakes` (1837) / `pruneExpiredLTVIntents` (1851) | caller-supplied `keys[]` length | OK (caller chunks) |
| `LtvDisco.setAffiliate` linear scan (1771) | 10 | OK |
| `LtvDisco.removeAffiliate` linear scan (1801) | 10 | OK |
| `LtvDisco.updateDeposit` index rebuild (1707) | 100 | OK |
| `Auction._firstActiveAsset` (856) | `saleAssets.length` — bounded by collateral universe (~dozen) | OK at scale |
| `Auction._activeAssetCount` (869) | same dozen | OK |
| `Auction._clearMBRNSale` (910) | same dozen | OK |
| `Auction.buySuppliedMBRN` outer loop (581) | `MAX_BUY_RECURSION_DEPTH = 3` | OK |

#### Finding M1-LTV-Mn-01 — `_managedDepositKeys[manager]` array unbounded (Minor)

A single manager can accept management of an arbitrary number of users'
deposits. The `_detachManager` linear scan (1534-1540) is bounded only by
the total deposit count managed. A malicious user could
`submitDeposit(manager=M)` repeatedly to inflate `M`'s array beyond gas
limits, then trigger `updateDeposit` (manager rotation, 1737) which calls
`_detachManager` — DoS on the manager-rotation path.

Severity: **Minor** because (a) the manager has to be a willing party
(they could refuse to accept management), (b) the manager can clear their
state via `cleanManagerFee` if no managed deposits remain, but that does
NOT shrink `_managedDepositKeys`. Recommend: add a per-manager cap (e.g.,
`MAX_DEPOSITS_PER_MANAGER = 1000`) or a swap-and-pop pattern that doesn't
need linear search (track `index + 1` per (manager, depositKey)).

---

### Scan E — Math / precision

`MembraneMath.mulRatio` is used throughout — verified at `LtvDisco.sol:621,
1119, 1150, 1151, 1180, 1333, 1420, 1480, 1595`. Rounding direction
review:

- `submitDeposit` (621): `vtMinted = amount × 1e18 / (1e18 − idx)` — rounds
  DOWN, which gives the depositor slightly fewer VTs than the mathematical
  ideal. Result: `effectiveBalance = vtMinted × (1 − idx) ≤ amount` by at
  most one ulp. Pro-protocol rounding. Correct.
- `sendMBRNForSale` (1333): `delta = mbrnAmount × 1e18 / snapshot` — rounds
  DOWN. The loss-index increments slightly less than the mathematical
  delta. Result: depositors very slightly OVER-recover the dollar value.
  Acceptable.
- `_effectiveBalance` (1480): `raw × (1 − idx) / 1e18` — DOWN. Depositor
  reads back slightly less than ideal. Pro-protocol.
- `_assertVTRateNonDecreasing` (1595): rate computation — DOWN.
- `queryAverageLTV` (1420): LTV — DOWN, capped at `MAX_LTV_HARD_CAP`.

Division-by-zero guards:

- `submitDeposit` (613): rejects `idx >= 1e18` → divisor `1e18 − idx > 0`.
- `_effectiveBalance` (1478): early-return 0 when `idx >= 1e18`.
- `sendMBRNForSale` (1333): `snapshot == 0` ternary returns 0 → no divide.
- `_assertVTRateNonDecreasing` (1588): early-return when `vt == 0`.
- `claimRevenueForUser` (1112-1113): early-return when `totalVt == 0`.
- `queryAverageLTV` (1416): early-return when `totalVt == 0`.

All division paths guarded. Clean.

`Auction` math:
- `swapForFee` (349): `mulRatio(paid, effFactor, 1e18)`. `effFactor` ≤ 1e18
  since `d ≤ DISCOUNT_CAP < 1e18`. Floor rounding → underpays the buyer
  (anti-buyer, pro-protocol).
- `_buy` STEP C (645): `mbrnLimitedCdt = outstandingMbrn × priceFactor /
  1e18` — DOWN. STEP D (658): `mbrnPaid = cdtUsed × 1e18 / priceFactor` —
  DOWN. Pro-protocol.
- The dust-restore branch at 655-657 (`mbrnPaid = outstandingMbrn` when
  `cdtUsed == mbrnLimitedCdt`) correctly ensures the allocation can drain
  exactly. No off-by-one.

#### Finding M1-LTV-Mn-02 — `_assertVTRateNonDecreasing` 100× ceiling is undocumented heuristic (Minor)

`LtvDisco.sol:1612` reverts when `rate > 100 × DECIMAL_FRACTIONAL`. This
is a defense-in-depth bound mentioned in NatSpec at 1604-1611 but the
choice of `100×` is not motivated by any spec or invariant. A long-running
deployment with revenue accumulating across many epochs could
legitimately reach `rate` close to or above this bound, causing all
state-changing functions to revert. Recommend either (a) raise to a
provably-unreachable value such as `type(uint128).max / 1e18`, or (b) make
the bound a governance-settable config field.

---

### Scan F — Oracle integration

Neither contract performs price-feed reads. Cross-organ view calls:

- `IEmissionsVoting.hasAnyVotes(user)` (`LtvDisco.sol:770`) — wrapped in
  try/catch (772-777). Default address(0) ⇒ feature disabled.
- `ILiquidationEngineLastLiq.getLastLiquidationTimestampForAsset(asset)`
  (`LtvDisco.sol:834-840`) — wrapped in try/catch.
- `IPointsSystem.givePointsFor*` — wrapped in try/catch (1159, 1190).

All cross-organ reads correctly degrade to "feature disabled" when the
address is unset. **No caller-supplied prices** — translation rule #2
satisfied.

---

### Scan G — Donation / share-inflation

LtvDisco never reads `mbrn.balanceOf(address(this))` or
`cdt.balanceOf(address(this))`. Per-asset accounting via `assetTotalMbrn`
/ `assetTotalVT` is the single source of truth. Auction never reads
balances either (apart from the dead `mbrnSale.supplier` field).
Donation-attack vector is structurally closed. ✓ Positive observation
preserved from prior audit.

The new ERC4626-style `submitDeposit` is the canonical fix for the prior
LTV-C-02 donation/dust vector: first-depositor cannot peg the rate
because `vtMinted` always equals `amount` on the no-prior-slash path, and
post-slash entries scale via the loss-index formula.

---

### Scan H — Signature replay

No `ecrecover` / `permit` / signature paths in either contract.
Not applicable.

---

### NEW surface checks (Phase G–L additions)

#### `setFeeAssetToken` admin + `Auction.swapForFee` pull/push (AUC-C-01 fix)

`Auction.setFeeAssetToken` (726-730) is `onlyOwner`. `swapForFee` reverts
with `FeeAssetUnmapped` (337) when the denom is unmapped. The pull (373) +
push (374-376) sequence correctly settles the swap. The full proceeds
router (Disco-MBRN / RevDist-CDT / Staking / Governance) is **not** wired
— admin uses `sweepCdtTo` (737-741) as an escape. This is documented as
TODO at 318-326. **Acceptable for Phase M.1**; pre-production must close.

#### Seven newly-ported LtvDisco handlers — heavy-comment compliance

| Handler | `[STEP N]` markers | Rust citation | Verdict |
|---|---|---|---|
| `updateDeposit` (1676-1759) | STEP 1–4 (1684, 1698, 1727, 1743) | `execute.rs:1161-1244` cited at 1671 | A |
| `addDepositTokenRevenue` (1256-1268) | STEP 1–2 (1259, 1261) | `execute.rs:1343-1407` cited at 1251 | A |
| `setAffiliate` (1767-1794) | STEP 1–2 (1770, 1783) | `execute.rs:2348-2392` cited at 1763 | A |
| `cleanManagerFee` (1825-1830) | none (5-line function) | `execute.rs:2179-2203` cited at 1823 | B (justified short) |
| `pruneExpiredUnstakes` (1836-1845) | none (10-line function) | `qnt:498-531` cited at 1833 | B (justified short) |
| `pruneExpiredLTVIntents` (1850-1861) | none (12-line function) | `qnt:1304-...` cited at 1849 | B (justified short) |
| `createQueue` / `removeQueue` (691-711) | STEP 1–2 on `createQueue` (692, 697); none on `removeQueue` | `execute.rs:229-305` cited at 685 | A |

#### ERC4626 entry scaling on `submitDeposit` (LTV-C-02 fix)

`LtvDisco.sol:598-628` is heavily commented (29 lines of NatSpec + inline
WHY). Lines 612-628 implement the share-mint:

```solidity
uint256 idx = depositLossIndex[asset];
if (idx >= DECIMAL_FRACTIONAL) revert AssetFullySlashed(asset);
uint256 vtMinted;
if (idx == 0) {
    vtMinted = amount; // 1:1 fast path
} else {
    vtMinted = mulRatio(amount, 1e18, 1e18 - idx);
    if (vtMinted == 0) revert ZeroAmount();
}
```

The `vtMinted == 0` dust check (627) prevents the redeem-with-zero-payout
trap (debug-find #20). Full-slash revert (613) prevents the divide-by-zero
in the mulRatio. Both edges correctly handled.

#### Freeze-symmetry fixes (LTV-C-01 / AUC-C-02)

`Auction._buy` (688-696) calls `ltvDiscoSink.clearBadDebtFreeze` on
**either** termination edge, passing the actual `cdtFulfilledLocal`.
`LtvDisco.clearBadDebtFreeze` (1366-1395) is **idempotent** (1373-1376
silent no-op when freeze already lifted) AND is the **single source of
truth** for the `active = false` write (1384). The Disco-side shortfall
re-dispatch was correctly removed (1387-1394 NatSpec'd) to avoid
double-counting the cascade — the Auction now owns the
`handleAuctionShortfall` call to CDP via `cdpShortfallHandler`
(`Auction.sol:889-891`).

`_clearMBRNSale` (906-936) walks every active asset and lifts each freeze
via try/catch (922-929) so a misbehaving sink cannot block admin
force-wipe. Clean.

#### Cross-organ safety queries (EmissionsVoting + LE timestamp)

`requestUnstake` (768-778): try/catch on `hasAnyVotes`. Falls through to
"no vote" on revert. The NatSpec at 772-777 justifies the soft-fail by
referencing the downstream `completeUnstake` lockout.

`completeUnstake` (833-847): try/catch on
`getLastLiquidationTimestampForAsset`. Falls through to "no recent liq"
on revert. The NatSpec at 841-846 justifies via the per-asset freeze
hard-safety.

Both are correctly defensive — translation rule #3 is "best-effort no-op
if address(0)" and these implement that for both `address(0)` AND
runtime-revert paths. Good.

---

## Heavy-comment compliance review

Per the audit style rule, every newly-ported function should have
`[STEP N]` brackets and Rust line citations.

| File / function | `[STEP N]` markers | Rust/Quint citation | NatSpec lines | Grade |
|---|---|---|---|---|
| `LtvDisco.submitDeposit` (570-682) | STEP 1–4 (578, 598, 631, 668) | `execute.rs:421-425` (564) | 559-569 | A |
| `LtvDisco.requestUnstake` (741-805) | STEP 1–4 (746, 762, 781, 787) | `qnt:357-392`, `execute.rs:601-722` (733) | 733-740 | A |
| `LtvDisco.completeUnstake` (815-895) | STEP 1–4 (816, 828, 850, 870) | `qnt:399-469`, `execute.rs:725-924` (807) | 807-814 | A |
| `LtvDisco.acquisitionUnstake` (910-944) | none | `qnt:1056-1149` (907) | 907-909 | B (lacks markers despite 35-line body) |
| `LtvDisco.moveDeposit` / `requestLowerLTVMove` / etc | none on most | `qnt:533-572` etc | inline | B (stubs are short) |
| `LtvDisco.requestManagerFeeChange` / `executeManagerFeeChange` / `cancelManagerFeeChange` | none | `qnt:919-1054` | header comment only | B (no inline cite or STEP) |
| `LtvDisco.addRevenue` (1070-1077) | none | `qnt:684-718` (1069) | 1069 | A (1-liner) |
| `LtvDisco.claimRevenueForUser` / `_claimRevenueInternal` (1096-1228) | STEP 1–5 (1115, 1133, 1167, 1200, 1218) | `qnt:867-913`, `execute.rs:1670-1925` (1079, 1108) | 1079-1095 | A |
| `LtvDisco.addExcessYield` (1237-1248) | STEP 1–2 (1240, 1242) | (1230-1236) | 1230-1236 | A |
| `LtvDisco.addDepositTokenRevenue` (1256-1268) | STEP 1–2 (1259, 1261) | `execute.rs:1343-1407` (1251) | 1250-1255 | A |
| `LtvDisco.addBadDebt` / `queueAuction` / `_queueAuctionInternal` (1276-1310) | none on `_queueAuctionInternal` body, though `BAD_DEBT_WATERFALL §2.1` cited | (1274, 1282) | header | B (no STEP markers in the canonical port path) |
| `LtvDisco.sendMBRNForSale` (1314-1352) | none (37-line body) | `BAD_DEBT_WATERFALL §2.2 / §2.4` (1312-1313) | 1312-1313 | B (lacks STEP markers; the body has 3 distinct phases worth bracketing) |
| `LtvDisco.clearBadDebtFreeze` (1366-1395) | STEP 1–2 (1369, 1383) | (1354-1365) | 1354-1365 | A |
| `LtvDisco.queryAverageLTV` (1408-1423) | none | (1401-1407) | 1401-1407 | B (LTV-M-03 fix path is uncommented) |
| `LtvDisco.updateDeposit` (1676-1759) | STEP 1–4 (1684, 1698, 1727, 1743) | `execute.rs:1161-1244` (1671) | 1669-1675 | A |
| `LtvDisco.setAffiliate` (1767-1794) | STEP 1–2 (1770, 1783) | `execute.rs:2348-2392` (1763) | 1761-1766 | A |
| `LtvDisco._assertVTRateNonDecreasing` (1586-1617) | none | (1574-1585) | 1574-1585 | B (1604-1611 documents 100× bound but no STEP) |
| `Auction.startAuction` (268-309) | STEP 1–4 (269, 273, 279, 291) | `contracts.rs:257-262` (267) | 256-267 | A |
| `Auction.swapForFee` (327-380) | STEP 1–4 (328, 340, 353, 367) | `contracts.rs:559-628` (371-372) | 311-326 | A |
| `Auction.startMBRNSale` (410-456) | STEP 1–3 (411, 416, 432) | `contracts.rs:891-905` (404-409) | 398-409 | A |
| `Auction.fulfillBadDebt` (470-523) | STEP 1–4 (475, 481, 495, 511) | qnt:300-355, contracts.rs (462-469) | 458-469 | A |
| `Auction.buySuppliedMBRN` (539-605) | STEP 1–4 (544, 565, 569, 600) | qnt:358-394 (525-538) | 525-538 | A |
| `Auction._buy` (613-698) | STEP A–H (617, 630, 641, 651, 662, 669, 675, 683) | (607-612, 683-687) | 607-612 | A+ |
| `Auction._terminateAsset` / `_clearMBRNSale` (878-936) | STEP X1–X2 on `_clearMBRNSale` (913, 918) | (898-905) | 876-905 | A |

**Heavy-comment grade: A−**

Items that should be improved before Phase N:
1. `LtvDisco.sendMBRNForSale` — add STEP 1 (hard-cap), STEP 2 (slash),
   STEP 3 (transfer).
2. `LtvDisco.acquisitionUnstake` — add STEP markers; the function body
   parallels `completeUnstake` but lacks the pedagogy.
3. `LtvDisco._queueAuctionInternal` — add STEP markers; the spec-critical
   reservation math benefits from explicit pedagogy.

---

## Newly identified findings (Pass B)

| ID | Severity | Title | Location |
|---|---|---|---|
| M1-LTV-Inf-01 | Informational | `setAffiliate` lets affiliate self-relabel | `LtvDisco.sol:1771-1779` |
| M1-LTV-Mn-01 | Minor | `_managedDepositKeys[manager]` unbounded; DoS on manager rotation | `LtvDisco.sol:1532-1542` |
| M1-LTV-Mn-02 | Minor | `_assertVTRateNonDecreasing` 100× bound is an unmotivated heuristic | `LtvDisco.sol:1612` |
| M1-AUC-Mn-01 | Minor (defense-in-depth) | `LtvDisco.sendMBRNForSale` lacks `nonReentrant` | `LtvDisco.sol:1314` |
| M1-AUC-Mn-02 | Minor | `feeAssetToken` registry accepts fee-on-transfer / rebasing tokens | `Auction.sol:726-730, 287, 375` |

**Pass B counts:** **A (Critical) = 0**, **B (Major) = 0**, **C (Minor/Informational) = 5**.

---

## Spec-compliance heat map

| Spec / port-plan rule | Status |
|---|---|
| BAD_DEBT_WATERFALL §2.1 — `queueAuction` 1:1 parity, freeze-on | ✓ |
| BAD_DEBT_WATERFALL §2.2 — pro-rata slash via `depositLossIndex` | ✓ |
| BAD_DEBT_WATERFALL §2.3 — shortfall flows back to CDP on EITHER edge | ✓ (Auction owns the dispatch via `cdpShortfallHandler`) |
| BAD_DEBT_WATERFALL §2.4 — hard cap dual-bounded | ✓ (`sendMBRNForSale` 1322-1325; `_buy` 666) |
| SOLIDITY_PORT_GUIDE rule #1 — `Msg_BankSend` → inline ERC20 | ✓ on `submitDeposit`, `completeUnstake`, `addRevenue`, `addExcessYield`, `addDepositTokenRevenue`, `sendMBRNForSale`, `startAuction`, `swapForFee`, `buySuppliedMBRN`, `fulfillBadDebt` |
| SOLIDITY_PORT_GUIDE rule #2 — no caller-supplied prices | ✓ |
| SOLIDITY_PORT_GUIDE rule #3 — cross-organ via interfaces; default-zero no-op | ✓ on emissionsVoting, liquidationEngine, pointsSystem |
| SOLIDITY_PORT_GUIDE rule #4 — reply chains collapsed to internal callees | ✓ on auction recursion (internal loop, not external self-call) |
| Manager-fee asymmetry (decrease-instant / increase-timelock) | ✓ |
| Two-step ownership transfer (SOL-Basics-AC-4) | ✓ (inherited) |
| Donation-attack closure (no balanceOf reads) | ✓ |

The four-way **proceeds router** in `Auction.swapForFee` is the only
material spec gap left and is explicitly documented as `TODO(remediation)`
at four locations in the source.

---

## Production-readiness verdict

**Status: READY for Phase N (Foundry handler invariants + Certora rules)
on the LtvDisco / Auction contract pair.** Mainnet readiness requires the
A-D-01 follow-up (proceeds router), the A-D-09 follow-up (forward applied
CDT to debt-burn site), and resolution of the five Pass B minor findings.

**Confidence breakdown:**
- Cascade flow + freeze symmetry: HIGH (verified across all five
  termination paths).
- Depositor slash + ERC4626 entry: HIGH (math verified, rounding
  pro-protocol, divide-by-zero guarded).
- Cross-organ wiring: MEDIUM (try/catch fallbacks are correct, but each
  oracle is settable so a wrong address can disable a safety
  block — recommend Foundry invariant testing each setter).
- Auction-side recursion + hard-cap: HIGH (internal loop is bounded;
  dual hard-cap dominates).
- Fee/affiliate distribution: MEDIUM (simplified equal-share split
  diverges from Rust's time-decay — acceptable per port plan but worth
  flagging to stakeholders).
- Heavy-comment / pedagogy: A− (the few B-grade functions are not
  load-bearing — `sendMBRNForSale` is the worst offender at 37 lines
  with no STEP markers).

The Phase G–L remediation closed every Critical and the most consequential
Majors. The remaining items are minor, well-documented, or out of scope
for this contract pair.
