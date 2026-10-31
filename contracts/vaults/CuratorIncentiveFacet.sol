// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ICuratorRegistry} from "../interfaces/ICuratorRegistry.sol";
import {ITransmuteSwap} from "../interfaces/ITransmuteSwap.sol";
import {ICuratorCarryLedger} from "../interfaces/ICuratorCarryLedger.sol";
import {IPointsAwardable, PointsSystem} from "../PointsSystem.sol";
import {MembraneConstants} from "../lib/Constants.sol";
import {DecimalNormalizer} from "../lib/DecimalNormalizer.sol";
import {CuratorIncentiveStorage as S} from "./CuratorIncentiveStorage.sol";
import {CuratorRedemptionFacet} from "./CuratorRedemptionFacet.sol";
import {CuratorSupplyFacet} from "./CuratorSupplyFacet.sol";

interface ICuratorIncentiveVaultView {
    function asset() external view returns (address);
    function balanceOf(address) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function convertToAssets(uint256) external view returns (uint256);
}

interface ICuratorIncentiveRegistryView {
    function incentivesEnabled(address vault) external view returns (bool);
}

interface ICuratorAffiliatePoints {
    function awardCuratorAffiliateFee(address affiliate, address curator, uint256 dollarValue, uint256 skinRatioWad)
        external;
}

interface ICuratorExactLossRegistry {
    function bondOf(address vault) external view returns (uint256);
    function slashAmountOnLoss(address vault, uint256 amount, uint256 lossRatioWad) external returns (uint256 slashed);
}

interface ICuratorPairedBondRegistry {
    function pairedBondOf(address vault) external view returns (uint256);
    function debitPairedBondForLoss(address vault, bytes32 incidentId, uint256 amount, uint256 lossRatioWad)
        external
        returns (uint256 debited);
}

interface ICdpCuratorCoveragePoke {
    function venueCoverageClaimedBy(address owner_, address venue) external view returns (uint256);
    function accrue(address positionOwner, uint256[] calldata positionIds) external;
}

interface ITransmuterLiquidityView {
    function seniorRefillEscrow() external view returns (uint256);
    function cumulativePairedDeposited() external view returns (uint256);
    function cumulativePairedSwappedIn() external view returns (uint256);
}

interface IDeploymentVaultProvenance {
    function isFactoryVault(address vault) external view returns (bool);
}

interface ICuratorVenueCapView {
    function venueCap(address venue) external view returns (uint256);
}

