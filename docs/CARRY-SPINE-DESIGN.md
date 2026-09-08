# Carry-Spine Design Memo — free deployed debt, the three-way split, no negative carry

**Date:** 2026-09-06 · **Branch:** `feat/carry-usp-free-deployed-debt` (off master `a0d99bd6`)
**Owner directive (2026-09-06):** make the carry USP's spine present-tense true in the
contracts: (1) deployed debt is FREE (zero interest); (2) deployment vaults carry a
user/protocol/manager revenue split — merge the existing work, don't rewrite it;
(3) with 1+2, NO NEGATIVE CARRY holds by construction.

This memo is the N2/design-review gate for both changes (protocol economics,
CAPITAL_LOSS_SURFACE-relevant). IDs continue the HP-N series as **CS-N** (carry
spine); never renumber.

**APR follow-up (owner ruling 2026-09-08):** the historical `declaredRate × gain`
rows below describe the pre-APR implementation. Current settlement checkpoints
the time-segmented allowance, recognizes and consumes
`min(checkpointed allowance, gain)`, and carries unused allowance plus its exact
remainder. Declared APR is unbounded; the gain cap prevents overcharge and
underflow. Partial liquidity creates arrears from the already-consumed leg.

---

## 1. Step-0 archaeology verdict (do not re-search)

| What | Where | Verdict |
|---|---|---|
| Protocol leg (gains-only `declaredRate × gain` → RevenueDistributor, HP-30/38c) | `contracts/vaults/CuratorVault.sol` `settleProtocolPayment` (master :511-549) | **On master, but DORMANT**: `CuratorRegistry.declareRate` (`contracts/CuratorRegistry.sol:551-552`) requires `msg.sender == vault`, and master's CuratorVault has NO method that calls it → `declaredRate` is stuck at 0 forever. |
| The missing wire (`declareProtocolRate` curator wrapper) | Uncommitted 10-line diff in the MAIN repo root working tree (`/Users/EBmic/membrane-solidity`, dirty on `feat/qracing-gas-ceiling`); byte-identical logic exists committed on `feat/points-emissions-affiliates` (`VenueVault.sol:542-544`) | **Exists, uncommitted** — exactly as the owner said. Landed here (§3). |
| Manager/curator leg (`curatorFeeWad`, 7d raise gate, protocol+curator ≤ gain, user = residual in share price) | `feat/points-emissions-affiliates` commit `a07f8a86` (CuratorVault form), carried into `VenueVault.sol:462-501` via `AlignedVaultBase` | **Exists on the branch.** Ported here in its `a07f8a86` CuratorVault form (§3). |
| Full-branch merge | `feat/points-emissions-affiliates` is 9 ahead / **49 behind** master (base `fada45fb`, 2026-08-10) and refactors CuratorVault→VenueVault/AlignedVaultBase, changes the registry payment API (`recordPayment`→pull-style `settlePayment`), and carries the whole points/emissions/affiliates program | **NOT merged.** Landing the un-reviewed points economics as a side effect of the carry task is scope explosion; the vault-family refactor conflicts with master's lens extraction + LqBidder work. The SPLIT is extracted verbatim (with source-commit citation); the branch remains the home of the alignment program and will rebase over this. |
| `DeploymentVaultBase` protocol/manager leg | nowhere (all branches/worktrees/stashes checked) | **Genuinely absent — and correct**: venue wrappers are FEELESS by design (HP design memo §3: "Feeless. Creators build to use"). The split lives at the curator layer (HP-2/HP-17). The only wrapper-level skim stays the user-set intent `keeperFeeBps ≤ 5%` (`DeploymentVaultBase.sol:853-855`). |

Explicitly excluded from the port (stay on the branch, points-coupled):
`curatorAffiliate`/`curatorAffiliateShareWad` (owner ruling 2026-08-20 is about
affiliate POINTS), the `IPointsAwardable` import, the loss-floor/loss-bridge
(`lossFloorAssets`, `_handleRealizedLoss`), the fee-sacrifice toggle, and the
`settlePayment` pull-API registry change.

## 2. The central design question — how the protocol trusts "deployed"

### Facts the decision rests on (verified this session)

