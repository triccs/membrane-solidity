// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title  Phase D cross-organ interfaces
/// @notice Canonical signatures for the cross-Phase-D calls. Each Phase D
///         contract implements the interface(s) it serves and casts to the
///         interface(s) it calls. Defining them here prevents
///         signature drift between contracts that are written in parallel.

// ---------------------------------------------------------------------
// CDP — bad-debt cascade router (BAD_DEBT_WATERFALL.md)
// ---------------------------------------------------------------------

/// @notice Called by Auction at auction termination per BAD_DEBT_WATERFALL §2.3.
///         Re-enters the cascade at step 3 (junior → senior → haircut claim)
///         with `shortfall = reservedCdt − cdt_fulfilled`.
interface ICdpAuctionShortfallHandler {
    function handleAuctionShortfall(bytes32 asset, uint256 shortfall) external;
}

/// @notice Called by LiquidationEngine when a liquidation has completed and
///         residual bad debt remains; CDP routes this through the 5-step
///         cascade (`_absorbBadDebt`).
interface ICdpBadDebtSink {
    function recordPendingBadDebt(bytes32 asset, uint256 amount) external;
}

// ---------------------------------------------------------------------
// LtvDisco — depositor-funded auction (BAD_DEBT_WATERFALL.md §2)
// ---------------------------------------------------------------------

/// @notice Called by CDP during the bad-debt cascade (step 2). Snapshots
///         `mbrn_under_asset_snapshot[asset]`, freezes per-asset withdrawals,
///         and queues `Auction.StartMBRNSale`. Returns the CDT-equivalent
///         amount Disco reserves at 1:1 parity.
interface ILtvDiscoQueueAuction {
    function queueAuction(bytes32 asset, uint256 residual) external returns (uint256 reservedCdt);
}

/// @notice Called by Auction when a `BuySuppliedMBRN` fill happens.
///         Disco transfers MBRN to `buyer` and applies the deposit slash
///         (`deposit_loss_index[asset] += M / mbrn_under_asset_snapshot`).
///         Hard-cap invariant enforced inside.
interface ILtvDiscoMbrnSink {
    function sendMBRNForSale(bytes32 asset, uint256 mbrn, address buyer) external;
}

/// @notice Disco's averaged-LTV view consumed by Collateral.currentMaxLTV.
interface IDiscoOracle {
    function queryAverageLTV(bytes32 asset) external view returns (uint256);
}

/// @notice Read consumed by `Cdp._refreshAdaptiveRate` (Parity C-1).
///         Mirrors the Rust `get_asset_total_deposits` lookup in
///         `rates.rs:222-265` and the post-slash `comparativeSupply`
///         view (`rates.rs:get_lender_tally`, AUTONOMOUS_COLLATERAL §6.3).
/// @dev    Returns the raw (pre-loss-index) MBRN total backing the asset
///         on Disco AND the Disco-averaged LTV (post-slash effective
///         ratio). `LtvDisco.sol` exposes these via `comparativeSupply`
///         and `queryAverageLTV`. Both methods are wrapped here so the
///         CDP adaptive-rate path can call into Disco without depending
///         on the concrete `LtvDisco` contract type (mock-friendly).
interface ILtvDiscoRateView {
    function comparativeSupply(bytes32 asset) external view returns (uint256);
    function queryAverageLTV(bytes32 asset) external view returns (uint256);
}

/// @notice Disco's excess-yield sink. RevenueDistributor routes the
///         disco-portion of every distribute call here unconditionally.
///         Lenders are not a separate destination in this port.
interface IDiscoExcessYield {
    function addExcessYield(bytes32 asset, uint256 amount) external;
}

// ---------------------------------------------------------------------
// Transmuter — tranche absorption + senior haircut refill
// (BAD_DEBT_WATERFALL.md §§3-5)
// ---------------------------------------------------------------------

/// @notice Called by CDP during the bad-debt cascade (step 3). Slashes
///         `tranche_states[(asset, junior=true)].total_staked` by
///         `min(amount, total_staked)`. `vault_token_supply` unchanged.
interface ITransmuterJuniorAbsorber {
    function absorbFromJunior(bytes32 asset, uint256 amount) external returns (uint256 absorbed);
}

/// @notice Called by CDP during the bad-debt cascade (step 4). Slashes
///         `tranche_states[(asset, junior=false)].total_staked` by
///         `min(amount, total_staked)`. If residual remains, records a
///         senior haircut claim (snapshot + new epoch).
interface ITransmuterSeniorAbsorber {
    function absorbFromSenior(bytes32 asset, uint256 amount)
        external
        returns (uint256 absorbed, uint256 residual);
}