contract CuratorIncentiveFacet {
    using Math for uint256;
    using SafeERC20 for IERC20;
    uint256 private constant WAD = 1e18;
    uint256 private constant EPOCH = 30 days;
    uint256 private constant K = 3;
    uint256 private constant MAX_FEE_LOTS_PER_STEP = 4;
    uint256 private constant EXT_VIEW_GAS = 40_000;
    uint256 private constant ACCRUE_POKE_GAS = 800_000;
    address private immutable SELF = address(this);
    CuratorRedemptionFacet public immutable redemptionFacet;
    CuratorSupplyFacet public immutable supplyFacet;

    constructor() {
        redemptionFacet = new CuratorRedemptionFacet();
        supplyFacet = new CuratorSupplyFacet();
    }

    event CuratorAffiliateSet(address indexed affiliate, uint256 shareWad);
    event CuratorAffiliateProposed(address indexed affiliate, uint256 shareWad);
    event CuratorProposed(address indexed curator);
    event CuratorFeeBuffered(uint256 indexed epoch, uint256 amount, uint256 bufferTotal);
    event CuratorFeeDeclared(uint256 feeWad, uint64 validAt);
    event CuratorFeeSet(uint256 feeWad);
    event CuratorFeeSettled(address indexed curator, uint256 amount);
    event CuratorAffiliateFeeSettled(address indexed affiliate, uint256 amount);
    event RealizedLoss(uint256 loss, uint256 ratio, uint256 absorbed);
    event CuratorLossQueued(uint256 loss, uint256 basis, uint256 total);
    event CuratorLossSlashSucceeded(uint256 loss, uint256 ratio);
    event BufferedFeesWithdrawn(
        address indexed curator, address indexed affiliate, uint256 amount, uint256 throughEpoch
    );
    event UnfundedCuratorFeeCancelled(uint256 amount, uint256 remainingOwed);

    error OnlyDelegateCall();
    error BufferOutstanding();
    error PendingLoss();
    error FeeTooHigh();
    error CuratorFeeTooHigh();
    error NotPendingCurator();
    error NotPendingAffiliate();
    error InvalidAffiliate();
    error NotActiveCurator();
    error NotActiveAffiliate();
    error ActiveVenuePrincipal();
    error UnretiredVenuePosition(address venue);
    error MissingVenue(address venue);
    error UntrustedDeploymentVault(address venue);
    error KeeperReserveUnbound();
    error KeeperReserveBindingMismatch();
    error KeeperReserveNoActiveCurator();
    error KeeperReserveNotTenureOwner(uint256 tenureId, address caller);
    error KeeperReserveInexactFunding(uint256 expected, uint256 debited, uint256 received);
    error KeeperReserveInsufficientBacking(uint256 held, uint256 booked);
    error KeeperReserveReplay(bytes32 operationId);

    modifier delegated() {
        _requireDelegateCall();
        _;
    }

    function _requireDelegateCall() private view {
        if (address(this) == SELF) revert OnlyDelegateCall();
    }

    function initialize(address deploymentVaultFactory) external delegated {
        S.Layout storage s = S.layout();
        s.epochZero = uint64(block.timestamp);
        s.deploymentVaultFactory = deploymentVaultFactory;
    }

    // The reserve's guarded custody path lives in CuratorSupplyFacet. This
    // facet forwards the original selectors through the existing nested
    // delegatecall path, preserving msg.sender and CuratorVault storage.
    function contributeKeeperReserve(uint256) external delegated returns (bytes32 operationId) {
        operationId = abi.decode(_delegateSupply(msg.data), (bytes32));
    }

    function configureKeeperReserve(bool, uint256) external delegated {
        _delegateSupply(msg.data);
    }

    function requestKeeperReserveWithdrawal(uint256, uint256) external delegated {
        _delegateSupply(msg.data);
    }

    function executeKeeperReserveWithdrawal(uint256, uint256) external delegated returns (bytes32 operationId) {
        operationId = abi.decode(_delegateSupply(msg.data), (bytes32));
    }

    /// @notice Require provenance from the exact immutable factory lineage
    ///         pinned when the parent CuratorVault was constructed.
    function requireDeploymentVault(address venue, uint256 newCap) external view delegated {
        if (newCap == 0 || ICuratorVenueCapView(address(this)).venueCap(venue) != 0) return;
        address factory = S.layout().deploymentVaultFactory;
        try IDeploymentVaultProvenance(factory).isFactoryVault(venue) returns (bool admitted) {
            if (!admitted) revert UntrustedDeploymentVault(venue);
        } catch {
            revert UntrustedDeploymentVault(venue);
        }
    }

    function pokeCoverage(address cdp, address owner_) external delegated {
        if (cdp == address(0) || cdp.code.length == 0) return;
        uint256 positionId;
        try ICdpCuratorCoveragePoke(cdp).venueCoverageClaimedBy{gas: EXT_VIEW_GAS}(owner_, address(this)) returns (
            uint256 id
        ) {
            positionId = id;
        } catch {
            return;
        }
        if (positionId == 0) return;
        uint256[] memory ids = new uint256[](1);
        ids[0] = positionId;
        try ICdpCuratorCoveragePoke(cdp).accrue{gas: ACCRUE_POKE_GAS}(owner_, ids) {} catch {}
    }

    function setCurator(address next) external delegated returns (bool applied) {
        if (next != address(0) && next != msg.sender) {
            S.layout().pendingCurator = next;
            emit CuratorProposed(next);
            return false;
        }
        _setCurator(S.layout(), next);
        return true;
    }

    function acceptCurator() external delegated returns (address next) {
        S.Layout storage s = S.layout();
        next = s.pendingCurator;
        if (next == address(0) || msg.sender != next) revert NotPendingCurator();
        s.pendingCurator = address(0);
        s.pendingAffiliate = address(0);
        s.pendingAffiliateShareWad = 0;
        _setCurator(s, next);
    }

    function _setCurator(S.Layout storage s, address next) private {
        _migrateLegacyFees(s);
        _recordCarryCurator(s, next);
        if (next != s.curator) s.curatorFeeRemainderWad = 0;
        s.pendingCurator = address(0);
        s.pendingAffiliate = address(0);
        s.pendingAffiliateShareWad = 0;
        s.curator = next;
        s.curatorConsented = next != address(0);
        s.affiliate = address(0);
        s.affiliateConsented = false;
        s.affiliateShareWad = 0;
        s.curatorTwShares = 0;
        s.skinLastTs = uint64(block.timestamp);
        emit CuratorAffiliateSet(address(0), 0);
    }

    function renounceCurator() external delegated {
        S.Layout storage s = S.layout();
        if (msg.sender == address(0) || msg.sender != s.curator || !s.curatorConsented) revert NotActiveCurator();
        _migrateLegacyFees(s);
        _recordCarryCurator(s, address(0));
        s.curatorConsented = false;
        s.curatorFeeRemainderWad = 0;
        s.pendingCurator = address(0);
        s.pendingAffiliate = address(0);
        s.pendingAffiliateShareWad = 0;
        // Existing fee lots and an already-queued loss retain their historical
        // beneficiaries. Revocation only stops future fees and later incidents.
        s.affiliateConsented = false;
        s.affiliateShareWad = 0;
    }

    function setCuratorAffiliate(address next, uint256 share) external delegated {
        if (next == address(0) || share == 0) {
            S.Layout storage s = S.layout();
            s.pendingAffiliate = address(0);
            s.pendingAffiliateShareWad = 0;
            _setAffiliate(s, address(0), 0);
            return;
        }
        if (share > WAD) revert FeeTooHigh();
        if (next == address(0) || next == S.layout().curator) revert InvalidAffiliate();
        S.layout().pendingAffiliate = next;
        S.layout().pendingAffiliateShareWad = share;
        emit CuratorAffiliateProposed(next, share);
    }

    function acceptCuratorAffiliate() external delegated returns (address next, uint256 share) {
        S.Layout storage s = S.layout();
        next = s.pendingAffiliate;
        share = s.pendingAffiliateShareWad;
        if (next == address(0) || msg.sender != next) revert NotPendingAffiliate();
        s.pendingAffiliate = address(0);
        s.pendingAffiliateShareWad = 0;
        _setAffiliate(s, next, share);
    }

    function renounceCuratorAffiliate() external delegated {
        S.Layout storage s = S.layout();
        if (msg.sender == address(0) || msg.sender != s.affiliate || !s.affiliateConsented) {
            revert NotActiveAffiliate();
        }
        _migrateLegacyFees(s);
        s.affiliateConsented = false;
        s.affiliateShareWad = 0;
        s.pendingAffiliate = address(0);
        s.pendingAffiliateShareWad = 0;
    }

    function _setAffiliate(S.Layout storage s, address next, uint256 share) private {
        if (share > WAD) revert FeeTooHigh();
        if (next != address(0) && next == s.curator) revert InvalidAffiliate();
        _migrateLegacyFees(s);
        s.affiliate = next;
        s.affiliateConsented = next != address(0);
        s.affiliateShareWad = share;
        emit CuratorAffiliateSet(next, share);
    }

    function checkpointShares(address from, address to, uint256 value) external delegated {
        if (value == 0) return;
        S.Layout storage s = S.layout();
        address account = from == address(0) ? to : from;
        ICuratorIncentiveVaultView vaultView = ICuratorIncentiveVaultView(address(this));
        uint256 held = vaultView.balanceOf(account);
        uint256 heldAfter = from == address(0) ? held + value : held - value;
        if (account == s.curator) {
            _age(s, held);
            if (heldAfter < s.curatorTwShares) s.curatorTwShares = heldAfter;
        }
        address ledger = s.carryLedger;
        if (ledger != address(0)) {
            uint256 supply = vaultView.totalSupply();
            uint256 supplyAfter = from == address(0) ? supply + value : supply - value;
            ICuratorCarryLedger(ledger).recordShareChange(account, held, heldAfter, supply, supplyAfter);
        }
    }

    function declareCuratorFee(uint256 feeWad) external delegated {
        if (feeWad > WAD) revert CuratorFeeTooHigh();
        S.Layout storage s = S.layout();
        if (feeWad <= s.curatorFeeWad) {
            s.curatorFeeWad = feeWad;
            s.pendingCuratorFeeValue = 0;
            s.pendingCuratorFeeValidAt = 0;
            emit CuratorFeeSet(feeWad);
        } else {
            uint64 validAt = uint64(block.timestamp + 7 days);
            s.pendingCuratorFeeValue = uint192(feeWad);
            s.pendingCuratorFeeValidAt = validAt;
            emit CuratorFeeDeclared(feeWad, validAt);
        }
    }

    function applyCuratorFee() external delegated {
        S.Layout storage s = S.layout();
        uint64 validAt = s.pendingCuratorFeeValidAt;
        if (validAt != 0 && block.timestamp >= validAt) {
            uint256 feeWad = uint256(s.pendingCuratorFeeValue);
            s.curatorFeeWad = feeWad;
            s.pendingCuratorFeeValue = 0;
            s.pendingCuratorFeeValidAt = 0;
            emit CuratorFeeSet(feeWad);
        }
    }

    /// @dev Payment delivery only. The vault supplies its canonical immutable bindings and owns
    ///      the settlement reentrancy guard and all recognition/idle/arrears accounting.
    ///      Delegate execution preserves vault custody and the authenticated registry caller.
    function deliverProtocolPayment(
        uint256 actual,
        address assetToken,
        address cdtToken,
        address registry,
        address drawTracker,
        address revenueDistributor
    ) external delegated returns (uint256 settledNative, uint256 paidCdt) {
        IERC20 cdt = IERC20(cdtToken);
        if (assetToken == cdtToken) {
            settledNative = actual;
            cdt.safeTransfer(revenueDistributor, actual);
            ICuratorRegistry(registry).recordPayment(address(this), actual);
            paidCdt = actual;
        } else {
            IERC20 a = IERC20(assetToken);
            uint256 assetBefore = a.balanceOf(address(this));
            a.forceApprove(drawTracker, actual);
            (uint256 cdtReceived,) = ITransmuteSwap(drawTracker).transmute(false, actual, address(this));
            a.forceApprove(drawTracker, 0);
            settledNative = assetBefore - a.balanceOf(address(this));
            cdt.safeTransfer(revenueDistributor, cdtReceived);
            ICuratorRegistry(registry).recordPayment(address(this), cdtReceived);
            paidCdt = cdtReceived;
        }
    }

    function settleFees(uint256 actual, uint256 ta, uint256 gain, address registry, uint8 decimals_)
        external
        delegated
        returns (uint256 buffered)
    {
        S.Layout storage s = S.layout();
        uint256 recognized = _recognizeFees(s, actual, ta, gain, registry, decimals_);
        buffered = _fundFees(s, recognized, MAX_FEE_LOTS_PER_STEP);
    }

    function recognizeGainFees(uint256 gain, uint256 protocolPay, uint256 ta, address registry)
        external
        delegated
        returns (uint256 recognized)
    {
        if (ICuratorRegistry(registry).owedPhi(address(this)) != 0) return 0;
        S.Layout storage s = S.layout();
        uint256 amount;
        if (s.curator != address(0) && s.curatorConsented && s.curatorFeeWad != 0) {
            amount = gain.mulDiv(s.curatorFeeWad, WAD);
            uint256 maximum = gain - protocolPay;
            if (amount < maximum) {
                uint256 remainder = mulmod(gain, s.curatorFeeWad, WAD) + s.curatorFeeRemainderWad;
                if (remainder >= WAD) {
                    ++amount;
                    remainder -= WAD;
                }
                s.curatorFeeRemainderWad = remainder;
            } else {
                amount = maximum;
            }
        }
        // Use the vault's deployment-latched identity. ERC-20 metadata is not
        // an accounting oracle and a later mutable-decimals response must not
        // change points weighting or make fee settlement revert.
        recognized = _recognizeFees(s, amount, ta, gain, registry, s.pairedDecimals);
    }

    function fundFees(uint256 amount) external delegated returns (uint256 funded) {
        S.Layout storage s = S.layout();
        funded = _fundFees(s, amount, MAX_FEE_LOTS_PER_STEP);
    }

    function releaseMatured() external delegated returns (uint256 paid) {
        paid = _claimMatured(S.layout(), msg.sender, MAX_FEE_LOTS_PER_STEP);
    }

    function withdrawBufferedFees(uint256) external delegated returns (uint256 paid) {
        paid = _claimMatured(S.layout(), msg.sender, MAX_FEE_LOTS_PER_STEP);
    }

    function measuredSupply(address venue, uint256 amount, address asset_, uint256 managedBasis)
        external
        delegated
        returns (uint256 supplied)
    {
        supplied = abi.decode(_delegateSupply(msg.data), (uint256));
    }

    function allocatorRecognizeInitialCarry(address, uint256, uint256)
        external
        delegated
        returns (uint256 shares)
    {
        shares = abi.decode(_delegateSupply(msg.data), (uint256));
    }

    function checkHeldLedgers() external delegated {
        _delegateSupply(msg.data);
    }

    function _delegateSupply(bytes memory data) private returns (bytes memory out) {
        bool ok;
        (ok, out) = address(supplyFacet).delegatecall(data);
        if (!ok) {
            assembly ("memory-safe") { revert(add(out, 32), mload(out)) }
        }
    }

    function measuredWithdraw(address venue, uint256 amount, address asset_, uint256 managedBasis, bool deferJournal)
        external
        delegated
        returns (uint256 got, uint256 beforeShares, uint256 burned)
    {
        bytes memory ret = _forwardRedemption(
            abi.encodeCall(CuratorRedemptionFacet.measuredWithdraw, (venue, amount, asset_, managedBasis, deferJournal))
        );
        return abi.decode(ret, (uint256, uint256, uint256));
    }

    function measuredRedeemWorthless(address venue, address asset_, uint256 managedBasis, bool deferJournal)
        external
        delegated
        returns (uint256 got, uint256 beforeShares, uint256 burned)
    {
        bytes memory ret = _forwardRedemption(
            abi.encodeCall(CuratorRedemptionFacet.measuredRedeemWorthless, (venue, asset_, managedBasis, deferJournal))
        );
        return abi.decode(ret, (uint256, uint256, uint256));
    }

    /// @notice Redemption-only bounded child-venue drain. Runs by delegatecall
    ///         in the CuratorVault's custody context. A nested delegatecall per
    ///         venue keeps each measured withdraw atomic, allowing the outer
    ///         frame to persist that exact venue's retry deadline after failure.
    function drainForRedemption(address[] calldata venues, uint256 need, address asset_, uint256 managedBasis)
        external
        delegated
        returns (uint256 gathered)
    {
        bytes memory ret = _forwardRedemption(
            abi.encodeCall(CuratorRedemptionFacet.drainForRedemption, (venues, need, asset_, managedBasis))
        );
        return abi.decode(ret, (uint256));
    }

    function serveRedemption(uint256, uint256, address) external delegated returns (uint256 served) {
        served = abi.decode(_forwardRedemption(msg.data), (uint256));
    }

    function rebalanceBuffer() external delegated {
        _delegateSupply(msg.data);
    }

    function supplyToQueue(uint256, address, uint256) external delegated returns (uint256 deployed) {
        deployed = abi.decode(_delegateSupply(msg.data), (uint256));
    }

    function _forwardRedemption(bytes memory data) private returns (bytes memory ret) {
        bool ok;
        (ok, ret) = address(redemptionFacet).delegatecall(data);
        if (!ok) {
            assembly ("memory-safe") { revert(add(ret, 32), mload(ret)) }
        }
    }

    /// @notice Trusted immutable view helpers used by CuratorVault to keep the
    ///         outer vault below EIP-170 while preserving conservative venue
    ///         accounting. These execute on the facet directly and therefore
    ///         receive the vault account explicitly.
    function venueAssets(address venue, address account) external view returns (uint256) {
        return _venueAssets(venue, account);
    }

    function venueTotal(address[] calldata venues, address account) external view returns (uint256 sum) {
        uint256 len = venues.length;
        for (uint256 i; i < len; ++i) {
            sum += _venueAssets(venues[i], account);
        }
    }

    function venueInstantLiquidity(address[] calldata venues, address account) external view returns (uint256 sum) {
        uint256 len = venues.length;
        for (uint256 i; i < len; ++i) {
            sum += _venueMaxWithdraw(venues[i], account);
        }
    }

    function venueMaxWithdraw(address venue, address account) external view returns (uint256) {
        return _venueMaxWithdraw(venue, account);
    }

    function liquidCdtBounded(
        address[] calldata venues,
        address account,
        uint256 idle,
        uint256 cdtBuffer,
        bool cdtVault,
        address drawTracker,
        address cdtToken,
        uint8 pairedDecimals
    ) external view returns (uint256) {
        uint256 depositTokenLiquid = idle;
        if (cdtVault) depositTokenLiquid += cdtBuffer;
        uint256 len = venues.length;
        for (uint256 i; i < len; ++i) {
            if (gasleft() < 75_000) break;
            depositTokenLiquid += _venueMaxWithdraw(venues[i], account);
        }
        if (cdtVault) return depositTokenLiquid;
        if (gasleft() < 40_000) return cdtBuffer;

        ITransmuterLiquidityView tr = ITransmuterLiquidityView(drawTracker);
        uint256 lpDeposited = tr.cumulativePairedDeposited();
        uint256 lpSwapped = tr.cumulativePairedSwappedIn();
        uint256 lpFloorRoom = lpDeposited > lpSwapped ? lpDeposited - lpSwapped : 0;
        uint256 convertible = depositTokenLiquid < lpFloorRoom ? depositTokenLiquid : lpFloorRoom;
        uint256 netNative =
            convertible - convertible.mulDiv(MembraneConstants.MAX_USAGE_FEE, MembraneConstants.DECIMAL_FRACTIONAL);
        uint256 netCdt = DecimalNormalizer.toCanonical(netNative, pairedDecimals, Math.Rounding.Floor);
        uint256 trCdtBal = IERC20(cdtToken).balanceOf(drawTracker);
        uint256 escrow = tr.seniorRefillEscrow();
        uint256 trInstant = trCdtBal > escrow ? trCdtBal - escrow : 0;
        if (netCdt > trInstant) netCdt = trInstant;
        return cdtBuffer + netCdt;
    }

    function liquidationEngineFor(address cdp) external view returns (address) {
        return _liquidationEngineFor(cdp);
    }

    function isLiveCanonicalCdp(address registry, address candidate) external view returns (bool) {
        (bool ok, bytes memory ret) = registry.staticcall(abi.encodeCall(ICuratorRegistry.curatorAllocator, ()));
        if (!ok || ret.length != 32) return false;
        address allocator = abi.decode(ret, (address));
        (ok, ret) = allocator.staticcall(abi.encodeWithSelector(bytes4(keccak256("cdp()"))));
        if (!ok || ret.length != 32) return false;
        address canonical = abi.decode(ret, (address));
        if (canonical != candidate) return false;
        address engine = _liquidationEngineFor(canonical);
        return engine != address(0) && engine.code.length != 0;
    }

    function _liquidationEngineFor(address cdp) private view returns (address) {
        if (cdp == address(0) || cdp.code.length == 0) return address(0);
        (bool ok, bytes memory ret) =
            cdp.staticcall{gas: EXT_VIEW_GAS}(abi.encodeWithSelector(bytes4(keccak256("liquidationEngine()"))));
        return ok && ret.length == 32 ? abi.decode(ret, (address)) : address(0);
    }

    function _trackedAum(address registry) private view returns (uint256) {
        (bool ok, bytes memory ret) =
            registry.staticcall(abi.encodeWithSelector(bytes4(keccak256("trackedAum(address)")), address(this)));
        if (!ok || ret.length != 32) assembly ("memory-safe") { revert(0, 0) }
        return abi.decode(ret, (uint256));
    }

    function _venueAssets(address venue, address account) private view returns (uint256) {
        if (venue.code.length == 0) return 0;
        try IERC4626(venue).balanceOf(account) returns (uint256 bal) {
            if (bal == 0) return 0;
            try IERC4626(venue).convertToAssets(bal) returns (uint256 value) {
                return value;
            } catch {
                return 0;
            }
        } catch {
            return 0;
        }
    }

    function _venueMaxWithdraw(address venue, address account) private view returns (uint256) {
        if (venue.code.length == 0) return 0;
        try IERC4626(venue).maxWithdraw(account) returns (uint256 value) {
            return value;
        } catch {
            return 0;
        }
    }

    function requireVenueRetired(address venue) external view delegated {
        if (!_venueRetired(S.layout(), venue)) revert MissingVenue(venue);
    }

    function requireNoVenuePositions(address[] calldata venues) external view delegated {
        S.Layout storage s = S.layout();
        for (uint256 i; i < venues.length; ++i) {
            address venue = venues[i];
            if (!_venueRetired(s, venue)) revert UnretiredVenuePosition(venue);
        }
    }

    function _venueRetired(S.Layout storage s, address venue) private view returns (bool) {
        if (venue.code.length == 0) return false;
        (bool ok, bytes memory ret) = venue.staticcall(abi.encodeCall(IERC20.balanceOf, (address(this))));
        return ok && ret.length >= 32 && abi.decode(ret, (uint256)) == 0 && s.venuePrincipal[venue] == 0;
    }

    function processLoss(address registry) external delegated returns (bool complete) {
        S.Layout storage s = S.layout();
        _migrateLegacyFees(s);
        uint256 loss = s.pendingLoss;
        if (loss == 0) return true;
        uint256 ratio = s.pendingLossRatioWad;
        if (ratio > WAD) ratio = WAD;
        ICuratorExactLossRegistry exact = ICuratorExactLossRegistry(registry);
        // `bondOf + already applied` makes bond posted during an open incident
        // join the same liability. The fixed vault-wide loss basis survives
        // venue ordering and separate exits until all snapshotted principal is
        // retired, so equivalent losses cannot be diluted by fragmentation.
        bool pairedBond = s.bondEscrow != address(0);
        uint256 incidentBond =
            (pairedBond
                        ? ICuratorPairedBondRegistry(registry).pairedBondOf(address(this))
                        : exact.bondOf(address(this))) + s.lossSlashApplied;
        uint256 cumulativeLoss = s.lossSlashCumulativeLoss;
        uint256 basis = s.lossSlashBasis;
        uint256 target = cumulativeLoss >= basis ? incidentBond : incidentBond.mulDiv(cumulativeLoss, basis);
        uint256 due = target > s.lossSlashApplied ? target - s.lossSlashApplied : 0;
        uint256 slashed;
        if (due == 0) {
            slashed = 0;
        } else if (pairedBond) {
            bytes32 incidentId = keccak256(abi.encode(address(this), s.bondLossNonce, target));
            slashed = ICuratorPairedBondRegistry(registry).debitPairedBondForLoss(address(this), incidentId, due, ratio);
        } else {
            slashed = exact.slashAmountOnLoss(address(this), due, ratio);
        }
        s.lossSlashApplied += slashed;
        emit CuratorLossSlashSucceeded(loss, ratio);

        uint256 accounted = s.feeLossAccounted;
        uint256 newLoss = loss > accounted ? loss - accounted : 0;
        if (newLoss != 0) {
            uint256 unreserved = s.unfundedFeeTotal > s.pendingFeeLoss ? s.unfundedFeeTotal - s.pendingFeeLoss : 0;
            s.pendingFeeLoss += newLoss < unreserved ? newLoss : unreserved;
            s.feeLossAccounted = loss;

            uint256 accountedRatio = s.feeLossRatioAccountedWad;
            uint256 newRatio = ratio > accountedRatio ? ratio - accountedRatio : 0;
            s.feeLossRatioAccountedWad = ratio;
            address ps = ICuratorRegistry(registry).pointsSystem();
            if (
                ps != address(0) && ICuratorIncentiveRegistryView(registry).incentivesEnabled(address(this))
            ) {
                if (ps.code.length == 0) revert PendingLoss();
                address lossCurator = s.pendingLossCurator;
                address lossAffiliate = s.pendingLossAffiliate;
                if (lossCurator != address(0)) {
                    IPointsAwardable(ps).reportCuratorLoss(lossCurator, newRatio);
                }
                if (lossAffiliate != address(0) && lossAffiliate != lossCurator) {
                    IPointsAwardable(ps).reportCuratorLoss(lossAffiliate, newRatio);
                }
            }
        }
        (, bool feesComplete) = _cancelUnfundedFees(s, newLoss);
        if (!feesComplete) return false;
        emit RealizedLoss(loss, ratio, 0);
        s.pendingLoss = 0;
        s.pendingLossRatioWad = 0;
        s.feeLossAccounted = 0;
        s.feeLossRatioAccountedWad = 0;
        s.pendingLossCurator = address(0);
        s.pendingLossAffiliate = address(0);
        if (s.totalVenuePrincipal == 0) {
            s.lossSlashBasis = 0;
            s.lossSlashCumulativeLoss = 0;
            s.lossSlashApplied = 0;
        }
        complete = true;
    }

    /// @dev Applies a vault-selected curator cancellation amount to at most
    ///      four newest unfunded beneficiary lots. Funded claims are final.
    function cancelUnfundedFees(uint256 amount) external delegated returns (uint256 cancelled, bool complete) {
        S.Layout storage s = S.layout();
        return _cancelUnfundedFees(s, amount);
    }

    function _cancelUnfundedFees(S.Layout storage s, uint256 amount)
        private
        returns (uint256 cancelled, bool complete)
    {
        uint256 remaining = s.pendingFeeLoss;
        if (remaining == 0) {
            remaining = amount < s.unfundedFeeTotal ? amount : s.unfundedFeeTotal;
        }
        uint256 before = remaining;
        if ((amount != 0 || remaining != 0) && s.curatorFeeRemainderWad != 0) {
            s.curatorFeeRemainderWad = 0;
        }
        for (uint256 n; n < MAX_FEE_LOTS_PER_STEP && remaining != 0 && s.unfundedFeeHead < s.unfundedFeeTail; ++n) {
            uint256 id = s.unfundedFeeTail - 1;
            S.FeeLot storage lot = s.unfundedFeeLots[id];
            uint256 total = lot.curatorAmount + lot.affiliateAmount;
            uint256 take = remaining < total ? remaining : total;
            uint256 affiliateTake = take == total ? lot.affiliateAmount : take.mulDiv(lot.affiliateAmount, total);
            lot.affiliateAmount -= affiliateTake;
            lot.curatorAmount -= take - affiliateTake;
            if (take == total) {
                delete s.unfundedFeeLots[id];
                s.unfundedFeeTail = id;
            }
            s.unfundedFeeTotal -= take;
            remaining -= take;
            emit UnfundedCuratorFeeCancelled(take, s.unfundedFeeTotal);
        }
        cancelled = before - remaining;
        s.pendingFeeLoss = remaining;
        complete = remaining == 0;
    }

    function _epoch(S.Layout storage s) private view returns (uint256) {
        return (block.timestamp - uint256(s.epochZero)) / EPOCH;
    }

    function _age(S.Layout storage s, uint256 held) private {
        uint256 last = s.skinLastTs;
        if (last == 0) {
            s.skinLastTs = uint64(block.timestamp);
            return;
        }
        uint256 dt = block.timestamp - last;
        if (dt == 0) return;
        uint256 w = EPOCH * K;
        uint256 old = s.curatorTwShares;
        if (dt >= w) s.curatorTwShares = held;
        else if (held >= old) s.curatorTwShares = old + (held - old).mulDiv(dt, w);
        else s.curatorTwShares = old - (old - held).mulDiv(dt, w);
        s.skinLastTs = uint64(block.timestamp);
    }

    function _recordCarryCurator(S.Layout storage s, address next) private {
        address ledger = s.carryLedger;
        if (ledger != address(0)) ICuratorCarryLedger(ledger).recordCurator(next);
    }

    function _wadValue(uint256 amount, uint8 d) private pure returns (uint256) {
        return DecimalNormalizer.toCanonical(amount, d, Math.Rounding.Floor);
    }

    function _recognizeFees(
        S.Layout storage s,
        uint256 amount,
        uint256 ta,
        uint256 gain,
        address registry,
        uint8 decimals_
    ) private returns (uint256 recognized) {
        _migrateLegacyFees(s);
        if (amount == 0 || s.curator == address(0) || !s.curatorConsented) return 0;
        address c = s.curator;
        address aff = s.affiliateConsented ? s.affiliate : address(0);
        uint256 ag = aff == address(0) ? 0 : amount.mulDiv(s.affiliateShareWad, WAD);
        uint256 cg = amount - ag;
        uint256 cp = cg;
        uint256 ap = ag;
        address ps = ICuratorRegistry(registry).pointsSystem();
        if (ps.code.length != 0) {
            uint256 held = ICuratorIncentiveVaultView(address(this)).balanceOf(c);
            _age(s, held);
            uint256 sv = s.curatorTwShares == 0
                ? 0
                : ICuratorIncentiveVaultView(address(this)).convertToAssets(s.curatorTwShares);
            uint256 skin = ta == 0 ? 0 : sv.mulDiv(WAD, ta);
            uint256 gr = ta == 0 ? 0 : gain.mulDiv(WAD, ta);
            try IPointsAwardable(ps).awardCuratorFee(c, _wadValue(cg, decimals_), skin, gr) {
                if (cg != 0) {
                    try IPointsAwardable(ps).sacrificeRatioWad(c, PointsSystem.Class.RiskManager) returns (uint256 r) {
                        cp -= cg.mulDiv(r, WAD);
                    } catch {}
                }
            } catch {}
            if (ag != 0) {
                try ICuratorAffiliatePoints(ps).awardCuratorAffiliateFee(aff, c, _wadValue(ag, decimals_), skin) {
                    try IPointsAwardable(ps).sacrificeRatioWad(aff, PointsSystem.Class.RiskManager) returns (
                        uint256 r
                    ) {
                        ap -= ag.mulDiv(r, WAD);
                    } catch {}
                } catch {}
            }
        }
        recognized = cp + ap;
        _appendUnfunded(s, c, aff, cp, ap);
        emit CuratorFeeSettled(c, cp);
        if (ag != 0) emit CuratorAffiliateFeeSettled(aff, ap);
    }

    function _appendUnfunded(S.Layout storage s, address c, address a, uint256 ca, uint256 aa) private {
        uint256 amount = ca + aa;
        if (amount == 0) return;
        uint256 tail = s.unfundedFeeTail;
        if (tail != s.unfundedFeeHead) {
            S.FeeLot storage prior = s.unfundedFeeLots[tail - 1];
            if (prior.curator == c && prior.affiliate == a) {
                prior.curatorAmount += ca;
                prior.affiliateAmount += aa;
                s.unfundedFeeTotal += amount;
                return;
            }
        }
        S.FeeLot storage lot = s.unfundedFeeLots[tail];
        lot.curator = c;
        lot.affiliate = a;
        lot.curatorAmount = ca;
        lot.affiliateAmount = aa;
        s.unfundedFeeTail = tail + 1;
        s.unfundedFeeTotal += amount;
    }

    function _fundFees(S.Layout storage s, uint256 amount, uint256 maxLots) private returns (uint256 funded) {
        _migrateLegacyFees(s);
        uint256 remaining = amount < s.unfundedFeeTotal ? amount : s.unfundedFeeTotal;
        uint256 e = _epoch(s);
        for (uint256 n; n < maxLots && remaining != 0 && s.unfundedFeeHead < s.unfundedFeeTail; ++n) {
            uint256 id = s.unfundedFeeHead;
            S.FeeLot storage lot = s.unfundedFeeLots[id];
            uint256 total = lot.curatorAmount + lot.affiliateAmount;
            uint256 take = remaining < total ? remaining : total;
            uint256 at = take == total ? lot.affiliateAmount : take.mulDiv(lot.affiliateAmount, total);
            uint256 ct = take - at;
            address c = lot.curator;
            address a = lot.affiliate;
            lot.curatorAmount -= ct;
            lot.affiliateAmount -= at;
            if (take == total) {
                delete s.unfundedFeeLots[id];
                s.unfundedFeeHead = id + 1;
            }
            _appendFunded(s, c, a, ct, at, uint64(e + 1), true);
            funded += take;
            remaining -= take;
        }
        s.unfundedFeeTotal -= funded;
    }

    function _appendFunded(
        S.Layout storage s,
        address c,
        address a,
        uint256 ca,
        uint256 aa,
        uint64 epochPlusOne,
        bool addLedger
    ) private {
        uint256 amount = ca + aa;
        if (amount == 0) return;
        uint256 tail = s.fundedFeeTail;
        S.FeeLot storage lot = s.fundedFeeLots[tail];
        lot.curator = c;
        lot.affiliate = a;
        lot.epochPlusOne = epochPlusOne;
        lot.curatorAmount = ca;
        lot.affiliateAmount = aa;
        s.fundedFeeTail = tail + 1;
        if (addLedger) s.feeBufferLedger += amount;
        emit CuratorFeeBuffered(uint256(epochPlusOne) - 1, amount, s.feeBufferLedger);
    }

    function _claimMatured(S.Layout storage s, address claimant, uint256 maxLots) private returns (uint256 paid) {
        _migrateLegacyFees(s);
        uint256 id = s.fundedFeeClaimCursor[claimant];
        if (id < s.fundedFeeHead) id = s.fundedFeeHead;
        uint256 tail = s.fundedFeeTail;
        for (uint256 n; n < maxLots && id < tail; ++n) {
            S.FeeLot storage lot = s.fundedFeeLots[id];
            if (lot.curator == claimant) {
                paid += lot.curatorAmount;
                lot.curatorAmount = 0;
            }
            if (lot.affiliate == claimant) {
                paid += lot.affiliateAmount;
                lot.affiliateAmount = 0;
            }
            ++id;
        }
        s.fundedFeeClaimCursor[claimant] = id;
        if (paid != 0) {
            s.feeBufferLedger -= paid;
            IERC20(ICuratorIncentiveVaultView(address(this)).asset()).safeTransfer(claimant, paid);
            emit BufferedFeesWithdrawn(claimant, address(0), paid, _epoch(s));
        }
        _advanceFundedHead(s, maxLots);
    }

    function _advanceFundedHead(S.Layout storage s, uint256 maxLots) private {
        uint256 head = s.fundedFeeHead;
        uint256 tail = s.fundedFeeTail;
        for (uint256 n; n < maxLots && head < tail; ++n) {
            S.FeeLot storage lot = s.fundedFeeLots[head];
            if (lot.curatorAmount + lot.affiliateAmount != 0) break;
            delete s.fundedFeeLots[head];
            ++head;
        }
        s.fundedFeeHead = head;
    }

    function _migrateLegacyFees(S.Layout storage s) private {
        if (s.legacyFeesMigrated) return;
        s.legacyFeesMigrated = true;
        address c = s.curator;
        address a = s.affiliateConsented ? s.affiliate : address(0);
        if (s.pendingLoss != 0) {
            s.pendingLossCurator = s.curatorConsented ? c : address(0);
            s.pendingLossAffiliate = a;
        }
        if (s.vestedCurator + s.vestedAffiliate != 0) {
            _appendFunded(s, c, a, s.vestedCurator, s.vestedAffiliate, 1, false);
            s.vestedCurator = 0;
            s.vestedAffiliate = 0;
        }
        for (uint256 pass; pass < 4; ++pass) {
            uint256 slot = type(uint256).max;
            uint64 oldest = type(uint64).max;
            for (uint256 i; i < 4; ++i) {
                uint64 key = s.buckets[i].epochPlusOne;
                if (key != 0 && key < oldest) {
                    oldest = key;
                    slot = i;
                }
            }
            if (slot == type(uint256).max) break;
            S.Bucket storage b = s.buckets[slot];
            _appendFunded(s, c, a, b.curatorAmount, b.affiliateAmount, b.epochPlusOne, false);
            delete s.buckets[slot];
        }
    }

}
