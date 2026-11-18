// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICuratorBondEscrow} from "./interfaces/ICuratorBondEscrow.sol";
import {CuratorPhiStorage} from "./lib/CuratorPhiStorage.sol";

interface IPhiPairedRevenueRouter {
    function recordPairedRevenue(uint256 amount) external;
}

/// @title CuratorPhiFacet
/// @notice Delegatecalled phi trip and declaration-lock state machine.
/// @dev PORT-ONLY. State always lands in CuratorRegistry's ERC-7201 namespace.
///      Direct calls fail so the Registry remains the sole auth and custody root.
contract CuratorPhiFacet {
    using SafeERC20 for IERC20;

    uint256 public constant PHI_LOCK_S = 12 hours;
    uint256 public constant PHI_RATE_BAND_WIDTH_WAD = 1e15;
    uint256 public constant MAX_PHI_RATE_BAND = 10_000;
    uint256 public constant DECLARED_RATE_NOTICE_S = 7 days;
    uint256 private constant APR_ALLOWANCE_DENOMINATOR = 1e18 * 365 days;
    bytes32 private constant PHI_INCIDENT_DOMAIN = keccak256("MEMBRANE_CURATOR_PHI_V1");
    address private immutable SELF = address(this);

    error DirectFacetCall();
    error PhiLockActive(uint64 eligibleAt);
    error InvalidPhiDebit(uint256 requested, uint256 debited);
    error ZeroPhiRepayment();
    error NoOutstandingPhi(address vault);
    error InexactPhiRepayment(uint256 expected, uint256 payerDebited, uint256 registryReceived);
    error InexactPhiRouting(uint256 expected, uint256 registryDebited);

    event PhiTripped(
        address indexed vault,
        bytes32 indexed incidentId,
        uint256 avoidanceRate,
        uint256 charge,
        uint256 paid,
        uint256 owedPhi,
        uint64 lockUntil
    );
    event PhiRepaid(address indexed vault, address indexed payer, uint256 paid, uint256 remaining);
    event PhiRankRatchet(address indexed vault, uint256 previousRate, uint256 nextRate, uint64 lockUntil);
    event PhiRankReturned(address indexed vault, uint256 previousRate, uint64 eligibleAt);
    event PhiStickyModeSet(address indexed vault, bool enabled);
    event RateIncreaseDeclared(address indexed vault, uint256 rateWad, uint64 validAt);

    modifier onlyDelegateCall() {
        if (address(this) == SELF) revert DirectFacetCall();
        _;
    }

    /// @notice Apply a primary CuratorVault declaration transition.
    /// @dev Increases are notice-only. A later increase replaces the pending
    ///      value and restarts the full notice; a value at or below the active
    ///      rate clears it. Paired vault decreases retain the phi lock.
    /// @return result Bit 0 requests an immediate active-rate change; bit 1
    ///         records whether an expired non-sticky phi rank was released.
    function applyDeclaration(address vault, uint256 currentRate, uint256 nextRate)
        external
        onlyDelegateCall
        returns (uint8 result)
    {
        CuratorPhiStorage.Layout storage state = CuratorPhiStorage.layout();
        if (_releaseExpired(state, vault)) result = 2;
        if (nextRate <= currentRate) {
            state.pendingDeclaredRate[vault] = 0;
            state.pendingDeclaredRateValidAt[vault] = 0;
        }
        if (nextRate == currentRate) return result;
        if (nextRate < currentRate) {
            uint64 eligibleAt = state.phiLockUntil[vault];
            if (block.timestamp < eligibleAt) revert PhiLockActive(eligibleAt);
            // A post-lock decrease is the explicit curator action that releases
            // a sticky override. The deadline itself remains as incident history.
            state.phiRankRate[vault] = 0;
            state.declarationVersion[vault] += 1;
            return result | 1;
        }

        uint64 validAt = uint64(block.timestamp + DECLARED_RATE_NOTICE_S);
        state.pendingDeclaredRate[vault] = nextRate;
        state.pendingDeclaredRateValidAt[vault] = validAt;
        emit RateIncreaseDeclared(vault, nextRate, validAt);
        return result;
    }

    /// @notice Exact, saturating preview for a declaration notice that may
    ///         divide one allowance interval at `validAt`.
    /// @dev Pure helper lives in the immutable facet to keep the Registry below
    ///      its deployment-size ceiling. The Registry supplies authenticated
    ///      storage values and remains the sole state-transition authority.
    function previewAprAllowance(
        uint256 allowance,
        uint256 remainder,
        uint256 activeRate,
        uint256 pendingRate,
        uint256 aum,
        uint64 last,
        uint64 validAt,
        uint64 now64
    ) external pure returns (uint256, uint256) {
        if (allowance == type(uint256).max) return (allowance, 0);
        if (last == 0 || now64 == last || aum == 0) return (allowance, remainder);
        if (validAt != 0 && last < validAt && now64 >= validAt) {
            (allowance, remainder) =
                _accrueAprSegment(allowance, remainder, activeRate, aum, uint256(validAt - last));
            if (allowance == type(uint256).max) return (allowance, 0);
            return _accrueAprSegment(allowance, remainder, pendingRate, aum, uint256(now64 - validAt));
        }
        uint256 rate = validAt != 0 && now64 >= validAt ? pendingRate : activeRate;
        return _accrueAprSegment(allowance, remainder, rate, aum, uint256(now64 - last));
    }

    /// @notice Apply the owner-confirmed lazy P=1 expiry at an eligible
    ///         redemption, yield, or rate checkpoint.
    /// @return released Whether the Registry must reindex the vault's rank.
    function checkpoint(address vault) external onlyDelegateCall returns (bool released) {
        released = _releaseExpired(CuratorPhiStorage.layout(), vault);
    }

    /// @notice Select or clear the curator-controlled sticky opt-out.
    /// @dev The Registry authenticates the active curator before delegatecall.
    ///      Disabling sticky mode is itself an eligible checkpoint.
    function setStickyMode(address vault, bool enabled) external onlyDelegateCall returns (bool released) {
        CuratorPhiStorage.Layout storage state = CuratorPhiStorage.layout();
        if (state.stickyPhiRank[vault] != enabled) {
            state.stickyPhiRank[vault] = enabled;
            emit PhiStickyModeSet(vault, enabled);
        }
        if (!enabled) released = _releaseExpired(state, vault);
    }

    /// @notice Charge and latch one actually under-served positive assignment
    ///         while the vault was below avoidance. No charge is taken while
    ///         an earlier one is unpaid (`owedPhi > 0`).
    /// @dev The Registry authenticates the RedemptionEngine, which invokes this
    ///      only after observing actual service below the positive assignment.
    ///      Ordinary bond insufficiency is represented by `owedPhi`; malformed
    ///      escrow/token/revenue infrastructure reverts the whole redemption.
    function trip(
        address vault,
        uint256 currentRate,
        uint256 avoidanceRate,
        uint256 declarationFloor,
        uint256 currentAum,
        address escrow,
        address revenueDistributor
    ) external onlyDelegateCall returns (bool tripped, uint256 paid, uint256 charge) {
        CuratorPhiStorage.Layout storage state = CuratorPhiStorage.layout();
        uint64 lockUntil = state.phiLockUntil[vault];
        if (block.timestamp < lockUntil) {
            uint256 previousRank = state.phiRankRate[vault];
            if (_rateBand(avoidanceRate) <= _rateBand(previousRank)) return (false, 0, 0);

            // H=2-fixed: a strictly higher 0.1%-rounded band updates risk and
            // obligation immediately, but the original incident owns the only
            // charge and its original deadline.
            state.phiRankRate[vault] = avoidanceRate;
            _reconcileForcedDeclaration(state, vault, declarationFloor);
            emit PhiRankRatchet(vault, previousRank, avoidanceRate, lockUntil);
            return (true, 0, 0);
        }

        if (avoidanceRate <= currentRate) return (false, 0, 0);

        uint256 incidentNonce = state.incidentNonce[vault];
        state.incidentNonce[vault] = incidentNonce + 1;
        bytes32 incidentId = keccak256(
            abi.encode(PHI_INCIDENT_DOMAIN, vault, state.declarationVersion[vault], incidentNonce, avoidanceRate)
        );
        ICuratorBondEscrow bondEscrow = ICuratorBondEscrow(escrow);
        // One open incident at a time (owner, 2026-11-13 and 2026-11-15: cap
        // the unpaid failed-recall charge; "do not charge a curator for
        // something it cannot learn to avoid"). While an earlier charge is
        // unpaid, a new failure brings NO new charge, so the most a vault can
        // owe is one bond. The rank, the forced declaration and the 12-hour
        // lock below still apply: rank is information and costs nothing.
        // `repay` clears `owedPhi`, and the next failure charges again.
        if (state.owedPhi[vault] == 0) charge = bondEscrow.requiredBondForAum(currentAum);

        if (charge != 0) {
            IERC20 paired = bondEscrow.pairedAsset();
            uint256 registryBefore = paired.balanceOf(address(this));
            paid = bondEscrow.debitPhi(incidentId, charge, address(this));
            if (paid > charge) revert InvalidPhiDebit(charge, paid);
            if (paid != 0) {
                paired.forceApprove(revenueDistributor, paid);
                IPhiPairedRevenueRouter(revenueDistributor).recordPairedRevenue(paid);
                if (paired.allowance(address(this), revenueDistributor) != 0) {
                    paired.forceApprove(revenueDistributor, 0);
                }
                uint256 registryAfter = paired.balanceOf(address(this));
                uint256 registryDebited = registryBefore >= registryAfter ? registryBefore - registryAfter : 0;
                if (registryAfter != registryBefore) revert InexactPhiRouting(paid, registryDebited);
            }
        }

        state.owedPhi[vault] += charge - paid;
        state.phiRankRate[vault] = avoidanceRate;
        _reconcileForcedDeclaration(state, vault, declarationFloor);
        lockUntil = uint64(block.timestamp + PHI_LOCK_S);
        state.phiLockUntil[vault] = lockUntil;
        emit PhiTripped(vault, incidentId, avoidanceRate, charge, paid, state.owedPhi[vault], lockUntil);
        return (true, paid, charge);
    }

    /// @notice Settle a vault's outstanding phi liability in its paired asset.
    /// @dev The Registry authenticates the listed primary vault and canonical
    ///      escrow before delegatecalling. Repayment pulls directly from the
    ///      permissionless payer and never enters either escrow pool.
    function repay(address vault, uint256 requested, address escrow, address revenueDistributor)
        external
        onlyDelegateCall
        returns (uint256 paid, uint256 remaining)
    {
        if (requested == 0) revert ZeroPhiRepayment();

        CuratorPhiStorage.Layout storage state = CuratorPhiStorage.layout();
        uint256 owed = state.owedPhi[vault];
        if (owed == 0) revert NoOutstandingPhi(vault);
        paid = requested < owed ? requested : owed;
        remaining = owed - paid;

        // Effects precede interaction. Any failed/inexact token pull or route
        // reverts the delegatecall and restores the namespaced liability.
        state.owedPhi[vault] = remaining;
        IERC20 paired = ICuratorBondEscrow(escrow).pairedAsset();
        uint256 payerBefore = paired.balanceOf(msg.sender);
        uint256 registryBefore = paired.balanceOf(address(this));
        paired.safeTransferFrom(msg.sender, address(this), paid);
        uint256 payerAfter = paired.balanceOf(msg.sender);
        uint256 registryReceivedBalance = paired.balanceOf(address(this));
        uint256 payerDebited = payerBefore >= payerAfter ? payerBefore - payerAfter : 0;
        uint256 registryReceived =
            registryReceivedBalance >= registryBefore ? registryReceivedBalance - registryBefore : 0;
        if (payerDebited != paid || registryReceived != paid) {
            revert InexactPhiRepayment(paid, payerDebited, registryReceived);
        }

        paired.forceApprove(revenueDistributor, paid);
        IPhiPairedRevenueRouter(revenueDistributor).recordPairedRevenue(paid);
        if (paired.allowance(address(this), revenueDistributor) != 0) {
            paired.forceApprove(revenueDistributor, 0);
        }
        uint256 registryAfter = paired.balanceOf(address(this));
        uint256 registryDebited = registryReceivedBalance >= registryAfter ? registryReceivedBalance - registryAfter : 0;
        if (registryAfter != registryBefore) revert InexactPhiRouting(paid, registryDebited);

        emit PhiRepaid(vault, msg.sender, paid, remaining);
    }

    function _releaseExpired(CuratorPhiStorage.Layout storage state, address vault) private returns (bool released) {
        uint256 previousRate = state.phiRankRate[vault];
        if (previousRate == 0 || state.stickyPhiRank[vault] || block.timestamp < state.phiLockUntil[vault]) {
            return false;
        }

        state.phiRankRate[vault] = 0;
        emit PhiRankReturned(vault, previousRate, state.phiLockUntil[vault]);
        return true;
    }

    /// @dev An immediate phi floor subsumes any pending raise at or below it;
    ///      a higher independent raise keeps its original user-notice deadline.
    function _reconcileForcedDeclaration(
        CuratorPhiStorage.Layout storage state,
        address vault,
        uint256 forcedRate
    ) private {
        if (state.pendingDeclaredRateValidAt[vault] != 0 && state.pendingDeclaredRate[vault] <= forcedRate) {
            state.pendingDeclaredRate[vault] = 0;
            state.pendingDeclaredRateValidAt[vault] = 0;
        }
    }

    function _accrueAprSegment(
        uint256 allowance,
        uint256 remainder,
        uint256 rate,
        uint256 aum,
        uint256 dt
    ) private pure returns (uint256, uint256) {
        if (rate == 0 || aum == 0 || dt == 0) return (allowance, remainder);

        uint256 high;
        assembly ("memory-safe") {
            let mm := mulmod(rate, aum, not(0))
            let low := mul(rate, aum)
            high := sub(sub(mm, low), lt(mm, low))
        }
        if (high >= APR_ALLOWANCE_DENOMINATOR) return (type(uint256).max, 0);

        uint256 q = Math.mulDiv(rate, aum, APR_ALLOWANCE_DENOMINATOR);
        uint256 r = mulmod(rate, aum, APR_ALLOWANCE_DENOMINATOR);
        if (q != 0 && dt > (type(uint256).max - allowance) / q) return (type(uint256).max, 0);

        uint256 remainderTotal = r * dt + remainder;
        uint256 integerAdd = q * dt;
        uint256 fractionalAdd = remainderTotal / APR_ALLOWANCE_DENOMINATOR;
        uint256 room = type(uint256).max - allowance;
        if (integerAdd > room || fractionalAdd > room - integerAdd) return (type(uint256).max, 0);
        return (allowance + integerAdd + fractionalAdd, remainderTotal % APR_ALLOWANCE_DENOMINATOR);
    }

    function _rateBand(uint256 rateWad) private pure returns (uint256 band) {
        band = rateWad / PHI_RATE_BAND_WIDTH_WAD;
        if (band > MAX_PHI_RATE_BAND) band = MAX_PHI_RATE_BAND;
    }
}
