// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ICuratorRegistry} from "../interfaces/ICuratorRegistry.sol";
import {ICuratorCarryLedger} from "../interfaces/ICuratorCarryLedger.sol";
import {CuratorIncentiveStorage as S} from "./CuratorIncentiveStorage.sol";
import {DecimalNormalizer} from "../lib/DecimalNormalizer.sol";

interface ICuratorSupplyVaultState {
    function registry() external view returns (address);
    function asset() external view returns (address);
    function cdt() external view returns (address);
    function idleLedger() external view returns (uint256);
    function cdtBufferLedger() external view returns (uint256);
    function maxDeposit(address receiver) external view returns (uint256);
    function previewDeposit(uint256 assets) external view returns (uint256);
    function supplyQueueLength() external view returns (uint256);
    function supplyQueue(uint256 index) external view returns (address);
    function venueCap(address venue) external view returns (uint256);
    function drawTracker() external view returns (address);
    function bufferTargetWad() external view returns (uint256);
    function lastSettledAssets() external view returns (uint256);
    function grossAssetsForFacet() external view returns (uint256);
    function applyBufferRebalanceState(uint256 movedCdt, uint256 assetOut, uint256 deployed, uint256 newBaseline)
        external;
    function applyInitialCarryState(
        address user,
        uint256 pairedAssets,
        uint256 retainedCdt,
        uint256 shares,
        uint256 deployed
    ) external;
}

interface ICuratorBufferDrawTracker {
    function drawForVault(uint256 amount) external returns (uint256 out);
}

interface ICuratorSupplyTrackedAum {
    function trackedAum(address vault) external view returns (uint256);
}

