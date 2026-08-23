# CollateralSwap Module — Design Memo

**Date:** 2026-08-16 · **Repo:** membrane-solidity (branch `feat/auction-liquidation-fee-and-modes`, off master `a3189fe`)
**Scope:** A generalized *in-place collateral swap* — release a position's collateral entry for denom A, credit an entry for denom B (or several B's), leave total debt and rate segments untouched, enforce **oracle-valued equivalence (≥)** across the swap. The mechanism is a **user-initiated flash-swap**: the position owner (or operator) releases collateral A to a **user-supplied receiver/router**, a callback runs, and by the end of the transaction the position must hold incoming allowed collateral worth **≥ the released value at our oracle prices**. The protocol holds **no venue logic** — Pendle redemption, DEX routing, LST unwind, whatever, all happen in the user's receiver. Delegated to an EXTERNAL module (the `LiquidationEngine` external-delegation pattern) because `Cdp.sol` is far over the EIP-170 runtime limit (measured below).

**This is a memo only. No CollateralSwap code was written.** It records a proposed mechanism pinned to the existing chassis; nothing here is applied. Every ruling carries a stable ID (`CSM-N`) — cite these, never renumber.

---

> ## ⊘ Revision 2026-08-16 — owner Rulings A & B (this doc is a decision record; superseded entries are struck, not deleted)
>
> **Ruling A (rename).** "collateralMorph"/"morph" was vague. The module, the Cdp hook, and every term become **CollateralSwap**: `collateralSwapModule` (state/module), `swapCollateralEntry` (the Cdp hook — name kept), `onlySwapModule` / `NotSwapModule` (auth gate/error), `CollateralSwapped` (event). All former `morph*` identifiers below are renamed in place.
>
> **Ruling B (redesign).** The original design was a **keeper/whitelist-edge module** that held Pendle logic and could only move a matured PT along a single owner-registered `morphTarget[A]=B` edge. **That mechanism is superseded.** The live design is a **user-initiated flash-swap**: the position owner may swap **any** of their collateral into **any other allowed** collateral, flash-loan style — the hook *releases* A to a user-supplied receiver, *invokes a callback*, then *measures and re-values* what came back and asserts the invariants. The protocol holds no venue logic. The keeper survives only as **one special client** for matured PTs (§4, CSM-12).
>
> **Superseded / amended rulings:** CSM-5 (the `morphTarget` per-edge whitelist) is **superseded** — the blast-radius bound is now the swap invariants themselves, not an edge list. CSM-2 (debt invariant) is **amended** — total debt is still invariant, but per-asset debt *attribution* (`totalBorrowedAgainstAsset` / `supplyCaps[].debt_total`) moves A→B (CSM-11). CSM-3 (tolerance) is **amended** — equivalence is `≥` (not `==`), tolerance is a governed policy number, not a par-only ≤10bp constant. New rulings CSM-7…CSM-12 record the flash-swap mechanism. CSM-1/4/6 and all CSM-OQ-* survive with the rename applied.

---

> ## ⊘ Revision 2026-08-16 (second batch) — owner Ruling F (onboarding-window swap treatment)
>
> **Ruling F (window-asset swaps).** The §10/CSM-9 recommendation to lock the **OUTGOING** leg is **reversed**, and the CSM-9 rule forbidding an **INCOMING** onboarding-window leg is **superseded**. Both were premised on the collateral onboarding withdraw-lock — which the owner has ruled over-broad and **removed from `Cdp.withdraw`** (as shipped: the lock now binds **BACKING** capital only — Transmuter tranches / Disco stake — never borrower position collateral; see the `Cdp.sol:1339-1342` comment marking the removed call, and `test_Withdraw_AllowedDuringOnboardingWindow`, `test/Cdp.t.sol:1023`, which asserts the new behavior). Consequences:
> - **(a) Outgoing window-assets are freely swappable**, exactly as they are now freely withdrawable. The §10 "onboarding-lock bypass" argument **collapses**: withdrawing the window asset directly is already permitted, so a value-equal swap-out can be no worse — there is no lock left to bypass.
> - **(b) Swapping INTO an onboarding-window asset is allowed**, subject to three checks recorded as **CSM-13** (new): (1) re-run `requireBorrowAllowed`'s tranche-stake cap for the incoming denom, treating the position's existing debt as newly attributed to it; (2) supply-cap + `totalBorrowedAgainstAsset` accounting on both denoms (already CSM-11); (3) the solo-position rule (DISCO-FAMILY-KEYING §14 / DFK-14–15) — swap-into-window inside a MIXED position reverts, but converting an ENTIRE position to the window asset is a fresh window position and is allowed.
>
> **Effect on the ledger:** CSM-9 is **SUPERSEDED**; §10 is **REVERSED**; new row **CSM-13** records the swap-into-window rule; §2, the §3 hook invariants (steps 4 & 9), §5 security posture, and the §9 diff are updated in place.

---

## Verdict