/// @notice Called by RevenueDistributor in `distribute()` BEFORE crediting
///         the senior tranche normally. Drains up to `seniorPortion` into
///         the haircut claim (FIFO across stacked claims). Returns the
///         consumed amount; remainder distributes normally.
interface ITransmuterRefill {
    function refillSeniorClaim(bytes32 asset, uint256 seniorPortion) external returns (uint256 consumed);
}

/// @notice Per-asset tranche-staked view used by the CDP to autonomously
///         compute the onboarding-window borrow cap.
/// @dev    REMEDIATION (Phase O Stream 3.D — `setLentIntoTrancheValue` /
///         `setLentIntoTrancheView` deletion): previously the CDP let
///         an owner set `_lentIntoTrancheStore[asset]` manually. The
///         autonomous-control replacement reads the live `total_staked`
///         from the wired Transmuter (sum of junior + senior tranches
///         for `asset`). When the Transmuter is unset or the call
///         reverts the CDP falls back to zero (which preserves the
///         strict "cap == zero ⇒ no borrow during onboarding" behaviour).
interface ITransmuterTrancheView {
    /// @return staked Sum of `trancheStates[asset][junior=true].total_staked`
    ///         + `trancheStates[asset][junior=false].total_staked`.
    function trancheTotalStaked(bytes32 asset) external view returns (uint256 staked);
}

/// @notice Called by RevenueDistributor in `distribute()` to credit a
///         tranche with its share of an asset's epoch — `junior=true` for
///         the `juniorPortion`, `junior=false` for the residual
///         `seniorPortion - seniorConsumed` left after the haircut-refill
///         priority (BAD_DEBT_WATERFALL.md §5.2). Mirrors Rust
///         `Transmuter::AddRevenue` (`transmuter/src/contract.rs:199`) and
///         is implemented by `Transmuter.addRevenue`.
/// @dev    The Transmuter pulls CDT via `safeTransferFrom(msg.sender, ...)`
///         on the offered `amount`; the caller must hold or pre-approve.
///         When the Transmuter address is `address(0)` (Phase D not yet
///         wired), the caller MUST emit a `TodoTransmuterUnset` event and
///         leave the CDT inside its own balance.
///
///         `asset` MUST be a registered collateral denom — `addRevenue`
///         gates on `_requireValidCollateralAsset`. It is NOT the canonical
///         CDT denom; CDT is the *funds* token, the asset is the tranche key.
///
///         PORT HISTORY: replaces `ITransmuterJuniorCredit` /
///         `ITransmuterSeniorCredit`, whose 2-arg `creditJuniorRevenue` /
///         `creditSeniorRevenue` selectors no Transmuter ever implemented.
interface ITransmuterAddRevenue {
    function addRevenue(bytes32 asset, bool junior, uint256 amount) external;
}

/// @notice Read for Acquisition's rate-assurance (`_assertAcquisitionRateAssurance`).
///         Returns the Transmuter-side total acquisition deposit balance.
interface ITransmuterAcquisitionView {
    function acquisitionDepositTotal() external view returns (uint256);
}

/// @notice Legacy assignment hook — kept on the interface even if the port
///         routes through `absorbFromJunior` / `absorbFromSenior`.
///         LiquidationEngine may use this when it has a direct slash path.
interface ITransmuterAssignBadDebt {
    function assignBadDebt(bytes32 asset, uint256 amount) external;
}

// ---------------------------------------------------------------------
// Debt — bad-debt burn site (A-D-09 remediation)
// ---------------------------------------------------------------------

/// @notice Called by `Auction.fulfillBadDebt` to forward the applied CDT to
///         the canonical burn site (Debt). The Auction pre-approves
///         `amount` of CDT to itself (this is a `safeIncreaseAllowance`
///         then call pattern) and invokes this function on Debt — Debt
///         then `transferFrom`'s the CDT and burns it, decrementing
///         outstanding `cdt_minted` against the bad-debt repayment.
/// @dev    Auth: gated to `msg.sender == auctionContract` inside the impl.
///         Default `address(0)` (auction unset) reverts with `AuctionNotSet`.
///         BAD_DEBT_WATERFALL.md §2.3 — applied CDT MUST be destroyed
///         against the supply.
interface IDebtBurnAgainstBadDebt {
    function burnAgainstBadDebt(uint256 amount) external;
}

// ---------------------------------------------------------------------
// RevenueDistributor — automatic reserve drain (BAD_DEBT_WATERFALL §1)
// ---------------------------------------------------------------------