- `deployedTo[]` is explicitly informational; `registerDeploymentVenue`
  (`Cdp.sol:2958-3000`) accepts ANY contract passing a `retrievableCdt(user) > 0`
  probe — the pointer set is deliberately untrusted (DV-1/DV-4 posture).
- No rate path reads `deployedTo[]`. Accrual walks all segments unconditionally
  (`Cdp.sol:4347-4396`); the W1 Stage-3 avoidance-rate seam is already in
  (`_refreshAdaptiveRate`, `Cdp.sol:4561-4600`; config fallback
  `baseInterestRate` default 1%/yr = the HP-35 genesis seed, `Cdp.sol:875`).
- `DeploymentVaultFactory.isFactoryVault` (`:64`) proves template provenance —
  but `createVault` lets the creator choose the underlying venue (`venueData`),
  so a factory-minted wrapper can wrap a HOSTILE venue that quotes arbitrary
  marks. Template provenance alone cannot anchor a rate discount (HP-38b: "Do
  not rank on claims" — a venue quote is a claim).
- `CuratorVault` does NOT implement `IDeployableVenue` → not registrable on a
  position; the borrower deployment surface is the wrapper family only.
- `MAX_DEPLOYMENT_VENUES_PER_POSITION = 3` (`Cdp.sol:179`) bounds any per-accrual
  venue walk.

### CS-1 (RULED here): coverage-scaled accrual over CANONICAL venues

Debt is zero-rated to the extent it is **covered** by the position owner's
principal in **rate-eligible** registered venues:

```
eligible(v)   = isFactoryVault(v) && canonicalVenue[v] && claimedBy[owner][v] == positionId
coverage_now  = Σ_eligible min(claim_v(owner), principal_v(owner))   (CDT-value, peg-book 1:1)
covered       = min(totalDebt, min(coverage_now, coverage_at_last_accrual))
gross_interest *= (totalDebt − covered) / totalDebt
```

- **`canonicalVenue[instance]`** — a new factory flag: TRUE iff the instance's
  underlying venue target was on the factory owner's canonical-target allowlist
  at creation (`registerCanonicalVenueTarget`, onlyOwner, freezes at renounce
  like every other config sink). This is what makes the marks trustable: the
  allowlist pins REAL external venues (Aave pool, Yearn vault, sUSDe, …) whose
  quotes the owner audited, killing the hostile-underlying mark-inflation dodge
  and the HP-31 shell-vault dodge in one move. Launch-window-only curation is
  the repo's settled config philosophy (renounce freezes it — intended).
- **`principal_v`** — a per-user cost-basis ledger added to
  `DeploymentVaultBase` (deposits add asset-amount, withdrawals subtract, never
  negative). Coverage counts `min(claim, principal)`: marked-up yield never
  covers debt, so even a canonical venue's quote quirk cannot mint coverage.
- **`min(now, at-last-accrual)`** — the anti-retro-gaming clamp. Depositing just
  before a touch cannot zero-rate the elapsed undeployed window (snapshot was
  low); withdrawing mid-window costs at most one window of over-charge, which
  the user avoids by poking accrual (any position touch) before withdrawing —
  frontends do it atomically. Errors always fall on the CHARGE side, never the
  free side.
- **`claimedBy`** — one venue's coverage counts for ONE position per owner
  (stamped at `registerDeploymentVenue`, cleared on deregister), killing the
  multi-position double-cover.
- Coverage reads are `try/catch` + gas-capped like the LE's venue probes; any
  failure ⇒ coverage 0 (charge-side fallback, never a DoS).

**Rejected alternatives:** (a) zero-rate *segments* stamped at a borrow-to-vault
path — no such mint path exists in the port (`mintTo = p.owner`, `Cdp.sol:1802`),
and stamping trusts a moment-in-time event while coverage is a standing state;
(b) trusting `retrievableCdt` marks from any factory vault — HP-38b; (c) keying
on `CuratorRegistry.isListed` — CuratorVaults aren't registrable venues, and
CDT-denominated listed shells escape redemption teeth until the HP-31 payment
floor ships (deferred, see §5).

### CS-2 (RULED here): the discount applies to BOTH pools' gross interest

The uncovered fraction scales the summed segment interest (regular + peg) in
`_accruePosition` before SystemDiscounts. Fixed-rate segments are scaled too: a
deployed borrower pays zero regardless of lock structure (HP-43(1) — the charge
cannot exceed the gain; a lock only matters while uncovered). Segment machinery,
smoothing, and the avoidance seam are untouched.

## 3. The split (claim 2) — what lands where

| Piece | Source | Landing |
|---|---|---|
| `declareProtocolRate(uint256)` onlyCurator → `registry.declareRate` | uncommitted seam / `VenueVault.sol:542-544` | `CuratorVault.sol` — un-bricks the protocol leg |
| `curatorFeeWad` + `pendingCuratorFee` + `CURATOR_FEE_GATE_S = 7 days` + `declareCuratorFee` (raise gated 7d, cut immediate) + `_applyPendingCuratorFee` | `a07f8a86` | `CuratorVault.sol` |
| Split arithmetic in `settleProtocolPayment`: `curatorPay = gain × curatorFeeWad`, capped at `gain − protocolPay`; gather both legs; **protocol-first** on partial liquidity; curator paid in the deposit asset, un-converted, un-ranked; user = residual in share price | `a07f8a86` / `VenueVault.sol:462-501` | `CuratorVault.sol`, keeping master's `recordPayment` registry API |

Sanity: `protocolPay + curatorPay ≤ gain` by construction; `lastSettledAssets`
only ratchets up on gain settles; principal is never touched (HP-30).

## 4. Claim 3 — no negative carry, made formal

Cost legs on deployed debt, each individually bounded by realized yield:

1. Accrual = 0 while covered (CS-1) — cost of DEBT is zero.
2. Wrapper intent keeper fee ≤ 5% of the realized yield delta above the user's
   checkpoint (`extFulfillIntent` STEP 1/4 — principal never keeper-touchable).
3. Curator-layer charge `protocolPay + curatorPay ≤ gain` (§3), gains-only.

⇒ total cost ≤ realized yield on deployed capital, with zero cost when yield is
zero. **Negative carry is impossible by construction** (HP-43(1)).

Proof artifacts shipping with the change:

- Foundry property/fuzz: full-coverage accrual == 0 across fuzzed
  time/segments/splits; partial coverage charges exactly the uncovered fraction;
  the min-clamp blocks the retro-deposit game; withdraw/recall restores accrual;
  `settleProtocolPayment` never pays out more than the realized gain and never
  lowers a depositor's claim below principal absent venue loss.
- Invariant harness additions: `coverage ≤ totalDebt` ghost;
  `lastSettledAssets` monotone outside loss paths; charge ≤ gain per settle.
- Quint (`specs/quint/solidity_lift/carry_spine.qnt`, PORT-ONLY tree):
  state-machine of {debt, coverage, snapshots, gain, charges} with invariants
  `inv_deployed_cost_zero` and `inv_charge_le_gain`.

## 5. N2 rows (added to specs/CAPITAL_LOSS_SURFACE.md BEFORE handlers)

| Param | Holder | Loss vector | Mitigation |
|---|---|---|---|
| `canonicalVenue` allowlist (`registerCanonicalVenueTarget`) | factory owner, pre-renounce | a hostile canonical target lets marks zero-rate debt (revenue loss, not principal loss) | GOV + frozen-at-renounce (WIN); principal-cap bounds the surface |
| `curatorFeeWad` | curator | fee raise dilutes depositor yield | WIN (7d gate, exit first) + CAP (≤ gain − protocolPay) |
| `declaredRate` (now reachable) | curator | mis-declare cuts protocol revenue / depositor yield | CAP (≤ 100%) + WIN (registry 7d gate) + redemption-rank teeth |

Deferred (recorded, not built here): the HP-31 CDT-vault minimum-payment floor
(= avoidance rate) in CuratorRegistry — guards vault-side payment discipline,
not borrower rates; CS-1's canonical gating closes the borrower-side dodge
without it. `CuratorVault` as a registrable `IDeployableVenue` — future product
question.

All new surface is **PORT-ONLY (N4)**: no Rust analogue; tagged in commit body +
KNOWN-BY-DESIGN register.