**Feasible on the existing chassis: YES, with one hard gate.** The accounting rewrite reuses helpers that already exist (`_findStoredCassetIdx`, `_spliceCollateralEntry`, `_enforceSupplyCap`, `collateralRateAssurance`, the `supplyCaps`/`totalBorrowedAgainstAsset` bookkeeping, `_requirePriceSafe`, oracle valuation). The Cdp-side surface is **one privileged function plus one set-once address** — the entire venue/redemption/routing logic lives in the user's receiver (voluntary path) or in a protocol-blessed receiver (keeper path), exactly as `pullFee`/`sellCollateralViaWall` keep engine mechanics out of Cdp. The hard gate is contract size and the wiring window: **Cdp already exceeds EIP-170 by 26,495 bytes** (below), and its organ graph is frozen by a one-shot `initialize()` followed by `renounceOwnership()`. Both constraints shape the design and are called out as `CSM-OQ-1`/`CSM-OQ-2`.

**Measured Cdp bytecode size (this branch, `forge build --sizes`):**

| Contract | Runtime | Init | Runtime margin vs 24,576 |
|---|---|---|---|
| **Cdp** | **51,071** | 52,283 | **−26,495 (over limit)** |
| LiquidationEngine | 20,451 | 20,935 | +4,125 (under) |

Cdp is one of the known-red EIP-170 trio. This memo's whole reason for existing is that the swap logic **must not** add materially to that 51,071 — the hook is deliberately a thin *release / callback / measure / re-value / accounting* rewrite over existing helpers, and **all** venue bytecode (Pendle/DEX/LST/router) sits in the receiver, which is user-supplied on the voluntary path and off Cdp entirely.

---

## 1. How Cdp stores position collateral (the surface we rewrite)

A position is `StoredPosition` (`Cdp.sol:341-364`), keyed in `mapping(uint256 => StoredPosition) internal _positions;` (`Cdp.sol:366`). Its collateral is a per-asset list `CdpInternal.CAsset[] collateral_assets;` (`Cdp.sol:344`). `CAsset` (`contracts/lib/CdpInternal.sol:38-47`):

```solidity
struct CAsset {
    bytes32 asset_denom;         // denom key (NOT a token address)
    uint256 asset_amount;        // token base-unit balance held for this position
    uint256 max_borrow_LTV;      // = max_LTV - BORROW_LTV_GAP (floored 0)
    uint256 max_LTV;
    uint256 rate_index;
    uint256 peg_rate_index;
    uint256 max_threshold_to_delay;
}
```

The denom→token and denom→params indirection matters for a swap:

- **Denom → ERC20:** `mapping(bytes32 => IERC20) public assetToken;` (`Cdp.sol:423`), set by owner-only `setAssetToken(bytes32 denom, address token)` (`Cdp.sol:943-947`). `assetToken[denom] == address(0)` is the "unregistered" sentinel — deposit reverts `UnregisteredCollateral` (`Cdp.sol:1234`).
- **Denom → LTV params + onboarding gate:** NOT stored in Cdp; read live from the sibling `Collateral public collateral;` via `collateral.currentMaxLTV(denom)` (`Collateral.sol:332`) and `collateral.currentThresholdToDelay(denom)` (`Collateral.sol:357`). **`collateral.requireWithdrawAllowed(denom)` (`Collateral.sol:391-399`) reverts `AssetInOnboardingWindow` while `block.timestamp < onboarding_window_end`.** As of 2026-08-16 this lock binds **backing capital only** (Transmuter tranches / Disco stake) — **`Cdp.withdraw` no longer calls it** (`Cdp.sol:1339-1342`), so borrower position collateral is freely withdrawable during the window. It is therefore **no longer load-bearing for the swap outgoing leg** (CSM-9 superseded by Ruling F; §10 reversed). The load-bearing gate for swapping *into* a window asset is instead `collateral.requireBorrowAllowed(denom, …)` (`Collateral.sol:405-421`, reverts `BorrowExceedsTrancheCap`), which caps borrow to the Transmuter tranche stake during the window (CSM-13).
- **Deposit crediting (the pattern to mirror on the credit leg)** — `Cdp.sol:1274-1301`: find-or-push a `CAsset` (via `_findStoredCassetIdx`), inheriting `ltv`/`bltv`/`ttd` from the `collateral` registry (`Cdp.sol:1269-1271`, `1284`/`1291`); then update the two parallel trackers:
  - `collateralRateAssurance[denom] += credited;` (`Cdp.sol:1294`)
  - `supplyCaps[supplyCapIndex[denom] - 1].current += credited; _enforceSupplyCap(sc);` guarded by `if (supplyCapIndex[denom] != 0)` (`Cdp.sol:1295-1299`)
- **Withdraw debiting (the pattern to mirror on the release leg)** — `Cdp.sol:1353-1379`: subtract `asset_amount`, `_spliceCollateralEntry` when it hits 0 (audit M-6, prevents unbounded array growth, `Cdp.sol:1366`), then:
  - `collateralRateAssurance[denom] = CdpInternal.satSub(collateralRateAssurance[denom], amount);` (`Cdp.sol:1369-1371`)
  - `supplyCaps[...].current = CdpInternal.satSub(sc.current, amount); _enforceSupplyCap(sc);` (`Cdp.sol:1372-1379`)