/// @notice Called by CDP during the bad-debt cascade (step 1). Burns up to
///         `min(amount, reserve_accumulation)` of CDT from the reserve pot
///         against `pending_bad_debt`. Replaces the Rust spec's manual
///         `WithdrawReserve` operator action.
interface IRevDistReserveAbsorber {
    function absorbFromReserve(uint256 amount) external returns (uint256 absorbed);

    /// @notice Drain+burn up to `amount` of `asset`'s pending epoch revenue
    ///         against bad debt (BAD_DEBT_WATERFALL.md revenue stops). CDP-only.
    function absorbFromPendingRevenue(bytes32 asset, uint256 amount) external returns (uint256 absorbed);

    /// @notice Undistributed epoch revenue for `asset` (auto-getter). The CDP
    ///         snapshots this once per cascade to size the per-tranche stops.
    function epochRevenueAccumulation(bytes32 asset) external view returns (uint256);

    /// @notice The four-way split ratios (auto-getter). Tuple order MUST mirror
    ///         `RevenueSplit`: disco / junior / senior / reserve.
    function revenueSplit()
        external
        view
        returns (uint256 disco_ratio, uint256 junior_ratio, uint256 senior_ratio, uint256 reserve_ratio);
}

/// @notice Records inbound CDT revenue against a per-asset epoch
///         accumulator. The CDT MUST already be transferred to
///         `RevenueDistributor`; this call only updates the accounting and
///         is gated to authorised producers (CDP + `revenueSources`
///         allowlist set by owner via `setRevenueSource`).
/// @dev    REMEDIATION (AUC-D-01): `Auction.swapForFee` calls this AFTER
///         transferring the pulled CDT proceeds to the RevenueDistributor.
///         RevenueDistributor then routes the four-way split (junior /
///         senior / disco / reserve) on the next `distribute()` epoch.
interface IRevDistRecordRevenue {
    function recordRevenue(bytes32 asset, uint256 amount) external;
}

// ---------------------------------------------------------------------
// LiqQueue + LiquidationEngine
// ---------------------------------------------------------------------

/// @notice Called by LiquidationEngine for premium-tier walk over the queue.
///         Returns `(amountSold, amountReceived)` — collateral consumed and
///         CDT received from buyers at the matched premium.
interface ILiqQueueLiquidate {
    function liquidate(bytes32 asset, uint256 maxAmount, uint256 sentAmount, address owner)
        external
        returns (uint256 amountSold, uint256 amountReceived);

    /// @notice Active (already-promoted) total bid supply for `asset`, in CDT
    ///         units. The engine reads this to size the collateral it seizes so
    ///         the queue never receives more collateral than the CDT it can
    ///         consume (Finding C3). Returns 0 for an unknown queue.
    function totalBidSupply(bytes32 asset) external view returns (uint256);
}

/// @notice Called by CDP — and ONLY by the CDP (change-control N12, owner
///         ruling 2026-09-17: a split-off contract inherits the original's
///         authorization). Single external entrypoint for the 9-step
///         liquidation reply chain. Internal callees are private.
interface ILiquidationEngine {
    /// @notice Run the liquidation chain for `(positionId, owner)`, routing the
    ///         caller fee to `caller` (Min-2: the CDP forwards the real
    ///         liquidator). Reverts unless `msg.sender` is the wired Cdp. The
    ///         2-arg form was deleted with the gate: it bound the fee to
    ///         `msg.sender`, which can now only be the CDP.
    function liquidate(uint256 positionId, address owner, address caller) external;
    /// @notice PORT-ONLY (SavedByDelay reachability, owner session 2026-08-14):
    ///         whether a delay timer is currently armed for (owner, position).
    ///         Lets the CDP forward a SOLVENT liquidate call so the engine can
    ///         clear the stale timer (SavedByDelay) instead of stranding it.
    function hasArmedTimer(address owner, uint256 positionId) external view returns (bool);
    /// @notice PORT-ONLY — SavedByDelay bookkeeping only: verify recovery
    ///         (currentLtv <= avgMaxLtv), clear the timer, emit the stat.
    ///         No accrual, no venue recall, no cascade.
    function clearRecoveredTimer(uint256 positionId, address owner) external;
    /// @notice Q94 (owner ruling 2026-11-19, board Q89 decision D1, option B):
    ///         the fills of the last completed liquidation in this
    ///         transaction, by SOURCE. `queueRepaid` is the CDT the liquidation
    ///         queue repaid. `wallRepaid` is the CDT the sell wall repaid.
    ///         `wallSoldValue` is the collateral the sell wall sold, valued at
    ///         the oracle price in the unit of `Cdp.positionCollateralValue`.
    ///         All zero when no cascade completed, or on a timer-only call.
    /// @dev    Read by `Cdp.liquidate` STEP 6 only when the call left a higher
    ///         LTV: a queue fill may do that, a sell-wall fill may not.
    function lastLiquidationFills()
        external
        view
        returns (uint256 queueRepaid, uint256 wallRepaid, uint256 wallSoldValue);
}