/// @notice Gas-contained automatic carry ingress and measured venue supply.
///         It always runs by delegatecall from one CuratorVault, so all ledger
///         writes land in that vault's namespaced incentive storage.
contract CuratorSupplyFacet {
    using Math for uint256;
    using SafeERC20 for IERC20;

    uint256 private constant WAD = 1e18;
    uint256 internal constant SUPPLY_CHILD_GAS = 450_000;
    uint256 internal constant SUPPLY_OUTER_TAIL_GAS = 180_000;
    uint256 internal constant SUPPLY_MAX_ATTEMPTS = 3;
    uint256 internal constant SUPPLY_RESIDUAL_TOLERANCE = 0;
    address private immutable SELF = address(this);

    event InitialCarryRecognized(
        address indexed user, uint256 pairedAssets, uint256 retainedCdt, uint256 shares, uint256 deployed
    );
    event Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares);
    event CuratorLossQueued(uint256 loss, uint256 basis, uint256 total);

    error OnlyDelegateCall();
    error OnlyCuratorAllocator(address caller);
    error ZeroSharesMinted();
    error ZeroAddress();
    error ERC4626ExceededMaxDeposit(address receiver, uint256 assets, uint256 max);
    error HeldLedgerMismatch(uint256 held, uint256 tracked);
    error MissingVenue(address venue);

    modifier delegated() {
        if (address(this) == SELF) revert OnlyDelegateCall();
        _;
    }

    function measuredSupply(address venue, uint256 amount, address asset_, uint256 managedBasis)
        external
        delegated
        returns (uint256 supplied)
    {
        return _measuredSupply(venue, amount, asset_, managedBasis);
    }

    function allocatorRecognizeInitialCarry(address user, uint256 pairedAssets, uint256 retainedCdt)
        external
        delegated
        returns (uint256 shares)
    {
        ICuratorSupplyVaultState vault = ICuratorSupplyVaultState(address(this));
        address registry = vault.registry();
        if (msg.sender != ICuratorRegistry(registry).curatorAllocator()) revert OnlyCuratorAllocator(msg.sender);
        if (user == address(0)) revert ZeroAddress();

        S.Layout storage s = S.layout();
        uint8 pairedDecimals = s.pairedDecimals;
        uint256 canonical =
            DecimalNormalizer.toCanonical(pairedAssets, pairedDecimals, Math.Rounding.Floor) + retainedCdt;
        uint256 assets =
            DecimalNormalizer.fromCanonical(canonical, pairedDecimals, Math.Rounding.Floor);
        uint256 maxAssets = vault.maxDeposit(user);
        if (assets == 0 || assets > maxAssets) {
            revert ERC4626ExceededMaxDeposit(user, assets, maxAssets);
        }
        shares = vault.previewDeposit(assets);
        if (shares == 0) revert ZeroSharesMinted();

        uint256 priorDeferred = s.supplyDeferredIdle;
        uint256 idleBefore = vault.idleLedger();
        if (priorDeferred > idleBefore) priorDeferred = idleBefore;

        uint256 len = vault.supplyQueueLength();
        address[] memory venues = new address[](len);
        uint256[] memory caps = new uint256[](len);
        for (uint256 i; i < len; ++i) {
            address venue = vault.supplyQueue(i);
            venues[i] = venue;
            caps[i] = vault.venueCap(venue);
        }
        uint256 managedBasis = DecimalNormalizer.fromCanonical(
            ICuratorSupplyTrackedAum(registry).trackedAum(address(this)), pairedDecimals, Math.Rounding.Floor
        ) + assets;
        (uint256 deployed, uint256 remaining,) =
            _boundedSupply(venues, caps, priorDeferred + pairedAssets, vault.asset(), managedBasis);
        s.supplyDeferredIdle = remaining;
        vault.applyInitialCarryState(user, pairedAssets, retainedCdt, shares, deployed);
        emit Deposit(msg.sender, user, assets, shares);
        emit InitialCarryRecognized(user, pairedAssets, retainedCdt, shares, deployed);
    }

    function rebalanceBuffer() external delegated {
        ICuratorSupplyVaultState vault = ICuratorSupplyVaultState(address(this));
        uint8 pairedDecimals = S.layout().pairedDecimals;
        uint256 target = vault.grossAssetsForFacet().mulDiv(vault.bufferTargetWad(), WAD);
        uint256 bufferAssets =
            DecimalNormalizer.fromCanonical(vault.cdtBufferLedger(), pairedDecimals, Math.Rounding.Floor);
        if (bufferAssets <= target) return;
        uint256 excess = DecimalNormalizer.toCanonical(bufferAssets - target, pairedDecimals, Math.Rounding.Floor);
        if (excess == 0) return;

        address asset_ = vault.asset();
        address cdt_ = vault.cdt();
        uint256 movedCdt = excess;
        uint256 assetOut;
        uint256 newBaseline = vault.lastSettledAssets();
        if (asset_ == cdt_) {
            assetOut = excess;
        } else {
            IERC20(cdt_).forceApprove(vault.drawTracker(), excess);
            try ICuratorBufferDrawTracker(vault.drawTracker()).drawForVault(excess) returns (uint256 out) {
                assetOut = out;
            } catch {
                IERC20(cdt_).forceApprove(vault.drawTracker(), 0);
                return;
            }
            IERC20(cdt_).forceApprove(vault.drawTracker(), 0);
            movedCdt = DecimalNormalizer.toCanonical(assetOut, pairedDecimals, Math.Rounding.Floor);
            uint256 spentAssets =
                DecimalNormalizer.fromCanonical(movedCdt, pairedDecimals, Math.Rounding.Floor);
            if (assetOut >= spentAssets) newBaseline += assetOut - spentAssets;
            else newBaseline = spentAssets - assetOut < newBaseline ? newBaseline - (spentAssets - assetOut) : 0;
        }

        uint256 managedBasis = DecimalNormalizer.fromCanonical(
            ICuratorSupplyTrackedAum(vault.registry()).trackedAum(address(this)),
            pairedDecimals,
            Math.Rounding.Floor
        );
        uint256 deployed = _fullSupply(vault, assetOut, asset_, managedBasis);
        vault.applyBufferRebalanceState(movedCdt, assetOut, deployed, newBaseline);
    }

    function supplyToQueue(uint256 available, address asset_, uint256 managedBasis)
        external
        delegated
        returns (uint256 deployed)
    {
        deployed = _fullSupply(ICuratorSupplyVaultState(address(this)), available, asset_, managedBasis);
    }

    function checkHeldLedgers() external view delegated {
        ICuratorSupplyVaultState vault = ICuratorSupplyVaultState(address(this));
        address cdt_ = vault.cdt();
        address asset_ = vault.asset();
        uint256 cdtHeld = IERC20(cdt_).balanceOf(address(this));
        uint256 assetHeld = IERC20(asset_).balanceOf(address(this));
        uint256 idle = vault.idleLedger();
        uint256 buffer = vault.cdtBufferLedger();
        uint256 tracked = idle + S.layout().feeBufferLedger;
        if (asset_ == cdt_) {
            tracked += buffer;
            if (cdtHeld < tracked) revert HeldLedgerMismatch(cdtHeld, tracked);
        } else {
            if (cdtHeld < buffer) revert HeldLedgerMismatch(cdtHeld, buffer);
            if (assetHeld < tracked) revert HeldLedgerMismatch(assetHeld, tracked);
        }
    }

    function measuredSupplyWithinCap(
        address venue,
        uint256 remaining,
        uint256 cap,
        address asset_,
        uint256 managedBasis
    ) external delegated returns (uint256 supplied) {
        uint256 shares = IERC4626(venue).balanceOf(address(this));
        // Preserve CuratorVault's legacy best-effort path: a fresh venue with
        // no shares has zero current exposure without requiring the venue to
        // implement a non-reverting convertToAssets(0) quote.
        uint256 current = shares == 0 ? 0 : IERC4626(venue).convertToAssets(shares);
        if (current >= cap) return 0;
        uint256 headroom = cap - current;
        uint256 amount = remaining < headroom ? remaining : headroom;
        supplied = _measuredSupply(venue, amount, asset_, managedBasis);
    }

    function _measuredSupply(address venue, uint256 amount, address asset_, uint256 managedBasis)
        private
        returns (uint256 supplied)
    {
        IERC20 a = IERC20(asset_);
        uint256 preAssets = a.balanceOf(address(this));
        uint256 preShares = IERC4626(venue).balanceOf(address(this));
        a.forceApprove(venue, amount);
        IERC4626(venue).deposit(amount, address(this));
        a.forceApprove(venue, 0);
        uint256 postAssets = a.balanceOf(address(this));
        if (postAssets > preAssets) return 0;
        supplied = preAssets - postAssets;
        if (supplied != 0) {
            uint256 postShares = IERC4626(venue).balanceOf(address(this));
            uint256 minted = postShares > preShares ? postShares - preShares : 0;
            _recordSupply(venue, supplied, preShares, minted, managedBasis);
        }
    }

    function _boundedSupply(
        address[] memory venues,
        uint256[] memory caps,
        uint256 available,
        address asset_,
        uint256 managedBasis
    ) private returns (uint256 deployed, uint256 remaining, uint256 nextCursor) {
        uint256 len = venues.length;
        if (len == 0 || available == 0) return (0, available, 0);
        if (caps.length != len) revert MissingVenue(address(0));

        S.Layout storage s = S.layout();
        uint256 cursor = s.supplyChildCursor % len;
        remaining = available;
        uint256 attempts;
        while (
            attempts < SUPPLY_MAX_ATTEMPTS && remaining > SUPPLY_RESIDUAL_TOLERANCE
                && gasleft() > SUPPLY_CHILD_GAS + SUPPLY_OUTER_TAIL_GAS
        ) {
            address venue = venues[cursor];
            uint256 cap = caps[cursor];
            cursor = (cursor + 1) % len;
            ++attempts;
            if (cap == 0 || venue.code.length == 0) continue;

            (bool ok, bytes memory ret) = SELF.delegatecall{gas: SUPPLY_CHILD_GAS}(
                abi.encodeCall(CuratorSupplyFacet.measuredSupplyWithinCap, (venue, remaining, cap, asset_, managedBasis))
            );
            if (!ok || ret.length != 32) continue;
            uint256 supplied = abi.decode(ret, (uint256));
            if (supplied > remaining) revert MissingVenue(venue);
            deployed += supplied;
            remaining -= supplied;
        }
        nextCursor = remaining == 0 ? 0 : cursor;
        s.supplyChildCursor = nextCursor;
    }

    /// @dev Preserve the legacy buffer crank's full head-to-tail queue walk.
    ///      This is intentionally distinct from bounded automatic ingress.
    function _fullSupply(
        ICuratorSupplyVaultState vault,
        uint256 available,
        address asset_,
        uint256 managedBasis
    ) private returns (uint256 deployed) {
        uint256 remaining = available;
        uint256 len = vault.supplyQueueLength();
        for (uint256 i; i < len && remaining != 0; ++i) {
            address venue = vault.supplyQueue(i);
            uint256 cap = vault.venueCap(venue);
            if (cap == 0 || venue.code.length == 0) continue;
            (bool ok, bytes memory ret) = SELF.delegatecall(
                abi.encodeCall(CuratorSupplyFacet.measuredSupplyWithinCap, (venue, remaining, cap, asset_, managedBasis))
            );
            if (!ok || ret.length != 32) continue;
            uint256 supplied = abi.decode(ret, (uint256));
            if (supplied > remaining) revert MissingVenue(venue);
            deployed += supplied;
            remaining -= supplied;
        }
    }

    function _recordSupply(address venue, uint256 assets, uint256 sharesBefore, uint256 shares, uint256 managedBasis)
        private
    {
        S.Layout storage s = S.layout();
        if (shares == 0) {
            _queue(s, assets, managedBasis);
        } else {
            s.venuePrincipal[venue] += assets;
            s.totalVenuePrincipal += assets;
        }
        address ledger = s.carryLedger;
        if (ledger != address(0)) {
            ICuratorCarryLedger(ledger).recordVenueSupply(venue, assets, sharesBefore, shares, s.venuePrincipal[venue]);
        }
    }

    function _queue(S.Layout storage s, uint256 loss, uint256 basis) private {
        if (loss == 0) return;
        if (s.pendingLoss == 0) {
            s.pendingLossCurator = s.curatorConsented ? s.curator : address(0);
            s.pendingLossAffiliate = s.affiliateConsented ? s.affiliate : address(0);
        }
        if (s.lossSlashBasis == 0) {
            s.lossSlashBasis = basis == 0 ? loss : basis;
            ++s.bondLossNonce;
        }
        s.lossSlashCumulativeLoss += loss;
        s.pendingLoss += loss;
        uint256 ratio = loss.mulDiv(WAD, s.lossSlashBasis);
        s.pendingLossRatioWad += ratio;
        emit CuratorLossQueued(loss, s.lossSlashBasis, s.pendingLoss);
    }
}