- **Per-asset debt attribution (new for the redesign — CSM-11):** a position's principal is attributed to its `borrowAsset` denom via `mapping(bytes32 => uint256) public totalBorrowedAgainstAsset;` (`Cdp.sol:314`, incremented on borrow at `Cdp.sol:1538`/`1758`) and `supplyCaps[].debt_total` (`Cdp.sol:236`, updated at `Cdp.sol:1540`/`1760`, satSub'd on repay at `2068`/`2071`). If a swap releases the exact denom the position borrowed against, this attribution must move A→B.
- **SupplyCap struct** (`Cdp.sol:232-237`): `{ bytes32 asset_denom; uint256 cap; uint256 current; uint256 debt_total; }`; `supplyCapIndex` is **1-based, 0 = absent** (`Cdp.sol:319`). `_enforceSupplyCap` (`Cdp.sol:4285-4302`) supports an absolute cap or a ratio-of-basket cap.

**Load-bearing consequence:** a value-equivalent swap A→B is *not automatically health-neutral*. The credited entry inherits **B's `max_LTV`** (read live from `collateral`), which can be lower than A's. Equal *value* at a lower LTV can push a healthy position toward liquidatable. The hook therefore must re-assert solvency after the rewrite (CSM-4).

## 2. How the hook gets privileged authority (the pattern to copy)

- **Wired once, in `initialize(...)`** (`Cdp.sol:909-936`), alongside `auction`, `oracle`, `revenueDistributor`, `ltvDisco`, `transmuterJunior/Senior`. One-shot: `if (_initialized) revert AlreadyInitialized();` (`:918`), `_initialized = true;` (`:933`). The deploy script then calls `renounceOwnership()` and the graph is **frozen** — the per-sibling setters were deliberately deleted (`initialize` NatSpec, `Cdp.sol:894-895`).
- **Gate template:** `modifier onlyEngine()` (`Cdp.sol:814-817`): `if (msg.sender != address(liquidationEngine)) revert NotEngine();`. The swap hook copies this shape as `onlySwapModule` (below).
- **The delegation template to copy — `pullFee`** (`Cdp.sol:3883-3886`, body to `:3895`): an `onlyEngine` **pure token transfer** that moves collateral out (`Tokenfactory.send` for pooled, `IUsdcCustody(clone).pushOut` for custodied) and *deliberately does not touch position accounting*. The swap hook is the same custody/accounting split, plus a flash callback.
- **User authorization idiom (voluntary path):** `_authorizedFor(address positionOwner)` (`Cdp.sol:1162-1163`): `msg.sender == positionOwner || positionOperator[positionOwner][msg.sender]`, backed by `mapping(address => mapping(address => bool)) public positionOperator;` (`Cdp.sol:605`). The `collateralSwapModule` performs this owner/operator check before invoking the hook (see §3 auth note).

## 3. Cdp-side hook — `swapCollateralEntry` (the ONE new privileged function)

### Proposed signature

```solidity
/// @notice In-place collateral swap (flash pattern). Release `fromAmount` of
///         `fromDenom` from `positionId` to `receiver`, run `receiver`'s
///         callback, then require the position received allowed collateral
///         worth >= the released oracle value, re-assert solvency, leave total
///         debt/rate-segments untouched. `onlySwapModule` + `nonReentrant`.
function swapCollateralEntry(
    uint256 positionId,
    address positionOwner,      // module has already authenticated owner/operator (voluntary) or maturity (keeper)
    bytes32 fromDenom,
    uint256 fromAmount,
    bytes32[] calldata toDenoms, // one or many allowed incoming denoms
    address receiver,            // user-supplied router (voluntary) or protocol-blessed receiver (keeper)
    bytes calldata data          // opaque payload forwarded to the callback
)
    external
    onlySwapModule       // msg.sender == collateralSwapModule, else revert NotSwapModule()
    nonReentrant         // matches deposit/withdraw (Cdp.sol:1180-1184, 1321-1325)
    returns (uint256[] memory credited);
```

