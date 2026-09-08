# Carry Vault Factory — Design Memo

**Date:** 2026-08-17 · **Repo:** membrane-solidity (`feat/auction-liquidation-fee-and-modes`)
**Scope:** a permissionless factory for fixed-`(collateral venue, target LTV)` tokenized
carry vaults — ERC-4626 share tokens any-size users hold instead of individual CDPs —
designed frontend-first so a normal user can both *create* and *use* a vault.

**This is a memo only. No `CarryVaultFactory.sol` or `CarryVault.sol` was written**,
because the two carry activation blockers (ERC-4626 oracle adapter wiring, `declareRate`
seam) are in flight in a separate session and this design must land on top of their
final shape. Any interface below is a PROPOSAL, not applied. PORT-ONLY throughout —
no Rust counterpart; will need a KNOWN-BY-DESIGN entry at ship time.

## Verdict

**Possible today: YES** — `DeploymentVaultFactory.sol:119-179` already implements the
core pattern (owner-registered audited implementations → permissionless instantiation,
venue-key dedup, seed-funded conformance probe with permanent dead shares). The carry
factory adds one parameter axis (target LTV) and CDP wiring.

## Context — why these vaults exist (min-debt economics, 2026-08-17 research)

- The keeper-whole minimum standalone debt is ≈ **$3.4 × basefee-in-gwei** (stipend
  $4/gwei per `LiquidationEngine.sol:367-368`, fee-cap cliff at
  `LiquidationEngine.sol:2113-2117`, assuming liquidation near 80% LTV).
- Post-Dencun worst observed cascade basefee: ~100 gwei (Oct 10 2025, $19B
  liquidation day) → ~$340 minimum. Historical tail: 985 gwei (Aug 5 2024) → ~$3.3k;
  >2,000 gwei (May 19 2021) → ~$6.8k ≈ Maker's dust floor.
- Recommended standalone `debtMinimum`: **~$500** (keeper-whole through ~145 gwei);
  the >150-gwei tail is handled by hours-long deferral (spikes decay same-day), not by
  a larger floor.
- Everyone below $500 is served by carry vaults: users hold shares, the vault holds
  one aggregate CDP that dwarfs every floor by construction. **Effective user minimum:
  ~$0** (bounded only by share dust). This is the launch differentiator vs Maker
  (7.5k dust) / Liquity v2 (2,000 BOLD).

## Design

### Factory (`CarryVaultFactory`, mirrors `DeploymentVaultFactory`)

| Concern | Choice | Rationale |
|---|---|---|
| Implementation registry | `registerImplementation(id, impl)` owner-only; instantiation permissionless (same as `DeploymentVaultFactory.sol:119`) | Audited-template model: users pick parameters, never code |
| Create call | `createCarryVault(bytes32 implId, address venue, uint16 targetLtvBps, uint256 seedAmount)` | One call, four args, all frontend-expressible |
| LTV rail | `targetLtvBps` clamped to `[LTV_FLOOR, maxBorrowLtv(venue)]`, validated at creation AND re-read live by the vault (Disco can lower LTV later; the vault borrows to `min(target, live maxBorrowLtv)`) | A reckless vault is unrepresentable; every vault is valid by construction. No extra safety band needed — drift past the threshold is handled by the liquidation path itself (see vault mechanics) |
| Dedup + address | CREATE2, `salt = keccak256(implId, venue, targetLtvBps)`; `vaultFor[salt]` reverts on duplicate | One canonical vault per (venue, LTV) — no liquidity fragmentation; frontend can compute the address pre-confirmation |
| Name/symbol | Auto-generated (`"Membrane Carry wBTC 40"` / `"mcWBTC-40"`), NOT user-supplied | No name-squatting/phishing surface; uniform frontend rendering |
| Seed | `seedAmount ≥ debtMinimum / targetLtv` pulled from creator; funded conformance probe (deposit → loop to target → unloop half → return half); remainder stays as dead shares | Vault's CDP is born above the debt floor and never re-binds; inflation defense; probe proves the full loop both directions (mock-tautology lesson) |
| Registration | Factory auto-registers the vault with `CuratorRegistry` (rate declaration seam) and enrolls the CapController ramp | Creation is ONE tx; no follow-up admin choreography |

### Vault (`CarryVault` implementation, ERC-4626)

- **Transferable shares — RESOLVED SAFE (2026-08-17).** The non-transferable house
  rule's rationale (`specs/AUTONOMOUS_COLLATERAL.md` §11.8.1) is the anti-hollow-out
  defense: a position owner who could transfer its *deployment-vault* shares away
  pre-liquidation would zero `retrievableCdt(owner)` and defeat the venue recall.
  That constraint binds the DEPLOYMENT-VAULT layer, and it still holds here: the
  CarryVault contract is the position owner, its DV shares remain mint/burn-only and
  never leave it. Carry-layer shares changing hands between users moves nothing at
  the DV layer, so recall integrity is untouched. Carry shares are therefore
  transferable — they ARE the tokenized product.