// ---------------------------------------------------------------------
// CDP — read views consumed by other organs
// ---------------------------------------------------------------------

/// @notice Acquisition (and others) may read the CDP's per-asset
///         outstanding borrowed total during rate-assurance computations.
interface ICdpView {
    function totalBorrowedAgainst(bytes32 asset) external view returns (uint256);
}

/// @notice Direct repayment entry on the CDP. Consumed by Transmuter's
///         `repayUserDebt` so a depositor can convert tranche stake into a
///         debt-decrement on their position without exiting first.
/// @dev    Mirrors Rust `CDP_ExecuteMsg::Repay` (transmuter/src/contract.rs:1192-1201).
///         The Solidity CDP pulls CDT via `safeTransferFrom(msg.sender, ...)`,
///         so the Transmuter MUST hold + approve the CDP for `amount` before
///         calling. The CDP refunds any over-payment to msg.sender (which is
///         the Transmuter) — `repayUserDebt` forwards any refund back to the
///         user via Tokenfactory.send.
interface ICdpRepay {
    function repay(uint256 positionId, address positionOwner, uint256 amount, bytes32 borrowAsset)
        external;
}

// ---------------------------------------------------------------------
// Cross-organ safety queries consumed by LtvDisco (parity remediation)
// ---------------------------------------------------------------------

/// @notice Read consumed by `LtvDisco.requestUnstake`. Mirrors the Rust
///         `EmissionsVotingQueryMsg::HasAnyVotes { user }` query at
///         `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:637-647`.
///         Returns true when the user has at least one active emissions-voting
///         weight committed — Disco must block the unstake to prevent
///         vote-weight inflation against actual stake.
interface IEmissionsVoting {
    function hasAnyVotes(address user) external view returns (bool);
}

/// @notice Read consumed by `LtvDisco.completeUnstake`. Mirrors the Rust
///         `LiquidationEngine::GetLastLiquidationTimestampForAsset { asset }`
///         query at `/Users/EBmic/membrane-core/contracts/ltv_disco/src/execute.rs:751-762`.
///         Returns the unix timestamp of the asset's most-recent liquidation
///         event (0 ⇒ never liquidated). Disco enforces an
///         `unstaking_period`-long lockout after each liquidation so that
///         bad-debt cascades have time to land on Disco's depositors.
interface ILiquidationEngineLastLiq {
    function getLastLiquidationTimestampForAsset(bytes32 asset) external view returns (uint256);
}

/// @notice Optional MBRN-yield routing back into LtvDisco's deposit pool.
///         Mirrors Rust `add_deposit_token_revenue` (execute.rs:1343-1407)
///         and is consumed by the Auction when it produces an MBRN surplus
///         (over-allocated MBRNSale partially fills then closes with
///         `cdtCovered`).
interface ILtvDiscoMbrnYield {
    function addDepositTokenRevenue(bytes32 asset, uint256 amount) external;
}

// ---------------------------------------------------------------------
// Collateral — Phase B, no Phase D additions; signatures preserved here
// for completeness so Phase D agents can cast.
// ---------------------------------------------------------------------

interface ICollateral {
    function requireWithdrawAllowed(bytes32 asset) external view;
    function requireBorrowAllowed(
        bytes32 asset,
        uint256 totalBorrowedSoFar,
        uint256 requestedAmount,
        uint256 lentIntoTranche
    ) external view;
    function currentMaxLTV(bytes32 asset) external view returns (uint256);
    function isAssetInOnboarding(bytes32 asset) external view returns (bool);
    /// @notice True iff `asset` is a registered collateral on this Collateral
    ///         contract. Consumed by Transmuter's `_requireValidCollateralAsset`
    ///         (audit P-20) to reject ghost-tranche deposits + revenue siphons
    ///         against unknown asset IDs. Mirrors Rust `validate_collateral_denoms`
    ///         (transmuter/src/contract.rs:1652-1673).
    function isValidCollateral(bytes32 asset) external view returns (bool);
}
