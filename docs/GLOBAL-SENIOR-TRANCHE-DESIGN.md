# Global Senior Tranche — Design Memo

**Date:** 2026-09-27 · **Branch:** `feat/global-senior-tranche` (merged to master via PR #6, `953c861d`)
**Owner ruling this implements (2026-09-27):** *"A deposit with no tranche chosen
should become a GLOBAL SENIOR tranche position that auto-grows as assets are
added — senior exposure across every listed collateral asset; when a new asset is
onboarded the global senior position automatically covers it too, without the
depositor re-entering."*
**Also resolves:** the two Transmuter gaps found while writing the q-racing
`TransmuterSenioritySink` (branch `claude/nice-fermat-qh18kf`, commit `b9fba76f`):
(G1) raw `fundsCdt + fundsPaired` summing with a 6-dec paired asset; (G2) senior
exits reverting `AssetInOnboarding`.

> Status: memo written BEFORE code (change-control §5), then **revised after an
> adversarial review** (§11) — the allocation rule changed from equal-weight to
> revenue-weight and a pre-existing refill over-claim was fixed. Every
> "measured" number in §8 was produced by the implementation on this branch;
> every other claim cites `file:line` at the memo's base commit `1134b57b`.
> Items marked **OPEN** need an owner ruling; nothing here re-opens a settled
> ruling.

---

## 0. Verdict

| Question | Decision |
|---|---|
| Entry path | `enterVault(...)` with **empty** tranche arrays ⇒ the whole `funds` becomes a global-senior (GS) position. No new selector. |
| Representation | GS is ONE extra tranche under a sentinel key `GLOBAL_SENIOR = bytes32(type(uint256).max)`, `junior=false`. It reuses every existing senior mechanism (shares, rate assurance, tithe ledger, haircut epochs, new-entrant exclusion, refill claims, LQ election) — no parallel ledger. |
| Allocation across assets | **Revenue-weighted notional:** `E_a = G · w_a / W`. `w_a` = decaying (30-day half-life) sum of the senior revenue the RevenueDistributor credited for asset `a` — i.e. interest borrowers actually paid; `W = Σ w`. `E_a = 0` while `a` is onboarding. `Σ E_a ≤ G` (no leverage). |
| Loss (`absorbFromSenior`, `assignBadDebt`) | Pari passu with the asset's explicit senior tranche, split `s_a : E_a`. GS per-event loss on one asset ≤ `E_a` (concentration bound). |
| Residual haircut | Split in the same ratio into TWO ordinary open claims: `(a, epoch)` for explicit seniors and `(GLOBAL_SENIOR, epoch')` for GS holders-of-record. Both heal via the existing global largest-first recap. |
| Revenue (`addRevenue(a, senior)`) | Same `s_a : E_a` split — a tranche earns exactly where it bears loss. Swap fees: `(GLOBAL_SENIOR,false)` is an ordinary entry in `distributeSwapFees`. |
| Exit | `exitVault([GLOBAL_SENIOR],[false],[vt],withdrawAs)`. Never intent-gated, never onboarding-locked. |
| Yield claim | Appreciation compounds into the GS share price (realized on exit, like every tranche); haircut refills via `claimRefill(GLOBAL_SENIOR)`. |
| Onboarding (G2) | GS does **not** cover an asset during its 90-day window and is therefore never locked by one; coverage switches on automatically at window end (the asset's revenue weight accrues from day one, so it is covered immediately at graduation). The onboarding borrow cap (`trancheTotalStaked`) keeps excluding GS. **RULED 2026-09-28 (O-GS-3):** owner confirmed — coverage starts at window end. |
| Pre-existing bug fixed on the way | Senior refill **over-claim after a top-up** (review finding #3): `claimRefill` snapshotted lazily from the CURRENT balance, so a pre-haircut holder who deposited more before claiming was paid on the inflated balance, draining other claims' escrow. The q-racing sink tops up on every crank, so GS would have hit it by accident. Fixed: materialize snapshots before any senior share mint + a per-epoch paid clamp. |
| Decimals (G1) | **Real defect, fixed in-Transmuter** (option O2 of `docs/PAIRED-ASSET-DECIMALS-DESIGN.md`): an immutable `pairedScale = 10**(dec(CDT) − dec(paired))`; all tranche accounting is in CDT (18-dec) units; every CDT↔paired crossing inside `Transmuter.sol` converts. Vault-side sites (O4) remain OPEN. |
| New governance params | **None.** No setter, no config field — the N2 design-review gate for params is not triggered. New CAPITAL_LOSS_SURFACE rows are added anyway for the new capital-bearing surface (§7). |

---

## 1. Ground truth

- `Transmuter.enterVault` (`contracts/Transmuter.sol:1291`) reverts `ZeroAmount`
  on `trancheAssets.length == 0` (`:1303`). Every deposit must name
  `(asset, junior, amount)` triples summing to `fundsCdt + fundsPaired` (`:1301`,
  `:1360-1367`).
- The q-racing sink works around this by splitting each USDC deposit equally over
  an owner-listed asset set, all senior. Its own header flags three problems:
  (1) no untranched entry, (2) the raw-unit sum, (3) a single onboarding asset
  reverts the whole harvest (`_requireExitPermitted`, `:3671-3677`, reverts for
  ANY exit — junior or senior — while `isAssetInOnboarding`).
- Senior loss: `absorbFromSenior` (`:897`) clamps to `total_staked`, residual
  opens a haircut epoch snapshotting `vault_token_supply` (`:3756`). The legacy
  combined `assignBadDebt` (`:969`) does junior→senior→haircut in one call; it is
  the LiquidationEngine's `transmuterAssign` sink, so it is live and must agree.
- Senior revenue: `RevenueDistributor` STEP D-7 calls `addRevenue(asset,false,x)`
  (`RevenueDistributor.sol:744`); `addRevenue` (`Transmuter.sol:2713`) bumps
  `total_staked`.
- New-entrant exclusion: `seniorJoinedAtEpoch[asset][user] = epochId+1` on first
  senior entry (`:1480-1486`), consumed by `claimRefill` (`:1167`) and
  `_materializeSeniorSnapshots` (`:1265`); reset on full exit (T-10, `:1688`).
- Every senior-refill claim lives in the global open-claim registry and is
  healed largest-first across all assets (`refillLargestFirst`, `:1089`;
  `BAD_DEBT_WATERFALL.md §5.2`). `claimRefill` math is keyed by `(asset, epoch)`
  only — it does not care what `asset` means.

That last fact is the design's hinge: the entire senior machinery is generic in
its `bytes32 asset` key. A GS pool that *is* a tranche key inherits it for free.

---

## 2. Representation — a sentinel tranche key

`bytes32 public constant GLOBAL_SENIOR = bytes32(type(uint256).max)`
(`MembraneConstants.GLOBAL_SENIOR_KEY`, shared with Collateral).

Why this value cannot collide with a real collateral key:

- **Genesis** (`addAssetAtInstantiate`) and **autonomous** (`maybeOnboard`)
  registration both go through `Collateral._registerAsset`, which now reverts
  `InvalidParams` for this key (one comparison, next to the existing
  `bytes32(0)` rejection). Belt: the autonomous path also derives the token as
  `address(uint160(uint256(asset)))` (`LtvDisco.sol:3035`) = `0xFF…FF`, where no
  contract exists.
- Because it is never registered, `_requireValidCollateralAsset` rejects it on
  every user-supplied-asset entrypoint (`enterVault` arrays, `addRevenue`,
  `repayUserDebt`, `transferDepositOwnership`, `requestTrancheUpdate`). So the
  ONLY way to create GS shares is the empty-array path, and `addRevenue` cannot
  be pointed at GS directly (GS revenue arrives only via the split in §4.2).
- `Collateral.isAssetInOnboarding(GLOBAL_SENIOR)` returns `false` (unregistered),
  so `_requireExitPermitted` / `_requireIntentCovered` treat a GS exit as
  "senior, post-onboarding": no lock, no intent (§5).

What is reused unchanged: share mint/burn, `_snapshotRateAssurance` /
`_assertRateNonDecreasing`, the tithe ledger hooks (all keyed `(asset, junior)`),
`costBasis` + appreciation points, `userPrincipalBase`, composition tallies,
`seniorJoinedAtEpoch`, haircut epochs, `claimRefill`, `userStakeCdt`,
`toggleLqBid`/`drawForLiquidation` (HP-50 already decouples the tranche asset
from the queue asset, so a GS stake can back any leg).

Deliberately NOT available to GS in v1 (blocked by the collateral-validity gate,
not by new code): `repayUserDebt`, `transferDepositOwnership`,
`requestTrancheUpdate`. **OPEN (O-GS-1):** whether GS positions should be
transferable / usable for repay. Nothing in the ruling requires it.

---

## 3. Allocation across assets — revenue weight (revised after review)

GS capital `G` is **not** moved between asset keys. Its exposure to asset `a` is
a notional computed at event time:

```
E_a = 0                    if a is onboarding (Collateral.isAssetInOnboarding)
E_a = min(G, G · w_a / W)  otherwise
w_a = Σ senior revenue credited for a by the RevenueDistributor, halving every
      30 days on a GLOBAL grid (period = t / 30d); W = the same summed over assets
```

Implementation (`Transmuter.sol`, `_gsExposure` / `_recordGsWeight`): each
weight is stored as `(value, period)` and read as `value >> (now_period −
period)`. Because every weight halves on the same grid, ratios are invariant
between revenue events — only new revenue moves them — and there is no
exponential math and no overflow horizon (values only shrink). The weight is
recorded BEFORE the split, so an asset's very first revenue is already shared
with GS. Only a credit whose `msg.sender == config.revenue_distributor` counts;
a permissionless `addRevenue` donation is split with the current weights but
buys no weight.

Properties:

1. **Partition, no leverage.** `Σ_a E_a ≤ G` (sum of per-asset floors ≤ floor
   of the sum; weights of onboarding assets are in `W` but carry `E = 0`, which
   only under-allocates). Invariant: `invariant_gs_exposureNeverExceedsPool`.
2. **Concentration bound.** One bad-debt event on asset `a` takes at most `E_a`
   from GS (`test_gs_lossBoundedByExposure`, handler ghost check).
3. **Revenue/loss consistency.** Revenue and loss use the SAME `s_a : E_a`
   split: on every asset GS earns exactly in proportion to the loss it bears —
   and its exposure is itself proportional to the revenue the asset produces.
4. **Auto-grow.** A newly listed asset starts accruing weight from its first
   RevDist credit; the moment it graduates, `E_new > 0`. Nobody re-enters
   (`test_gs_autoGrowAtGraduationWithoutReentry`).
5. **Cannot be manufactured.** Weight requires real borrower-paid interest on
   that asset. A junk listing with no debt has `w = 0`, so it neither dilutes
   GS's revenue share on real assets nor attracts GS loss
   (`test_gs_donationBuysNoExposure`).

### Alternatives considered and rejected

| Weighting | Why rejected |
|---|---|
| **Equal weight over graduated assets `G/N`** (the first draft) | **Manipulable (review #1).** Onboarding is permissionless, so anyone can raise `N` with junk listings: that dilutes `E` on real assets (shifting senior revenue from GS to explicit seniors — an attacker holding explicit WETH senior profits) and parks `G/N` of GS on each junk asset as loss exposure. Also needed a new Collateral view. |
| Pro-rata to explicit senior demand (`s_a / Σ s`) | A new asset has `s_a = 0` ⇒ `E_a = 0` forever unless someone else goes first. Violates "automatically covers it". |
| Pro-rata to asset debt (`Cdp.totalBorrowedAgainst(a)`) | The true risk measure, but (a) keyed by a position's single `borrowAsset` (`Cdp.sol:2018`), not collateral-ratio provenance; (b) decremented by the liquidation BEFORE the cascade reaches the senior step, so `E_a` is understated at exactly the moment of loss; (c) a new cross-organ read into Cdp, 32 KB over EIP-170. Senior revenue is the Transmuter-native, cascade-safe proxy for the same quantity (interest ∝ debt × rate). |
| Pro-rata to supply caps | Voted ceilings (can be 0 / unbounded), not exposure. |
| Full notional on every asset (`E_a = G`) | N× leverage: explicit seniors pay revenue to capital pledged to every other asset simultaneously. |

Known costs (**accepted, documented in KNOWN-BY-DESIGN**):

- **Lag.** Weight follows revenue, which follows debt with a dispersal-window
  lag (weekly). A fast-growing asset is under-weighted for a few weeks; an asset
  whose borrowers all repaid keeps decaying weight for a few half-lives. Both
  err toward LESS GS exposure than the risk, never more than `G` in total.
- **Hole periods.** While any hole is open RevDist routes 100% to recap and
  calls no `addRevenue`, so weights only decay (ratios unchanged).
- **Early concentration.** If only one asset has ever paid revenue, `E = G` on
  it: GS is fully that asset's senior. That is the accurate risk picture, and
  it means a total GS wipe is possible in that regime (see §11 #9, H8).

## 4. Mechanics

### 4.1 Loss — `absorbFromSenior(a, amount)` and `assignBadDebt(a, amount)`

Both now route their senior leg through one internal `_absorbSeniorLayer(a, x)`:

```
s = explicit senior total_staked(a);  E = G · w_a / W (or 0)
C = s + E
if x >= C:  explicit loses s, GS loses E, residual = x − C
else:       gsLoss = x·E / C  (floor),  explicitLoss = x − gsLoss,  residual = 0
residual > 0:
    rGs = residual·E / C (floor), rX = residual − rGs
    rX  > 0 or E == 0  → open haircut epoch on (a)             snapshot = vts(a)
    rGs > 0            → open haircut epoch on (GLOBAL_SENIOR) snapshot = vts(GS)
returns absorbed = explicitLoss + gsLoss, residual (unchanged meaning for Cdp)
```

- The Cdp-facing contract is unchanged: `absorbed + residual == amount`.
- **Rounding / attacker direction (N10).** GS holders profit if `gsLoss` rounds
  DOWN; explicit seniors profit if it rounds UP. The floor puts ≤ 1 wei per event
  on explicit seniors. Tests assert both bounds:
  `gsLoss ≤ x·E/C` and `gsLoss + 1 ≥ x·E/C` (`test_gs_lossSplitTwoSided`).
- If `E == 0` the function is bit-identical to the old `absorbFromSenior`.
- **Must not revert** (a revert inside the try/catch'd absorber turns the WHOLE
  senior step into a haircut, `Cdp.sol:3125-3134`). The Collateral read is a
  `try` with `N := 0` (no GS coverage) on failure; since revenue uses the same
  function, a failing view makes GS neither earn nor lose on that asset —
  consistent, never one-sided.
- `vault_token_supply` is untouched on both tranches (T-8 hardening kept).
- Tithe ledger `onLoss` is called per tranche with its own pre-slash stake.

Residual semantics note (corrected after review #7): in the `x ≥ C` branch the
explicit tranche is drained to zero but GS loses only its exposure `E_a` and
keeps the rest of `G`. The residual is split `s : E` because each tranche's
holders-of-record are owed refill in proportion to the capital they had at risk
**on this asset** — the same ratio the loss itself used. (Side effect, nit: two
smaller claims sort lower in largest-first order than one combined claim would.)

### 4.2 Revenue — `addRevenue(a, junior=false, amount)`

```
gsCut = amount · E / (s + E)   (floor; 0 if E == 0; all of it if s == 0 < E)
explicit total_staked += amount − gsCut;  GS total_staked += gsCut
```
Both tranches get rate snapshots and `_assertRateNonDecreasing` (rate goes up).
Tithe `onYield` is called per tranche. Junior revenue is untouched — GS has no
junior leg. Attacker direction: GS wants `gsCut` up; the floor gives the ≤1 wei
to explicit seniors, the same side as the loss floor (so a wei cannot be farmed
round-trip).

`distributeSwapFees`: GS is an ordinary `(GLOBAL_SENIOR, false)` tranche with
stake; a caller that omits it simply fails the full-coverage test and leaves the
remainder undistributed (the existing SEV-1 fix), so no code change is needed —
keepers must include it (documented in the NatSpec).

JIT deposit-before-distribution is the existing class for every tranche (share
price rises on revenue); GS neither widens nor narrows it.

### 4.3 Haircut refill and the adverse-selection exclusion

- A GS-side hole is an ordinary `(GLOBAL_SENIOR, epoch)` open claim; it enters
  `totalOutstandingHole`, so the RevenueDistributor's 100%-to-recap gate
  (`BAD_DEBT_WATERFALL §5.2`) protects it exactly like an asset hole.
- It is healed by `refillLargestFirst` (global). The legacy per-asset FIFO
  `refillSeniorClaim(asset, …)` is only ever called with a real collateral key,
  so it never targets a GS hole — correct: the global recap is the only path the
  ruling-level design needs.
- **Top-up over-claim fixed (review #3, pre-existing, all senior tranches).**
  `claimRefill` lazily snapshots `userTranches` at claim time. A pre-haircut
  holder who topped up (`enterVault`, or `requestTrancheUpdate`'s add leg)
  before claiming was paid on the inflated balance — e.g. 1 share of 1000 at the
  haircut, +10,000 after, paid `100·10001/1000` of a 100 hole, draining other
  epochs' escrow until an honest `claimRefill` reverted. Fix:
  `_materializeBeforeMint` pins the pre-mint balance (only for users who already
  joined; a first entrant's join epoch excludes past haircuts) on both mint
  paths, and `_epochPaidTotal` clamps each epoch's total payout to what it
  consumed (defence-in-depth, also covering the >64-pending-epoch cursor case).
  Regressions: `test_explicitTopUpAfterHaircutCannotInflateRefill`,
  `test_gs_topUpAfterHaircutCannotInflateRefill`; class detector:
  `invariant_gs_escrowIsLedger` (escrow == refilled − claimed, both directions).
- **New-entrant exclusion (§5.3) holds for GS by reuse:** the first GS deposit
  stamps `seniorJoinedAtEpoch[GLOBAL_SENIOR][user] = epochId[GLOBAL_SENIOR]+1`.
  Someone who deposits into GS after a GS haircut is skipped for that epoch in
  `claimRefill` and `_materializeSeniorSnapshots` — they cannot buy into refill
  revenue funded by a loss they did not bear (`test_gs_newEntrantExcludedFromRefill`).
- Exiting GS materializes the user's pending GS epoch snapshots first (existing
  `exitVault` code path), so a pre-haircut GS holder may exit and still claim.

### 4.4 Entry — `enterVault` with empty arrays

- `trancheAssets.length == 0` (all three arrays empty) ⇒ one entry
  `(GLOBAL_SENIOR, false, funds)`; the sum check is skipped (there is nothing to
  sum), the bootstrap loop and validity loop are naturally skipped (no asset is
  named, so an untranched deposit never triggers autonomous onboarding).
- The CDT-cap gate (STEP 4b) and the composition-alignment gate (STEP 4c) apply
  unchanged — GS capital is PSM inventory like any other tranche.
- Mismatched lengths still revert `WindowMalformed`; `funds == 0` still reverts.
- The acquisition path works unchanged (acquisition may deposit untranched).

### 4.5 Exit and yield

- `exitVault(user, rcpt, [GLOBAL_SENIOR], [false], [vt], withdrawAs)` — the same
  three payout modes, the same `ExitPayoutShortfall` guard.
- Yield = share-price appreciation, read with
  `userStakeCdt(user, GLOBAL_SENIOR, false)`. There is no separate "claim yield"
  selector for a tranche in this protocol; a holder who wants only the yield
  burns the shares worth `value − principal` (what the q-racing sink does). A
  convenience wrapper would cost Transmuter bytes for no new capability, so it
  is not added.

---

## 5. Onboarding behaviour (G2)

| Situation | Explicit senior of asset `a` | Global senior |
|---|---|---|
| `a` in its onboarding window | exit reverts `AssetInOnboarding` (AUTONOMOUS_COLLATERAL §2 hard lock, unchanged) | **Not exposed to `a`** (`E_a = 0`): earns none of `a`'s senior revenue, absorbs none of `a`'s senior loss. Exit never blocked. |
| `a` graduates | unlocked | Exposure to `a` begins automatically at `onboarding_window_end`, sized by the revenue weight `a` accrued meanwhile. |
| onboarding borrow cap for `a` (`Cdp._lentIntoTranche` → `trancheTotalStaked(a)`) | counts | does **not** count |

Why GS must not cover onboarding assets:

1. **Liquidity promise.** If GS covered an onboarding asset, the only coherent
   treatment is to lock GS during that window. Onboarding is permissionless
   (capital-at-risk deposit → `maybeOnboard`), so anyone could keep GS locked
   indefinitely by onboarding a new asset every 90 days. Unacceptable for a
   depositor who never chose any asset.
2. **Consent.** §2/§3 of AUTONOMOUS_COLLATERAL make the onboarding window the
   period in which ONLY capital that opted into the asset backs it (the borrow
   cap is `lent_into_tranche`). An untranched depositor did not opt in; the
   onboarding borrow cap must not be raised by their money.
3. **It is still "automatic".** The ruling's "covers it too, without the
   depositor re-entering" is satisfied at graduation with zero transactions.

**RULED 2026-09-28 (O-GS-3, raised by review #8):** the owner confirmed the
onboarding exclusion — GS coverage of a new asset starts at the END of its
90-day window. (Rejected alternative: cover from listing, capped, without
locking GS — GS would take onboarding revenue while free to exit when locked
explicit capital cannot.)

The q-racing sink's flag 3 disappears: the sink holds one GS position and no
asset list, so no asset's window can block its harvest.

---

## 6. Decimals (G1) — confirmed defect, fixed inside the Transmuter

**Confirmed.** At `1134b57b` the Transmuter has no `decimals()` read anywhere;
`enterVault` computes `funds = fundsCdt + fundsPaired` (`:1301`) and credits that
raw sum to `total_staked`, `userPrincipalBase` and share issuance. With 6-dec
USDC a $1 paired deposit is credited `1e6` stake units where $1 of CDT is
`1e18` — the paired depositor is diluted ~1e12× and, symmetrically, a stake
paid out of the paired leg (`exitVault` `:1765-1790`) is paid 1e12× too much.
`docs/PAIRED-ASSET-DECIMALS-DESIGN.md` (2026-09-07) already costed the fix and
left it unratified; the owner ruling it answers ("whatever the pair asset is
chosen as, the Transmuter needs to be able to handle it correctly") excludes O3
(forbid 6-dec). This change lands **O2 (Transmuter-complete)**:

- `uint256 public immutable pairedScale` set in the constructor from
  `IERC20Metadata.decimals()` of both tokens; reverts if `dec(paired) >
  dec(CDT)`; **no silent 18-dec fallback** (a missing `decimals()` reverts the
  constructor — memo cross-cutting note 2). Unit of account for every tranche
  ledger = CDT base units.
- Converted sites: `enterVault` funds sum + `pairedSideTotal`;
  `_ensureDepositAlignment` (balances + deposit); `_effectiveCdtTargetRatio`
  (balance + `deployedPairedAsset`); `exitVault` payout (all three modes, paired
  leg paid `floor(stake / pairedScale)` — the ≤ `pairedScale−1` base-unit dust
  stays in the pool, against the exiting user); `_transmuteCore` STEP 4
  (`paired out = floor(cdt / scale)`, `cdt out = paired × scale`);
  `addToRateHistory` and `vaultInfoForAcquisition` (value sums).
- Unchanged by design (single-denomination): the fee (taken in the offered
  token), `cumulativePairedDeposited` / `cumulativePairedSwappedIn` (paired-only
  accumulators, STEP 2b compares paired to paired), `deployedPairedAsset`
  (paired units), `pendingPairedRevenue`, `drawnOf`/`retiredOf` (paired units).
- With an 18-dec paired asset `pairedScale == 1` and every converted expression
  is bit-identical to the old code — the existing suite is the regression proof.
- **Still OPEN (O4 of the decimals memo):** `CuratorVault`, `DeploymentVaultBase`,
  `RedemptionEngine`, `CuratorRegistry` NAV/ranking still assume equal decimals.
  `drawForVault` now returns correctly-scaled paired units, but the vault side
  must be audited before a 6-dec paired asset is wired into those families.
  The allocator already refuses non-18-dec assets (`CAPITAL_LOSS_SURFACE`
  HP-A21), so this is not live.

---

## 7. Register entries (added with the code)

- **CAPITAL_LOSS_SURFACE** — `GS-A1` (untranched deposit auto-exposed to every
  graduated, revenue-paying asset), `GS-A2` (paired-asset decimals scale).
  Mitigations: CAP (`E_a` per-event bound, `Σ E ≤ G`; immutable scale; no
  setter; half-life is a code constant) + WIN (onboarding exclusion). No new
  governance param.
- **KNOWN-BY-DESIGN** — revenue-weight allocation and its lag; GS excluded from onboarding
  assets and from `trancheTotalStaked`; GS holes healed only by the global recap;
  sentinel key is unregistrable; v1 GS cannot `repayUserDebt` /
  `transferDepositOwnership` / `requestTrancheUpdate`.
- **PORT-ONLY (N4)** — GS has no Rust counterpart (Rust enter_vault requires
  tranche entries). Also tagged in the commit body.
- **Spec sync** — `specs/BAD_DEBT_WATERFALL.md` (§4/§5 GS split),
  `specs/AUTONOMOUS_COLLATERAL.md` (§2/§3 GS during onboarding),
  `specs/verbose/02-tranche-disco-revenue.md` (Transmuter), and
  `specs/verbose/04-infrastructure.md` (Collateral sentinel rejection).

## 8. EIP-170 (measured)

`forge build --sizes`, solc 0.8.28, via_ir, runs = 200:

| Contract | Runtime before | Runtime after | Δ | Initcode after |
|---|---:|---:|---:|---:|
| Transmuter | 50,826 | 52,195 | **+1,369** | 54,127 (was 52,383 — already over EIP-3860) |
| Collateral | 10,804 | 10,825 | +21 | 12,249 |

The feature is NOT free. Partial offsets were taken inside the file (the five
copy-pasted composition-tally blocks → `_shrinkSideTotals`; the junior/senior
slash bodies → `_slash`; one senior-layer absorber for `absorbFromSenior` and
`assignBadDebt`; `_creditTranche` / `_creditYield` shared by the tranched,
untranched and swap-fee paths), but GS + decimals + the refill fix still net
+1,369 B. `audit/size-baseline.txt` rows for Transmuter and Collateral are
bumped explicitly (precedent `64b453c6`), so `scripts/check-sizes.sh` stays a
regression gate for everything else. Transmuter was already 26 KB over and is
owned by `membrane-launch-campaign`; this change adds ~5% to that deficit.

## 9. Tests / invariants

- Unit (`test/TransmuterGlobalSenior.t.sol`, real Collateral): empty-array
  entry; exit; revenue split; donation buys no weight; lockstep decay; loss
  split two-sided (fuzz); `E_a` bound; auto-grow on graduation with no
  re-entry; onboarding exclusion + unblocked exit; residual split into two
  claims + largest-first refill + `claimRefill(GLOBAL_SENIOR)`; new-entrant
  exclusion; exit-then-claim; top-up regressions (GS and explicit);
  `assignBadDebt` parity with `absorbFromSenior`; sentinel rejected on the
  array path, by `addRevenue`, and by Collateral registration.
- Decimals (`test/TransmuterPairedDecimals.t.sol`, real 6-dec token): equal-dollar
  CDT and USDC deposits get equal shares; exits pay the right number of USDC
  base units in all three modes; transmute is value-preserving both ways; the
  cap and alignment gates compare dollars; constructor reverts on a paired token
  with more decimals than CDT or without `decimals()`.
- Invariants (`test/invariants/GlobalSeniorInvariants.t.sol`, both absorb
  entrypoints): conservation `Σ tranche stakes == totalTrancheStaked`
  (equality); per-event `|gsLoss − x·E/C| ≤ 1` (both directions — a GS holder
  wants it down, an explicit senior up), `absorbed + residual == amount`,
  `gsLoss ≤ E`; escrow == refilled − claimed (equality); holes == opened −
  healed (equality); `Σ E ≤ G`.

## 10. q-racing sink

`TransmuterSenioritySink` drops its asset list: `deposit` calls
`enterVault(this, 0, amount, [], [], [], 0)`; `claimYield` reads one position
`userStakeCdt(this, GLOBAL_SENIOR, false)` against one principal (now in CDT
units, i.e. `amount × pairedScale`) and burns the excess shares once;
`reinvestRefill` re-enters a CDT haircut refill without raising principal.
Constructor `(transmuter, usdc, treasury)` — CDT is read from the Transmuter.
LANDED on `claude/nice-fermat-qh18kf` as `d68d0832` (+ `a37fb61f`).

**Peg rotation (owner, 2026-09-28):** a peg-asset switch deploys a NEW
Transmuter, and the post-debt-minting infrastructure (vaults, and sinks like
this one) is re-deployed and re-connected to it — "the whole post debt minting
infra is different". The sink binding one Transmuter immutably is therefore
correct: a new peg gets a new sink. The global senior position is per
Transmuter instance and does not migrate. Do not add "follow the active
Transmuter" logic here. Flags 1–3
in its header are resolved; flag 4 (points) is unchanged.

## 11. Adversarial review (2026-09-27) — findings and disposition

An independent read-only reviewer attacked the first draft of this memo
against the base contracts. Every finding, and what happened to it:

| # | Sev. | Finding | Disposition |
|---|---|---|---|
| 1 | High | Equal weight `G/N`: anyone can inflate `N` by onboarding junk listings — dilutes GS revenue share on real assets (explicit seniors profit) and parks GS exposure on junk. | **Fixed by redesign** — §3 revenue weighting; junk with no borrower interest has `w = 0`. The Collateral `graduatedPeerCount` view was dropped. |
| 2 | Med-High | Explicit seniors can exit before a visible loss and push it onto GS (and do so at graduation, the instant GS coverage starts). | **Accepted, bounded, registered.** Senior tranches are liquid by design (only juniors are intent-gated); GS's loss per event is capped at `E_a` whatever explicit seniors do, and GS has the same exit option. Pre-GS the same flight pushed the loss into a hole healed by everyone's revenue. KBD entry. **OPEN (O-GS-4):** ramp `E_a` in after graduation if the owner wants the cliff smoothed. |
| 3 | Critical (pre-existing) | Top-up after a haircut inflates the lazy refill snapshot → over-claim drains other claims' escrow. | **Fixed** (§4.3) with instance regressions, epoch clamp, and a two-sided escrow-ledger invariant (N1: 3 artifacts). |
| 4 | Medium | New revert paths in the absorber (three callers, two without try/catch). | **Verified none:** snapshots are taken after the slash (vacuous), `C = 0` never divides, the Collateral read is `code.length`-guarded and `try`'d, fuzz + invariant drive both `absorbFromSenior` and `assignBadDebt`. |
| 5 | Medium (pre-existing) | `distributeSwapFees` partial lists let callers repeatedly re-split the omitted tranche's share among covered tranches — GS, likely the largest, can be starved. | **Not fixed here — OPEN (O-GS-5).** Existing tests pin partial-list behaviour (`test_distributeSwapFees_repeatedPartialCallsConserveThePot`) as intended; the fix (require full coverage, or a global fee-per-stake index) changes that remediated surface and needs a ruling. Flagged prominently in the NatSpec. |
| 6 | Medium (pre-existing) | `claimRefill`/`_materializeSeniorSnapshots` 64-epoch cursor caps can strand refills. | **Partially mitigated** (epoch clamp bounds over-payment); stranding needs > 64 haircut epochs on one key. **OPEN (O-GS-6)**, not GS-specific. |
| 7 | Low | Memo said both tranches are drained in the residual branch; GS is not. | **Corrected** (§4.1). |
| 8 | Low | Excluding onboarding assets is a new decision, not the ruling's text. | **RULED 2026-09-28 (O-GS-3)** — exclusion confirmed; was marked OPEN (§5). |
| 9 | Low | Tithe-ledger π never resets on a tranche that is never wiped; full GS wipe possible when one asset holds all weight (H8 resurrection). | **Registered** (KBD) — H8 is the deferred per-generation share-supply redesign; GS inherits it exactly as every tranche does. |
| 10 | Low | Decimals crossings: STEP 4b `pairedAfter`, the exit shortfall guard, the PROPORTIONAL clamp; `cumulativeVolume` mixes units. | First three **converted** (tests pin them); `cumulativeVolume` is an unread analytics tape — **left, noted**. |
| 11 | Nit | With `collateral_contract == 0` the validity gate fails open, so `(GLOBAL_SENIOR, …)` could be named directly. | **Accepted** — test-fixture configuration only; production wiring is asserted by the deploy conformance gate. |

