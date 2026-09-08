# ExpirySeriesAdapter — design record (2026-08-25)

Status: rulings settled 2026-08-25; adapter + factory method implementing them
land on `feat/expiry-series-adapter`. Pre-code loss rows:
`specs/CAPITAL_LOSS_SURFACE.md` §ESA (ESA-A1/A2, N2-compliant row-before-handler).
Parent rulings: `docs/DFK-D1-DECISION-BRIEF.md` (option C),
`docs/DISCO-FAMILY-KEYING-DESIGN.md` R7–R10 + DFK-17 (R4-am2 supersedes R4-am:
no haircut/α/MBRN valuation anywhere — containment is the time-extended
tranche-stake cap, core-side, not this adapter).

Incident context: Morpho PT-reUSD cascade 2026-08-25 — ~$320K of YT buys on a
~$9M Pendle pool pushed PT ~3% down through a 15-min TWAP; ~$36M liquidated in
14 min, zero bad debt (the lower-of discount-curve leg held). The inverse
direction (thin-pool TWAP inflation → borrow against overvalued PT → bad debt)
is Sherlock 2025-06 Notional-Exponent. A safe PT oracle must bound BOTH.

## Rulings

**ESA-R1 — price shape: banded market rate, not lower-of.**
`price = ptToAssetRate(market, twapDuration) × Oracle.getPrice(underlyingDenom)`,
where the rate must lie inside a linear-discount band at time-to-expiry `t`:
`[ONE − maxImpliedRatePerSecWad·t, ONE − baselineRatePerSecWad·t]`.
The ceiling (low-rate curve) kills the TWAP-inflation/bad-debt direction; the
floor (high-rate curve) bounds the worst-case implied-rate-crush excursion.
Working the incident's numbers: an 11%→20% implied-rate push stays INSIDE any
sane band — the band is a tail-event backstop. The primary defenses are the
≥1h TWAP (4× the Morpho window's manipulation cost), the pool-depth listing
cap (`docs/PT-LIQUIDITY-GATE-ADDENDUM.md`), and the borrow-LTV gap.

**ESA-R2 — band breach fails CLOSED, full stop (divergence, recorded).**
The adapter-wiring session's cross-check (2026-08-25) recommended "serve the
clamped price to liquidations, block only new borrows." That split is NOT
expressible: for adapter-sourced assets `Oracle.isPriceSafe` IS the adapter's
`ok` bool and `Oracle.getPrice` reverts on `ok=false` with no fallthrough
(`Oracle.sol` STEP IPS-0.5 / GP-0). Breach ⇒ `(0, false)` ⇒ asset unpriceable
— borrows AND liquidations halt until the band clears. This matches the
existing `Adapter4626Base` realizability idiom and Cdp's per-asset
frozen-price handling (`_isPriceSafeView` → `anyAssetFrozen`), and a floored
price would not clear liquidations anyway (floor > market ⇒ liquidator loss).
Serving a silently clamped price was rejected: it accepts overvalued PT for
new debt during genuine rate dislocation (the bad-debt path at the floor).

**ESA-R3 — post-expiry: redemption accounting, band OFF.**
`getPtToAssetRate` handles expired PTs via the stored pyIndex with an
syIndex/pyIndex insolvency discount. The t=0 band floor is 1e18, which would
force a degraded SY to par — wrong direction — so the band applies pre-expiry
only. Member retirement from collateral reads (LTV→0, DFK-11) is core-side,
consuming the adapter's `isExpired()` (probe failure → reports expired: fail
toward retired).

**ESA-R4 — trust tiers (R9-am applied).**
Template-fixed CODE: the Pendle yield-contract factory allowlist (6 mainnet
addresses, legacy+V3–V6, verified against `pendle-core-v2-public`
`deployments/1-core.json` 2026-08-25) and the PendlePYLpOracle address
(`0x5542be50420E88dd7D5B4a3D488FA6ED82F6DAc2`, deterministic cross-chain).
Curated DATA (owner pre-freeze now; curated-metadata registry post-launch):
per-SY band config `{underlyingDenom, twapDuration, baselineRatePerSecWad,
maxImpliedRatePerSecWad}` — a permissionless deployer supplies ONLY the
market address (DFK-17: safety params never caller-supplied; ESA-A1).
SY identity is irreducibly non-trustless (verified 2026-08-25: NO on-chain
`isValidSY` registry exists — a `syFactory` is deployed but exposes no
validity view) — it rides the curated binding (ESA-A2, R7).

**ESA-R5 — `isMember` under R10(iii).**
`isMember(denom, boundSy)` = raw-staticcall machinery checks with explicit
`returndata.length == 32` gates (typed try/catch does NOT catch decode
failures from a malicious fallback): `token.SY() == boundSy` ∧
`token.factory() ∈ allowlist` ∧ `factory.isPT(token)`. Min-only aggregation
(R10(i)) and first-member-inherits-nothing (R10(ii)) are registry/core-side.

**ESA-R6 — base-class reuse.**
Extends `Adapter4626Base`: `maxYieldPerSecondWad := maxImpliedRatePerSecWad`
(the pull-to-par slope bound — legitimate fast re-pricings clamp toward the
served-lower, safe direction until `poke()` catches the anchor up);
`redeemDivergenceToleranceWad := 0`, unused — realizability here is Pendle
oracle-state readiness (`getOracleState`: cardinality + oldest observation)
plus Pendle's own syIndex insolvency adjustment inside the rate.

**ESA-R7 — deploy-time machinery self-check + the fake-market residual.**
`deployExpirySeries` runs the fresh adapter's own `isMember` on the market's
resolved PT (allowlist-minted ∧ `isPT` ∧ redeems into the band-config SY) and
reverts `MachineryCheckFailed` otherwise — a caller-supplied fake market
naming a fake PT cannot mint an adapter. RESIDUAL: a fake market naming a
REAL PT still deploys, and its `observe`/`readState` are attacker-controlled
(band-bounded but wrong). Containment today: `Oracle.setAdapterSource` wiring
is owner-reviewed (AAW-A2 WIN). OBLIGATION: before wiring ever becomes
permissionless (family workstream), the deploy or wire path must add a
market-validity gate (`marketFactory.isValidMarket`) — noting the Pendle
market-factory series is versioned (V7 exists; address set must be
re-verified at that time). The adapter constructor is also public; only
factory-minted adapters reach `isAdapter`, and the binding registry MUST
likewise consult only factory-minted adapters (registry-side obligation).

## Deferred (not this branch)
- Curated-metadata registry (`CuratedCollateralMetadata`) + binding vote —
  core/family workstream; adapter consumes it later via the same band shape.
- Pool-depth gate wiring (`readState(router).totalPt/totalSy` reads) — listing
  side, `docs/PT-LIQUIDITY-GATE-ADDENDUM.md`.
- TemplateVote / vote-executable `setOracleFactory`+`setAdapterSource`
  (owner ruling 2026-08-25: owner direct pre-renounce, Disco-MBRN vote as the
  durable path; 33%/66%/7d+2d, linear stake weight) — governance track, needs
  its own CAPITAL_LOSS_SURFACE rows before handlers.