- Structure: user deposits collateral asset → CDP deposit → borrow CDT to target LTV
  → **deposit the borrowed CDT into DeploymentVault(s) registered on the position's
  venue list** (the `_step1_5_venueRecall` registration path, `Cdp.sol` Stream-4
  DV-1..3). Both legs earn: collateral yield + venue yield on the deployed CDT.
  Interest-free borrow (carry borrowers exempt from `avoidanceRate`,
  `CuratorRegistry.sol:136` genesis 1% applies to non-carry only) keeps share
  accounting index-free.
- **No rebalancing (owner-ruled 2026-08-17).** There is no `crank()`, no band, no
  keeper. Deleveraging IS the protocol's liquidation path: when LTV drifts over the
  threshold, a partial liquidation recalls deployed CDT from the venue list 1:1
  against debt (`_step1_5_venueRecall` credits `debtRepaid` before any collateral
  sale) and restores the position to borrow-LTV. Capital cost per delever event is
  low by construction: the Euler-exact caller ramp starts near zero at the
  threshold, the recall leg needs no DEX swap, and the gas stipend is amortized over
  the vault's aggregate position. Releveraging (borrow more after collateral
  appreciation) happens opportunistically inside user `deposit` flows — no
  standing keeper cost.
- NAV: `totalAssets = collateralValue + deployedCdtValue − debtValue` in asset
  units, priced by the protocol Oracle (same feeds as solvency — no second oracle
  surface). Liquidation-fee drag on delever events is socialized pro-rata via NAV,
  which is the explicit price of keeperless operation.
- Withdraw: recall/unloop as needed, per-tx slippage bound; oversize withdrawals
  bounded by route liquidity (`maxWithdraw` reflects it honestly).
- Engine precondition (landed 2026-08-17): the remainder guard in
  `_getRepayQuantities` (LEP.port.remainder_guard) escalates any partial that would
  strand sub-minimum debt to a full liquidation, so vault positions can never be
  parked below `liqDebtMinimum` by the delever path itself. Note the DEPLOYED floor
  is `2000e18` (`DeployFullSystem` override, script:347), not the 100e18 constructor
  default.

### Frontend flow

```text
CREATE (advanced users)                     USE (everyone)
  pick collateral  ──┐                        pick vault card (APY, risk band)
  pick risk preset ──┤ one tx:                │
   Low  = 40% LTV    │ createCarryVault()     ▼ one tx (zap router):
   Mid  = 55%        │  → address known       deposit any size ≥ ~$1
   High = max−gap  ──┘    pre-confirm         → hold mcWBTC-40 (plain ERC-20/4626)
                                              withdraw any size, any time
```

Discovery is fully on-chain at MVP: the factory enumerates vaults; each vault exposes
`targetLtvBps`, live LTV, and net APY (registry `realizedRate`) as views — no indexer
required.

## Security considerations

1. **Reckless creation** — impossible by the LTV rail; a vault can only endanger its
   own depositors and never exceeds protocol `maxLtv`; CapController ramps its growth.
2. **Inflation attack** — dead-share seed + virtual-offset (CuratorVault precedent).
3. **Liquidation-as-rebalance drag** — delever events charge the caller ramp +
   protocol `liqFee` + stipend against vault NAV. Acceptable by design (ruled
   2026-08-17: cheaper than a standing keeper), but the memo's numbers must be
   validated: model fee drag per delever event vs the keeper cost it replaces at
   several volatility regimes before ship. High-`targetLtv` vaults delever more
   often — the risk dial is honest as long as the frontend shows realized drag.
4. **Loop MEV/slippage on deposit/withdraw legs** — per-iteration slippage bound
   (the recall delever leg needs no swap; only user-initiated loops do).
5. **Oracle staleness** — same policy as protocol solvency checks; on stale feed the
   vault pauses deposits/loops but never blocks `withdraw` of unencumbered collateral.
6. **Dishonest rate declaration** — registry's trailing `realizedRate` check already
   covers it.
7. New governance params (`LTV_FLOOR`, seed size) each need a
   `CAPITAL_LOSS_SURFACE.md` row BEFORE the handler is written (design-review gate).
8. **Recall-integrity dependency** — the whole delever path leans on
   `_step1_5_venueRecall` and non-transferable DV shares; any future change to DV
   share transferability re-opens the hollow-out vector for carry vaults too.

## Recommended sequencing

1. Land the two blockers (owned by the Carry Trade Analysis session) — critical path.
2. `CarryVault` impl + `CarryVaultFactory` (this memo), kill tests + probe tests.
3. Flagship launch vault: **low-LTV BTC carry on the highest-redeemability venue**,
   seeded by protocol; factory ships live but unadvertised.
4. Frontend create/use flows against the factory views.

**Owner decisions already made (2026-08-17):** transferable carry shares (resolved
safe — the anti-hollow-out rule binds the DV layer, whose shares never leave the
CarryVault); no rebalancing (liquidation-as-delever); borrowed CDT deployed into
the position's venue list for recall-based deleveraging.

**Remaining owner decision:** whether the deployed `liqDebtMinimum` stays at
`2000e18` or moves to the ~$500 keeper-whole recommendation — carry vaults are
indifferent (aggregate positions), so this is purely a standalone-borrower call.