**Auth note.** The hook is `onlySwapModule`: only the wired `collateralSwapModule` may call it (blast-radius bound #1, and the reason all orchestration stays external — CSM-OQ-1 size argument). The module authenticates the actor *before* calling: on the **voluntary path** it checks `_authorizedFor(p.owner)` semantics (the caller is the position owner or an approved operator); on the **keeper path** (CSM-12) it checks PT maturity and uses a protocol-blessed receiver instead of an owner signature. The hook trusts the module for that authentication (same trust as `onlyEngine`), because the *value/solvency invariants below* — not the caller identity — are what bound the damage.

### New Cdp state (minimal — this is the entire size cost)

```solidity
address public collateralSwapModule;                  // set-once, wired before renounce (CSM-OQ-2)
modifier onlySwapModule() { if (msg.sender != collateralSwapModule) revert NotSwapModule(); _; }
// setter (owner-only, called in the same deploy tx BEFORE renounceOwnership — CSM-OQ-2):
//   setCollateralSwapModule(address)  — set-once, house style (revert if already wired)
```

There is **no `morphTarget` edge map** — the per-edge whitelist of the superseded design is gone (see CSM-5, superseded). "Which A→B is allowed" is answered generically: any *registered, enabled, non-onboarding-window* denom is a legal incoming leg, and the value/solvency invariants do the containment.

### Invariants the hook MUST check (in order)

1. **Caller** — `onlySwapModule`.
2. **Position exists & owner matches** — `StoredPosition storage p = _positions[positionId]; if (!p.exists || p.owner != positionOwner) revert PositionNotFound(positionId);`
3. **A present with amount** — `uint256 idx = _findStoredCassetIdx(p, fromDenom); if (idx == max) revert AssetNotInBasket(fromDenom); if (p.collateral_assets[idx].asset_amount < fromAmount) revert InsufficientCollateral(fromDenom);`
4. **Incoming denoms registered & enabled** — for each `toDenom`: `if (address(assetToken[toDenom]) == address(0)) revert UnregisteredCollateral(toDenom);`. **AMENDED (Ruling F):** an incoming onboarding-window asset is now **allowed** (CSM-9's window-forbiddance superseded), but a swap *into* a window asset must additionally satisfy **CSM-13** — re-run `collateral.requireBorrowAllowed(toDenom, …)` (`Collateral.sol:405-421`) with the position's existing principal treated as newly attributed to `toDenom` (tranche-cap), and honor the solo-position rule (swap-into-window inside a MIXED position reverts; whole-position conversion is a fresh window position). The **OUTGOING** leg is **not** withdraw-locked — Ruling F reverses the former `requireWithdrawAllowed(fromDenom)` recommendation, because `Cdp.withdraw` no longer locks borrower collateral, so a swap-out can be no more permissive than an already-allowed direct withdraw.
5. **Oracle-safety gate, leg A (pre-release):** `_requirePriceSafe(fromDenom);` (`Cdp.sol:4270-4273`: reverts `PriceUnsafe` if `!oracle.isPriceSafe(denom)`). A swap while A's feed is tripped must revert *before* releasing anything.
6. **Snapshot incoming balances (reentrancy posture — CSM-10):** for each `toDenom`, `balBefore[j] = assetToken[toDenom].balanceOf(address(this));`. Record `valueIn`'s *inputs* now but compute `valueIn` at post-callback prices (step 8) so both legs are valued at one consistent oracle observation.
7. **Release A + callback (flash):**
   - `Tokenfactory.send(assetToken[fromDenom], receiver, fromAmount);` (mirror `pullFee`'s pooled path; custodied/USDC denoms out of scope — see §6).
   - `ICollateralSwapReceiver(receiver).onCollateralSwap(positionId, fromDenom, fromAmount, toDenoms, data);`
   - The callback does **all** venue work (Pendle redeem, DEX route, LST unwind) in the receiver and pushes the incoming collateral back to Cdp. Cdp trusts **nothing** the receiver reports.
8. **Measure + re-value both legs at post-callback prices (≥, not ==):**
   - `_requirePriceSafe(fromDenom); for each toDenom: _requirePriceSafe(toDenom);` (both feeds must still be safe *after* the callback — a swap that straddles an oracle trip reverts; CSM-8).
   - `credited[j] = assetToken[toDenom].balanceOf(address(this)) - balBefore[j];` (measured delta, never self-reported).
   - `valueIn = value(fromDenom, fromAmount); valueOut = Σ value(toDenom, credited[j]);` reusing Cdp's existing valuation (`positionCollateralValue`/`positionCollateral`, `Cdp.sol:3753-3757, 3804`, `oracle.getPrice`).
   - `if (valueOut + tol < valueIn) revert SwapValueLoss(valueIn, valueOut);` where `tol` is a **governed policy tolerance** (a real market trade on the voluntary path carries slippage), *not* the par-only ≤10bp constant of the superseded design (CSM-3 amended).
9. **Accounting rewrite — both denoms (CSM-11):**
   - *Release A* — mirror withdraw (`Cdp.sol:1360-1379`): reduce `asset_amount` by `fromAmount`, `_spliceCollateralEntry` if it hits 0; `collateralRateAssurance[fromDenom] = satSub(…, fromAmount)`; if `supplyCapIndex[fromDenom] != 0` then `sc.current = satSub(sc.current, fromAmount)`.
   - *Credit each B* — mirror deposit (`Cdp.sol:1274-1299`): find-or-push a `CAsset` inheriting `currentMaxLTV`/`BORROW_LTV_GAP`/`currentThresholdToDelay`; `collateralRateAssurance[toDenom] += credited[j]`; if `supplyCapIndex[toDenom] != 0` then `sc.current += credited[j]; _enforceSupplyCap(sc);` (the credit leg is where a B supply-cap breach correctly reverts the whole swap).
   - *Move debt attribution if the released denom is the position's `borrowAsset`* — `totalBorrowedAgainstAsset[fromDenom] -= principal; totalBorrowedAgainstAsset[toDenom] += principal;` and the matching `supplyCaps[].debt_total` moves (`Cdp.sol:314, 236, 1538-1540, 2068-2071`). **AMENDED (Ruling F / CSM-13):** if `toDenom` is onboarding-windowed, a `requireBorrowAllowed(toDenom, …)` re-check is **required** — the position's existing principal is treated as **newly attributed** to `toDenom` and must fit that denom's Transmuter tranche-stake cap, else the swap is a borrow-cap bypass (seasoned-collateral debt landing on a window asset that has no tranche backing). Update `p.borrowAsset` to the new denom.
10. **Post-swap solvency (the health guarantee — CSM-4):** re-run the same solvency assertion `withdraw` uses so a swap can never push a healthy position into a liquidatable state (guards the lower-`max_LTV`-B case from §1). Revert `SwapWouldUndercollateralize(positionId)` otherwise.
11. `emit CollateralSwapped(positionId, fromDenom, fromAmount, toDenoms, credited);`

**What the hook does NOT do:** touch `rate_segments`, `peg_rate_segments`, `pending_interest`, or mint/burn CDT. **Total** debt is invariant across the swap; only its per-asset *attribution* moves (CSM-11). That total-debt invariance is the mechanism's defining property.

## 4. Receiver contracts

**Voluntary path (primary).** The receiver is **user-supplied** — an arbitrary router the position owner trusts to redeem/route A into allowed B collateral and return it to Cdp within the callback. The protocol ships an `ICollateralSwapReceiver` interface (one method, `onCollateralSwap`) and holds **zero** venue logic. This is the whole point of Ruling B: Pendle, Curve, a 1inch route, a Lido unwind — all live in the caller's receiver, off Cdp, and are bounded only by the value-equivalence + solvency invariants.

**Keeper path — matured PTs (CSM-12, the one special client).** A post-expiry Pendle PT is **par-redeemable** (PT→SY 1:1 at maturity, then SY→underlying at the SY exchange rate) — no market trade, deterministic. Positions should not sit on dead PTs waiting for the owner to act, so a keeper may trigger the **same** `swapCollateralEntry` flash interface with a **protocol-blessed receiver** (a wired `PendleMaturedRedeemReceiver` holding the Pendle redeem call) instead of an owner signature; the module gates this path on `IPendlePrincipalToken(token).isExpired() == true` so it is only ever available for objectively-matured PTs. Because the receiver is protocol-blessed and the leg is par, the value tolerance for this client is the tight near-zero constant (the redemption is deterministic), while the voluntary path uses the governed slippage tolerance. Everything else — release, measured-delta credit, both-denom accounting, both-leg oracle gate, post-swap solvency — is identical. **Pendle interface TO-VERIFY** — exact post-expiry `redeemPY`/`redeemPyToToken` path and the SY→underlying exchange-rate accessor in the deployed Pendle V2 version; the par assertion is `received ≥ amount × SY-rate`, not `≥ amount` (CSM-OQ-4).

## 5. Security posture

- **Blast radius — now bounded by the invariants, not an edge whitelist (CSM-5 superseded).** With the `morphTarget` per-edge whitelist gone, the containment is: (1) `onlySwapModule` — only the one wired address calls the hook; (2) the module authenticates owner/operator (voluntary) or maturity (keeper) *before* calling; (3) incoming denom must be *registered and enabled* — an onboarding-window incoming leg is allowed only under **CSM-13** (tranche-cap re-check + solo-position rule; Ruling F); (4) **oracle value-equivalence (≥)** at post-callback prices with both feeds safe; (5) **post-swap solvency re-assert**. Worst case a fully-compromised module can do: force *value-neutral-or-better, solvency-preserving* swaps between allowed denoms on positions — a nuisance (an unwanted-but-fair conversion into another good collateral), **not** a theft and **not** an undercollateralization. This is a *wider* nuisance surface than the superseded whitelist (which pinned the destination to one edge), and that trade is deliberate: Ruling B wants users to reach any allowed collateral. The value, solvency, and tranche-cap invariants live in **Cdp**, so the "no theft / no undercollateralization" bound survives module compromise.
- **Reentrancy (CSM-10).** `swapCollateralEntry` carries `nonReentrant`, matching `deposit`/`withdraw` (`Cdp.sol:1180-1184, 1321-1325`). **The callback IS a reentrancy vector** and is designed for explicitly: it executes *inside* the guarded frame, so the receiver **cannot** re-enter any `nonReentrant` Cdp entrypoint (deposit/withdraw/borrow/repay/liquidate/swap). Guard posture — *what is read before vs after the callback*:
  - **Before callback:** position existence/owner, the A entry + amount, leg-A oracle safety, incoming-balance snapshots. A is released (transferred out) here.
  - **After callback:** the incoming balance *deltas* (measured, never trusted), both legs re-priced and re-checked safe, then the accounting rewrite and solvency assertion.
  - **Guaranteed unchanged across the callback:** the position's total debt, rate segments, and every non-swapped collateral entry — because `nonReentrant` blocks the only Cdp paths that could mutate them. The **only** state that legitimately changes across the call is token balances, and those are *measured*, not read-then-trusted. This is the same containment `LiquidationEngine` relies on, applied to a flash callback.
- **Pausability — must live in the module (CSM-6).** `notFrozen` on Cdp is a **no-op** modifier (`Cdp.sol:802-804`) and ownership is renounced, so there is no owner and no pause on Cdp post-deploy. The kill-switch belongs to the `collateralSwapModule`.
  > **⊘ AUTONOMY RULING 2026-08-16 ("it's all autonomous; nothing owner-gated outside launch").** The earlier "a module **owner/guardian `pause()`**" wording described a *perpetual* human admin over a running mechanism — not a valid resting state. Because the swap hook is already **theft-proof and solvency-preserving by invariant** even under full module compromise (§5, first bullet), an *ongoing* discretionary pause is not load-bearing and must NOT be an un-expiring owner power. Corrected design of record — pick ONE of the three autonomous shapes at implementation:
  > - **Shape 1 (preferred):** the module's pause right is a **self-expiring launch fuse** — a `guardian` may `pause()` only until a deploy-time-immutable `pauseSunsetTimestamp`, after which `pause()` reverts forever and the module is permanently autonomous. Covers the launch-fragility window without leaving a standing admin.
  > - **Shape 3:** a **staked/slashable guardian set** (Disco-curation-style — pausing is a bonded action, a wrongful pause is slashable), so the kill-switch itself has skin in the game rather than being owner discretion.
  >
  > Since the module is the sole caller of `swapCollateralEntry`, either shape disables swaps without touching Cdp. A permanent, unbonded module-owner `pause()` is explicitly rejected.

## 6. Gas / size

The hook adds to Cdp: one `address`, one modifier, one owner setter, and one external function whose body is almost entirely calls to **existing** internals (`_findStoredCassetIdx`, `_spliceCollateralEntry`, `_enforceSupplyCap`, `_requirePriceSafe`, `Tokenfactory.send`, the valuation path, the solvency assertion, the debt-attribution satSub/add). Estimated marginal runtime bytecode is small — but Cdp is already **26,495 bytes over EIP-170**, so *any* addition is negative headroom. This design keeps the addition minimal on purpose (**less** than the superseded design, which also carried a `mapping(bytes32=>bytes32) morphTarget` and its setter — both deleted); landing it depends on the size-reduction campaign (`membrane-launch-campaign`) — see `CSM-OQ-1`. All venue bytecode is in the receiver (user-supplied, off Cdp) or the blessed keeper receiver (a separate contract, cf. `LiquidationEngine` at 20,451). Custodied/USDC-clone denoms are **out of scope** for v1 (the flash release uses the pooled `Tokenfactory.send` path only; a par PT redemption or a standard-token swap never touches USDC custody).

## 7. Second-client sketches (the interface generalizes)

- **LST→ETH.** A borrower (or an operator) swaps a stETH/rETH entry into ETH/WETH through a user-supplied `receiver` that hits the Lido withdrawal queue or a Curve/DEX pool. The unwind is **not par**, so the governed value tolerance (not the ≤10bp keeper constant) applies — everything else (release, measured-delta credit, both-denom accounting, both-leg oracle gate, post-swap solvency) is identical. This is exactly why the hook is denom-agnostic and value-checked rather than PT-specific.
- **Borrower collateral rotation A→B.** This is now the **primary** mechanism, not a deferred future item — Ruling B makes voluntary any-to-any rotation the headline use. The owner/operator auth gate (§3 auth note) and the governed slippage tolerance are the only things that differ from the keeper client, and both are handled by the module, not Cdp.

## 8. Settled decisions & open questions

| ID | Decision |
|---|---|
| CSM-1 | **One Cdp-side privileged function**, `swapCollateralEntry(...)`, gated `onlySwapModule` + `nonReentrant`. All venue/redemption/routing logic external (user-supplied receiver on the voluntary path; blessed receiver on the keeper path), mirroring the `pullFee`/`sellCollateralViaWall` split. *(Rename applied per Ruling A: was `onlyMorph`/`collateralMorphModule`.)* |
| CSM-2 | ~~**Debt is invariant.**~~ **AMENDED 2026-08-16 (Ruling B):** **Total** debt is invariant — `rate_segments`, `pending_interest`, CDT are untouched — but per-asset debt *attribution* (`totalBorrowedAgainstAsset`, `supplyCaps[].debt_total`) **moves A→B** when the released denom is the position's `borrowAsset`. See CSM-11. |
| CSM-3 | **Credit the measured balance delta**, never the receiver's self-reported amount. **AMENDED (Ruling B):** value-equivalence is **`≥`, not `==`**, valued Cdp-side at post-callback oracle prices; the par-only ≤10bp constant now applies **only** to the matured-PT keeper client (CSM-12). **AMENDED 2026-08-16 (autonomy ruling) — supersedes every "governed policy tolerance" mention (banner §rev, §3 step 8, §4, §7, §9):** `tol` is NOT an owner/governance dial. It is set by ONE of the autonomous shapes — **shape 2 (preferred):** a **template-fixed** tolerance frozen per receiver-type (an LST-unwind template and a DEX-router template each ship their own immutable `tol`; adding a receiver-type = new template = redeploy); or **shape 3:** a **curated per-collateral-pair** entry in the DISCO §13 metadata registry (staked/bonded, slash-exposed). Since `tol` bounds the value-loss the solvency check will accept, it is a safety parameter and gets the same "discovered/frozen, never a live governance knob" treatment as the DFK-9 ceiling. "Governed policy number" is retired — read it as "template-fixed or curated-bonded." |
| CSM-4 | **Post-swap solvency re-asserted** (same check `withdraw` uses) — a value-equal swap into a lower-`max_LTV` B must not push a healthy position liquidatable. *(Unchanged; reinforced under the redesign.)* |
| CSM-5 | ~~**Blast radius bounded by `onlyMorph` + set-once `morphTarget[from]=to` whitelist + oracle equivalence.**~~ **SUPERSEDED 2026-08-16 (Ruling B):** there is **no** per-edge whitelist. Blast radius is bounded by `onlySwapModule` + module-side owner/operator (or maturity) auth + *registered/enabled* incoming denom (a window incoming leg is allowed only under CSM-13 — Ruling F) + oracle equivalence (≥) + post-swap solvency (CSM-7…CSM-11). A compromised module can force only fair, solvent swaps between allowed denoms — a wider nuisance than the old single-edge bound, no theft. |
| CSM-6 | **Pause lives in the module**, and is autonomous (Cdp has no pause and no owner post-renounce; `notFrozen` is a no-op, `Cdp.sol:802-804`). **AMENDED 2026-08-16 (autonomy ruling):** the module pause is NOT a perpetual owner power — it is a **self-expiring launch fuse** (shape 1, `pause()` dead after a deploy-immutable sunset) or a **staked/slashable guardian** (shape 3). See §5 CSM-6 banner + CSM-OQ-3. |
| CSM-7 | **RULED (Ruling B): user-initiated flash-swap is the mechanism.** The position owner/operator may swap any collateral A into any *allowed* collateral B(s), flash-loan style: the hook **releases** A to a user-supplied `receiver`, **invokes** `onCollateralSwap`, then requires the position to hold incoming allowed collateral worth ≥ the released oracle value by end-of-tx. Protocol holds no venue logic. |
| CSM-8 | **Oracle-safety gate, both legs.** `_requirePriceSafe(fromDenom)` before release and `_requirePriceSafe` on both legs after the callback (`Cdp.sol:4270-4273`); a swap during a tripped oracle — on either leg, before or after — reverts. Both legs are re-valued at one post-callback observation so a swap cannot straddle a price update. |
| CSM-9 | ~~**Incoming asset must be registered, enabled, and NOT in its onboarding window**; and apply `requireWithdrawAllowed` to the OUTGOING leg too (onboarding-lock-bypass argument).~~ **SUPERSEDED 2026-08-16 (Ruling F).** Both halves rested on the collateral onboarding withdraw-lock, which the owner ruled over-broad and **removed from `Cdp.withdraw`** (the lock now binds backing capital only — Transmuter tranches / Disco stake — never borrower collateral; `Cdp.sol:1339-1342`, `test/Cdp.t.sol:1023`). Outgoing window-assets are freely swappable (§10 reversed — a swap-out can be no worse than an already-allowed direct withdraw). Swapping *into* a window asset is allowed under **CSM-13**. Incoming denom must still be *registered + enabled* (`assetToken != 0`). |
| CSM-10 | **Reentrancy posture is explicit.** `nonReentrant` hook; the callback runs inside the guarded frame and cannot re-enter Cdp. Read **before** callback: position/owner, A entry, leg-A oracle safety, incoming-balance snapshots. Read **after**: measured balance deltas, both-leg re-price + re-check, then accounting + solvency. Debt and non-swapped collateral are guaranteed unchanged by the guard; balances are measured, never trusted across the call. |
| CSM-11 | **Both-denom accounting.** Release leg mirrors `withdraw`, credit leg mirrors `deposit` (`collateralRateAssurance` + `supplyCaps[].current` on both). Additionally, per-asset debt attribution (`totalBorrowedAgainstAsset` `Cdp.sol:314`; `supplyCaps[].debt_total` `Cdp.sol:236`) moves A→B when A is the position's `borrowAsset`, and `p.borrowAsset` is updated. |
| CSM-12 | **Keeper path survives ONLY as a special client for matured PTs.** Post-expiry PT is par-redeemable; a keeper triggers the same flash interface gated on `isExpired()`, using a **protocol-blessed receiver** (no owner signature) so positions don't sit on dead PTs. Tight ≤10bp par tolerance for this client only. |
| CSM-13 | **RULED (Ruling F): swapping INTO an onboarding-window asset is ALLOWED**, subject to three checks (this replaces CSM-9's flat window-forbiddance). **(1) Tranche-cap re-check** — re-run `collateral.requireBorrowAllowed(toDenom, …)` (`Collateral.sol:405-421`, reverts `BorrowExceedsTrancheCap`) for the incoming denom, treating the position's **existing** debt as newly attributed to it; without this the swap is a borrow-cap bypass — debt opened against seasoned collateral lands on a window asset that lacks tranche backing. **(2) Both-denom accounting** — supply caps + `totalBorrowedAgainstAsset` move on both legs (already CSM-11). **(3) Solo-position rule** (DISCO-FAMILY-KEYING §14 / DFK-14–15): swapping into a window asset inside a **MIXED** position must **revert**; converting an **ENTIRE** position to the window asset is equivalent to opening a fresh window position and is **allowed**. The OUTGOING leg carries no window lock (Ruling F; §10 reversed). |
| CSM-OQ-1 | **Size gate.** Cdp is 51,071 B (−26,495 vs EIP-170). The hook must land alongside/after the size-reduction campaign; measure the marginal bytecode before committing. The redesign is *smaller* than the superseded one (no `morphTarget` map/setter). |
| CSM-OQ-2 | **Wiring window.** `collateralSwapModule` must be set in the same deploy sequence **before `renounceOwnership()`** — either folded into `initialize()` or via a set-once setter called pre-renounce. After renounce the graph is frozen. (No per-edge whitelist to wire anymore.) |
| CSM-OQ-3 | **Post-renounce recourse — RULED 2026-08-16 (autonomy ruling), no longer open.** The module's recourse is an **autonomous** kill-switch, not a standing admin: shape 1 (self-expiring launch fuse — `pause()` reverts after a deploy-immutable sunset) or shape 3 (staked/slashable guardian). A perpetual owner/guardian `pause()` is rejected. Cdp-side disable stays out of scope (Cdp is frozen at renounce by design); the theft/solvency invariants (§5) already bound a compromised module without any pause. |
| CSM-OQ-4 | **Pendle interface TO-VERIFY (keeper client only)** — exact post-expiry `redeemPY`/`redeemPyToToken` path and the SY→underlying exchange-rate accessor in the deployed Pendle V2 version; the par assertion is `received ≥ amount × SY-rate`, not `≥ amount`. |

## 9. What changed from the superseded design (quick diff)

```diff
  Mechanism
- keeper-triggered, whitelist-edge module holding Pendle logic
- morphTarget[A]=B single owner-registered edge per pair
- module IS the venue (PendleCollateralMorph.onMorph does the redeem)
+ USER-initiated flash-swap; owner/operator swaps ANY collateral A -> ANY allowed B
+ hook releases A to a USER-SUPPLIED receiver, callback, measure, re-value (>=)
+ protocol holds ZERO venue logic (all in the caller's receiver)
+ keeper survives ONLY as one blessed client for matured PTs (CSM-12)

  Cdp surface
- address collateralMorphModule + mapping morphTarget + 2 setters + onlyMorph
+ address collateralSwapModule + 1 set-once setter + onlySwapModule   (smaller)

  Invariants
  onlyEngine-style caller gate ............ kept  (onlySwapModule)
  measured-delta credit ................... kept  (CSM-3, tol now governed)
  post-swap solvency ...................... kept  (CSM-4)
- per-edge whitelist ...................... REMOVED (CSM-5 superseded)
- non-window incoming leg / outgoing lock . REMOVED (CSM-9 superseded, Ruling F)
+ registered/enabled incoming ............. added (CSM-9→CSM-13)
+ swap-INTO-window allowed w/ 3 checks ..... added (CSM-13; tranche-cap + solo-position)
+ both-leg oracle-safety, post-callback ... added (CSM-8)
+ explicit flash reentrancy posture ....... added (CSM-10)
+ per-asset debt attribution moves A->B ... added (CSM-11; CSM-2 amended)
```

## 10. ~~Recommendation delta on Ruling B (outgoing onboarding-window leg — CSM-9)~~ — REVERSED 2026-08-16 (Ruling F)

> **⊘ REVERSED 2026-08-16 (owner Ruling F).** This section previously **recommended** enforcing `requireWithdrawAllowed(fromDenom)` on the OUTGOING leg to stop an "onboarding-lock bypass." **That recommendation is withdrawn.** The premise — that the onboarding window is a **withdraw lock on borrower collateral** — no longer holds: the owner ruled the collateral withdraw-lock over-broad, and **`Cdp.withdraw` no longer calls `requireWithdrawAllowed`** (the lock now binds BACKING capital only — Transmuter tranches / Disco stake — never borrower position collateral; `Cdp.sol:1339-1342`, verified by `test_Withdraw_AllowedDuringOnboardingWindow`, `test/Cdp.t.sol:1023`). The whole bypass argument below **collapses**: a borrower can already withdraw a window asset directly, so a value-equal swap-out is strictly no worse — there is no lock left to escape. **Outgoing window-assets are freely swappable, exactly as they are freely withdrawable.** The onboarding containment that *remains* is the **borrow-side** tranche cap (`requireBorrowAllowed`, `Collateral.sol:405-421`), which is why swapping *into* a window asset is the case that now needs gating (CSM-13), not swapping out. The struck reasoning is kept below for the record.

~~Ruling B left the **outgoing** leg's onboarding-window treatment an open "symmetric question." **Recommend closing it by enforcing `requireWithdrawAllowed(fromDenom)` on the outgoing leg** (not just the incoming leg). Reason: the onboarding window is a **withdraw lock** (`Collateral.sol:391-399`), and a collateral swap is economically a withdraw of A followed by a deposit of B. If the outgoing leg is *not* gated, a user can deposit a fresh asset A (locked for 90 days under `ONBOARDING_WINDOW_DURATION`, `Collateral.sol:59`), immediately swap A→a-seasoned-withdrawable-B at fair value, and withdraw B — **bypassing the onboarding lock entirely**. Since the lock exists precisely to keep new collateral in discovery for the window, the swap must not become an escape hatch. The only case this forecloses is "swap out of an in-window asset into a seasoned one," which is exactly the de-risking-during-lock action the lock is designed to prevent, so foreclosing it is correct.~~ *(Superseded — the lock never bound borrower collateral post-2026-08-16; see the reversal note above.)*
