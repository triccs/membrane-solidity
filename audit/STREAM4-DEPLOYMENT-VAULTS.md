# Stream 4 — Deployment Vaults (DV-1..DV-7)

**Status:** landed. `forge build` clean. `forge test`: **1500 passed,
0 failed** (baseline 1456 + 44 new tests across Stream4 + downstream).

## Scope

Solidity port of the Rust deployment-vault recall flow
(`membrane-core/contracts/cdp/src/liquidations.rs:600-689`). Lets a
borrower deploy borrowed CDT to external yield venues and have the
protocol recall those funds FIRST during liquidation — collateral
seizure proceeds only against the residual.

Spec ref: `specs/AUTONOMOUS_COLLATERAL.md §11` (added in this stream).

## Touched files

- `contracts/interfaces/IDeployableVenue.sol` — **new**.
- `contracts/Cdp.sol` — constants, `DeploymentVenue` struct,
  `StoredPosition.deployedTo[]`, `globalVenueBannedUntil` mapping, 5
  new errors, 4 new events, 4 new externals
  (`registerDeploymentVenue`, `deregisterDeploymentVenue`,
  `applyVenueRecall`, `markVenueLiquidationFailed`) + 2 views
  (`getDeployedTo`, `deployedToLength`). Burn-on-recall integration via
  `IMintableBurnableERC20`.
- `contracts/LiquidationEngine.sol` — `ICdpDeploymentVenueView`
  interface, `cdtToken` storage + setter, `VENUE_*_GAS_LIMIT`
  constants, `_step1_5_venueRecall` added between Step 1 and Step 2.
- `specs/verbose/01-credit-core.md` — constants table, storage table,
  `StoredPosition.deployedTo` row, new §3.F, new Step 1.5 in §6, two
  new invariants in §4.A.
- `specs/AUTONOMOUS_COLLATERAL.md` — new §11.
- `test/Stream4/` — new directory with 8 test files (41 tests).

## Locked design knobs

| Knob | Value | Rationale |
|---|---|---|
| `MAX_DEPLOYMENT_VENUES_PER_POSITION` | 3 | Linear scan bounded; gas envelope deterministic. |
| `VENUE_VIEW_GAS_LIMIT` | 150 000 | View calls should be cheap; griefers caught. |
| `VENUE_CALL_GAS_LIMIT` | 500 000 | Enough for ERC20 + bookkeeping; griefers caught. |
| `VENUE_LIQ_MIN_RESERVE_GAS` | 300 000 | Cascade post-1.5 has guaranteed headroom. |
| `VENUE_BAN_DURATION` | 1 day | Long enough to flag bugs; short enough to allow rehab. |

## REMEDIATION markers

Source-side `REMEDIATION (Stream 4 / DV-N)` comments cover:

- **DV-1** — per-position cap + bounded list.
- **DV-2** — global venue ban (1 day) on failure.
- **DV-3** — balance-delta accounting; LE forwards CDT to CDP; CDP
  burns in lockstep with `creditMinted` decrement.
- **DV-4** — registration probe rejects empty / reverting venues.
- **DV-5** — gas-metered try/catch + 300k pre-call reserve.
- **DV-6** — `getDeployedTo` / `deployedToLength` views.
- **DV-7** — LIFO debt drain in `applyVenueRecall`.

## Test coverage (41 new tests)

- `DeploymentVenue.t.sol` (16) — registration, deregistration, owner-
  only, cap-at-3, ban gates, empty/reverting rejection, ban expiry,
  swap-and-pop deregistration, only-engine modifiers, constants pin.
- `VenueRecall.t.sol` (5) — happy path, partial debt coverage, two
  venues both recalled, full-coverage early exit, zero-cdt-token
  skip.
- `VenueRecall_Failure.t.sol` (5) — view revert, call revert,
  silent zero-delta, empty-venue-not-banned, cascade-continues-after-
  failure.
- `VenueRecall_Partial.t.sol` (1) — venue with per-call cap; applied
  amount = balance-delta.
- `VenueRecall_BalanceDelta.t.sol` (3) — venue lies high, venue lies
  low, venue lies but transfers zero (banned).
- `VenueRecall_GasLimit.t.sol` (2) — view gas-griefer + call gas-
  griefer; both banned, cascade continues to next venue.
- `VenueRecall_GlobalBan.t.sol` (2) — banned venue skipped on second
  liquidation (no gas burn); ban window expiry.
- `VenueRecall_DebtDrain.t.sol` (7) — `applyVenueRecall` reduces
  debt LIFO, caps at current debt, updates `deployedAmount`,
  decrements `creditMinted` + `totalBorrowedAgainstAsset`,
  zero-amount no-op, mark-failed removes + bans.

## Key implementation decisions

1. **CDT routing during recall.** The venue's `repayUserDebt` is called
   by the LE (`msg.sender` = engine). To keep `creditMinted` in
   lockstep with token supply, the LE measures **its own** balance-
   delta, forwards the recalled CDT to the CDP via `safeTransfer`,
   then calls `applyVenueRecall`. The CDP burns the equivalent CDT
   from its own balance inside `applyVenueRecall` (try/catch — degraded
   burn doesn't block accounting; residual sweepable by admin).
2. **Empty vs failed venue.** `retrievableCdt == 0` is treated as
   legitimate (skip without banning) — a vault may genuinely be empty
   for a user. Only reverts / silent zero-delta / out-of-gas mark the
   venue failed.
3. **Engine-side `cdtToken` is opt-in.** Unwired engines (test mode,
   partial deployments) silently skip Step 1.5 — backward compatible
   with the existing 1456 tests.
4. **No mutation to LE's existing 9-step cascade beyond insertion of
   1.5.** M1-LE-1 / M1-LE-2 fixes preserved.

## Guardrails preserved

- Cdp.sol autonomous-freeze + Invariant B region untouched.
- LiqQueue.sol + RevenueDistributor.sol untouched (CL-1 territory).
- `01-credit-core.md` §5 cross-refs untouched (CL-2 territory).

## Open follow-ups

- `Cdp.applyVenueRecall` re-derives `currentDebt` via
  `_loadMemPosition` — could be hoisted into a cached value if the LE
  threads it through. Not load-bearing today.
- The 1-day ban is wall-clock based. A future stream may introduce
  governance-controlled per-venue overrides for known-good venues.
