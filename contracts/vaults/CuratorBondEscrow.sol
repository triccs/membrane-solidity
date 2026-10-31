// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {ICuratorBondEscrow} from "../interfaces/ICuratorBondEscrow.sol";
import {IBridgeRecoveryLedger} from "../interfaces/IBridgeRecoveryLedger.sol";
import {CarryWithdrawalWindow} from "../lib/CarryWithdrawalWindow.sol";
import {DecimalNormalizer} from "../lib/DecimalNormalizer.sol";

interface ICuratorBondVaultView {
    function curator() external view returns (address);
}

interface ICuratorBondRegistryView {
    function trackedAum(address vault) external view returns (uint256);
    function redemptionExposure(address vault) external view returns (uint256);
    function effectiveRate(address vault) external view returns (uint256);
    function owedPhi(address vault) external view returns (uint256);
    function curatorBondEscrow(address vault) external view returns (address);
}

interface ICuratorBondRecapitalization {
    function onCuratorBondRecapitalized(uint256 amount) external;
}

/// @title CuratorBondEscrow
/// @notice Per-vault custody of the paired-asset curator bond in native units.
/// @dev Nontransferable shares preserve historical curator ownership across
///      succession and allocate realized losses pro rata in O(1). Withdrawal
///      requests snapshot shares, so a loss lowers their asset value and later
///      bond contributions or BRIDGE_REFILL cannot enter an already-open request.
///      CLAIM_REPAYMENT funds separate historical custody without minting shares.
contract CuratorBondEscrow is ICuratorBondEscrow, ReentrancyGuardTransient {
    using CarryWithdrawalWindow for CarryWithdrawalWindow.State;
    using SafeERC20 for IERC20;

    uint256 public constant override MAX_PHI_WAD = 5e14;
    uint256 public constant override COOLDOWN = 14 days;
    uint256 public constant override EXECUTION_WINDOW = 2 days;
    uint256 private constant WAD = 1e18;
    uint256 private constant INITIAL_SHARE_SCALE = 1e18;
    uint256 private constant BRIDGE_HORIZON_DAYS = 14;
    uint256 private constant DAYS_PER_YEAR = 365;
    bytes32 private constant BRIDGE_MUTATION_DOMAIN = keccak256("membrane.bridge.ownership.v1");
    bytes32 private constant BRIDGE_DEBIT_DOMAIN = keccak256("membrane.bridge.lender.yield.v1");
    bytes32 private constant BRIDGE_REPAYMENT_DOMAIN = keccak256("membrane.bridge.claim.repayment.v1");

    address public immutable override vault;
    address public immutable override registry;
    IERC20 public immutable override pairedAsset;
    uint8 public immutable override pairedAssetDecimals;
    uint256 public immutable override pairedScale;
    IBridgeRecoveryLedger public immutable bridgeRecoveryLedger;
    uint256 public bridgeMutationNonce;

    uint256 public override totalBonded;
    uint256 public override totalShares;
    uint256 public override shareEpoch = 1;

    uint256 public override bridgeAvailable;
    uint256 public override bridgeTotalShares;
    uint256 public override bridgeShareEpoch = 1;
    uint256 public override bridgeDeficit;
    uint256 public override historicalCustody;

    mapping(address => uint256) private _shares;
    mapping(address => uint256) private _ownerEpoch;
    mapping(address => CarryWithdrawalWindow.State) private _withdrawals;
    mapping(address => uint256) private _withdrawalEpoch;
    mapping(bytes32 => bool) public override incidentProcessed;
    mapping(bytes32 => bool) public override phiIncidentProcessed;
    mapping(address => uint256) private _bridgeShares;
    mapping(address => uint256) private _bridgeOwnerEpoch;
    mapping(address => CarryWithdrawalWindow.State) private _bridgeWithdrawals;
    mapping(address => uint256) private _bridgeWithdrawalEpoch;
    mapping(uint256 => bool) public override bridgeFundingProcessed;
    mapping(bytes32 => bool) public override bridgeRepaymentProcessed;

    modifier onlyRegistry() {
        if (msg.sender != registry) revert NotRegistry(msg.sender);
        _;
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert NotVault(msg.sender);
        _;
    }

    constructor(address vault_, address registry_, address pairedAsset_, address bridgeRecoveryLedger_) {
        if (vault_ == address(0) || registry_ == address(0) || pairedAsset_ == address(0)) revert ZeroAddress();

        uint8 decimals = IERC20Metadata(pairedAsset_).decimals();
        if (decimals > 77) revert InvalidPairedDecimals(decimals);

        vault = vault_;
        registry = registry_;
        pairedAsset = IERC20(pairedAsset_);
        pairedAssetDecimals = decimals;
        pairedScale = DecimalNormalizer.scale(decimals);
        bridgeRecoveryLedger = IBridgeRecoveryLedger(bridgeRecoveryLedger_);
    }

    /// @inheritdoc ICuratorBondEscrow
    function sharesOf(address curator) public view returns (uint256) {
        return _ownerEpoch[curator] == shareEpoch ? _shares[curator] : 0;
    }

    /// @inheritdoc ICuratorBondEscrow
    function claimOf(address curator) public view returns (uint256) {
        uint256 supply = totalShares;
        return supply == 0 ? 0 : Math.mulDiv(sharesOf(curator), totalBonded, supply);
    }

    /// @inheritdoc ICuratorBondEscrow
    function bridgeSharesOf(address curator) public view returns (uint256) {
        return _bridgeOwnerEpoch[curator] == bridgeShareEpoch ? _bridgeShares[curator] : 0;
    }

    /// @inheritdoc ICuratorBondEscrow
    function bridgeClaimOf(address curator) public view returns (uint256) {
        uint256 supply = bridgeTotalShares;
        return supply == 0 ? 0 : Math.mulDiv(bridgeSharesOf(curator), bridgeAvailable, supply);
    }

    /// @inheritdoc ICuratorBondEscrow
    function contribute(uint256 amount) external nonReentrant returns (uint256 received, uint256 sharesMinted) {
        address creditedCurator = ICuratorBondVaultView(vault).curator();
        if (creditedCurator == address(0)) revert NoActiveCurator();

        IERC20 asset = pairedAsset;
        uint256 escrowBefore = _requireBacking();
        uint256 contributorBefore = asset.balanceOf(msg.sender);
        asset.safeTransferFrom(msg.sender, address(this), amount);
        uint256 contributorAfter = asset.balanceOf(msg.sender);
        uint256 escrowAfter = asset.balanceOf(address(this));
        uint256 contributorDebited = _decrease(contributorBefore, contributorAfter);
        received = _increase(escrowBefore, escrowAfter);
        if (contributorDebited != amount || received != amount) {
            revert InexactContribution(amount, contributorDebited, received);
        }
        if (received == 0) revert NoAssetsReceived();

        uint256 bonded = totalBonded;
        uint256 supply = totalShares;
        sharesMinted = supply == 0 ? _initialShares(received) : Math.mulDiv(received, supply, bonded);
        if (sharesMinted == 0) revert ZeroSharesMinted();

        _setShares(creditedCurator, sharesOf(creditedCurator) + sharesMinted);
        totalShares = supply + sharesMinted;
        totalBonded = bonded + received;
        _requireBacking(escrowAfter);
        emit BondContributed(msg.sender, creditedCurator, amount, received, sharesMinted);
    }

    /// @inheritdoc ICuratorBondEscrow
    function contributeBridge(uint256 amount) external nonReentrant returns (uint256 received, uint256 sharesMinted) {
        return _contributeBridgeRefill(amount);
    }

    /// @inheritdoc ICuratorBondEscrow
    function contributeBridge(
        uint256 amount,
        BridgeRoute route,
        bytes32 repaymentId,
        IBridgeRecoveryLedger.FundingAllocation[] calldata allocations,
        uint256 maxLots
    ) external nonReentrant returns (uint256 received, uint256 sharesMinted, uint256 funded, uint256 refunded) {
        if (route == BridgeRoute.BRIDGE_REFILL) {
            if (repaymentId != bytes32(0) || allocations.length != 0 || maxLots != 0) revert InvalidBridgeRouteData();
            (received, sharesMinted) = _contributeBridgeRefill(amount);
        } else {
            if (repaymentId == bytes32(0)) revert ZeroBridgeRepaymentId();
            (received, funded, refunded) = _contributeBridgeClaimRepayment(amount, repaymentId, allocations, maxLots);
        }
    }

    function _contributeBridgeRefill(uint256 amount) private returns (uint256 received, uint256 sharesMinted) {
        address creditedCurator = ICuratorBondVaultView(vault).curator();
        if (creditedCurator == address(0)) revert NoActiveCurator();

        IERC20 asset = pairedAsset;
        uint256 escrowBefore = _requireBacking();
        uint256 contributorBefore = asset.balanceOf(msg.sender);
        asset.safeTransferFrom(msg.sender, address(this), amount);
        uint256 contributorAfter = asset.balanceOf(msg.sender);
        uint256 escrowAfter = asset.balanceOf(address(this));
        uint256 contributorDebited = _decrease(contributorBefore, contributorAfter);
        received = _increase(escrowBefore, escrowAfter);
        if (contributorDebited != amount || received != amount) {
            revert InexactBridgeContribution(amount, contributorDebited, received);
        }
        if (received == 0) revert NoAssetsReceived();

        uint256 available = bridgeAvailable;
        uint256 supply = bridgeTotalShares;
        sharesMinted = supply == 0 ? _initialShares(received) : Math.mulDiv(received, supply, available);
        if (sharesMinted == 0) revert ZeroSharesMinted();

        _setBridgeShares(creditedCurator, bridgeSharesOf(creditedCurator) + sharesMinted);
        bridgeTotalShares = supply + sharesMinted;
        _recordBridgeOwnershipChange(creditedCurator);
        bridgeAvailable = available + received;
        _requireBacking(escrowAfter);
        emit BridgeContributed(msg.sender, creditedCurator, amount, received, sharesMinted);
    }

    /// @dev Unattributed voluntary funding only. Source-linked proceeds require
    ///      an authenticated provenance path that is not part of this executable.
    function _contributeBridgeClaimRepayment(
        uint256 amount,
        bytes32 repaymentId,
        IBridgeRecoveryLedger.FundingAllocation[] calldata allocations,
        uint256 maxLots
    ) private returns (uint256 received, uint256 funded, uint256 refunded) {
        if (amount == 0) revert NoAssetsReceived();
        IBridgeRecoveryLedger ledger = bridgeRecoveryLedger;
        if (address(ledger) == address(0)) revert MissingBridgeRecoveryLedger();

        bytes32 key = keccak256(abi.encode(BRIDGE_REPAYMENT_DOMAIN, address(this), msg.sender, repaymentId));
        if (bridgeRepaymentProcessed[key]) revert BridgeRepaymentAlreadyProcessed(key);
        _requireRecoveryCoherence(ledger);

        uint256 due = bridgeDeficit;
        funded = amount < due ? amount : due;
        refunded = amount - funded;
        if (funded == 0) {
            if (allocations.length != 0 || maxLots != 0) revert InvalidBridgeRouteData();
        } else {
            if (maxLots == 0 || maxLots > ledger.MAX_LOTS_PER_CALL()) {
                revert IBridgeRecoveryLedger.InvalidMaxLots(maxLots);
            }
            if (allocations.length == 0 || allocations.length > maxLots) {
                revert IBridgeRecoveryLedger.InvalidLotCount(allocations.length, maxLots);
            }
            uint256 allocated;
            for (uint256 i; i < allocations.length; ++i) {
                allocated += allocations[i].amountNative;
            }
            if (allocated != funded) revert BridgeFundingAllocationMismatch(allocated, funded);
        }

        IERC20 asset = pairedAsset;
        uint256 escrowBefore = _requireBacking();
        uint256 contributorBefore = asset.balanceOf(msg.sender);
        bridgeRepaymentProcessed[key] = true;
        asset.safeTransferFrom(msg.sender, address(this), amount);
        uint256 contributorAfterPull = asset.balanceOf(msg.sender);
        uint256 escrowAfterPull = asset.balanceOf(address(this));
        uint256 contributorDebited = _decrease(contributorBefore, contributorAfterPull);
        received = _increase(escrowBefore, escrowAfterPull);
        if (contributorDebited != amount || received != amount) {
            revert InexactBridgeContribution(amount, contributorDebited, received);
        }

        if (funded != 0) {
            (bool applied, uint256 reported) = ledger.recordBridgeRecoveryFunding(key, allocations, maxLots);
            if (!applied || reported != funded) revert BridgeFundingNotApplied(key, reported);
            bridgeDeficit = due - funded;
            historicalCustody += funded;
        }

        uint256 escrowAfter = escrowAfterPull;
        if (refunded != 0) {
            asset.safeTransfer(msg.sender, refunded);
            escrowAfter = asset.balanceOf(address(this));
            uint256 contributorAfterRefund = asset.balanceOf(msg.sender);
            uint256 escrowDebited = _decrease(escrowAfterPull, escrowAfter);
            uint256 contributorReceived = _increase(contributorAfterPull, contributorAfterRefund);
            if (escrowDebited != refunded || contributorReceived != refunded) {
                revert InexactBridgeRefund(refunded, escrowDebited, contributorReceived);
            }
        }

        uint256 finalEscrow = asset.balanceOf(address(this));
        uint256 finalContributor = asset.balanceOf(msg.sender);
        uint256 expectedEscrow = escrowBefore + funded;
        uint256 expectedContributor = contributorBefore - funded;
        if (finalEscrow != expectedEscrow || finalContributor != expectedContributor) {
            revert BridgeSettlementBalanceMismatch(expectedEscrow, finalEscrow, expectedContributor, finalContributor);
        }
        _requireBacking(finalEscrow);
        _requireRecoveryCoherence(ledger);
        emit BridgeClaimRepaid(msg.sender, key, received, funded, refunded, bridgeDeficit, historicalCustody);
    }

    function _requireRecoveryCoherence(IBridgeRecoveryLedger ledger) private view {
        uint256 due = ledger.recoveryDueNative();
        uint256 backing = ledger.recoveryBackingNative();
        if (bridgeDeficit != due || historicalCustody != backing) {
            revert BridgeRecoveryStateMismatch(bridgeDeficit, due, historicalCustody, backing);
        }
    }

    /// @inheritdoc ICuratorBondEscrow
    function debitBridgeForLenderYield(uint256 fundingId, uint256 amount)
        external
        onlyVault
        nonReentrant
        returns (uint256 debited)
    {
        uint256 escrowBefore = _requireBacking();
        if (fundingId == 0) revert ZeroBridgeFundingId();
        if (amount == 0) revert ZeroBridgeDebitAmount();
        if (bridgeFundingProcessed[fundingId]) revert BridgeFundingAlreadyProcessed(fundingId);
        bridgeFundingProcessed[fundingId] = true;

        uint256 available = bridgeAvailable;
        debited = amount < available ? amount : available;
        uint256 vaultReceived;
        if (debited != 0) {
            IERC20 asset = pairedAsset;
            uint256 vaultBefore = asset.balanceOf(vault);
            asset.safeTransfer(vault, debited);
            uint256 escrowAfter = asset.balanceOf(address(this));
            uint256 vaultAfter = asset.balanceOf(vault);
            uint256 escrowDebited = _decrease(escrowBefore, escrowAfter);
            vaultReceived = _increase(vaultBefore, vaultAfter);
            if (escrowDebited != debited || vaultReceived != debited) {
                revert InexactBridgeLenderYieldDebit(debited, escrowDebited, vaultReceived);
            }

            bridgeAvailable = available - debited;
            bridgeDeficit += debited;
            _requireBacking(escrowAfter);
            if (address(bridgeRecoveryLedger) != address(0)) {
                bridgeRecoveryLedger.recordBridgeDebit(_bridgeDebitKey(fundingId), debited, bridgeAvailable == 0);
            }
            if (bridgeAvailable == 0) {
                bridgeTotalShares = 0;
                bridgeShareEpoch += 1;
            }
        }
        if (debited == 0 && address(bridgeRecoveryLedger) != address(0)) {
            bridgeRecoveryLedger.recordBridgeDebit(_bridgeDebitKey(fundingId), 0, false);
        }

        emit BridgeLenderYieldDebited(fundingId, amount, debited, vaultReceived, bridgeAvailable, bridgeDeficit);
    }

    /// @inheritdoc ICuratorBondEscrow
    function requestWithdrawal(uint256 amount)
        external
        returns (uint256 snapshottedAssets, uint256 snapshottedShares, uint64 unlockTime, uint64 expiryTime)
    {
        CarryWithdrawalWindow.State storage request = _currentRequest(msg.sender);
        snapshottedAssets = amount;
        uint256 requestable = requestableAmount(msg.sender);
        if (snapshottedAssets > requestable) snapshottedAssets = requestable;
        if (snapshottedAssets == 0) revert CarryWithdrawalWindow.ZeroRequestAmount();

        snapshottedShares = Math.mulDiv(snapshottedAssets, totalShares, totalBonded, Math.Rounding.Ceil);
        (unlockTime, expiryTime) = request.request(snapshottedShares);
        emit WithdrawalRequested(msg.sender, amount, snapshottedAssets, snapshottedShares, unlockTime, expiryTime);
    }

    /// @inheritdoc ICuratorBondEscrow
    function executeWithdrawal(uint256 amount) external nonReentrant returns (uint256 remainingRequestShares) {
        _requireNoOwedPhi();
        uint256 escrowBefore = _requireBacking();
        CarryWithdrawalWindow.State storage request = _currentRequest(msg.sender);
        uint256 bonded = totalBonded;
        uint256 supply = totalShares;
        if (bonded == 0 || supply == 0) return request.consume(amount, 0);

        uint256 sharesBurned = Math.mulDiv(amount, supply, bonded, Math.Rounding.Ceil);
        remainingRequestShares = request.consume(sharesBurned, sharesOf(msg.sender));

        uint256 excess = excessBond();
        if (amount > excess) revert AmountExceedsExecutableAssets(amount, excess);

        _setShares(msg.sender, sharesOf(msg.sender) - sharesBurned);
        totalShares = supply - sharesBurned;
        totalBonded = bonded - amount;
        IERC20 asset = pairedAsset;
        uint256 curatorBefore = asset.balanceOf(msg.sender);
        asset.safeTransfer(msg.sender, amount);
        uint256 escrowAfter = asset.balanceOf(address(this));
        uint256 curatorAfter = asset.balanceOf(msg.sender);
        uint256 escrowDebited = _decrease(escrowBefore, escrowAfter);
        uint256 curatorReceived = _increase(curatorBefore, curatorAfter);
        if (escrowDebited != amount || curatorReceived != amount) {
            revert InexactWithdrawal(amount, escrowDebited, curatorReceived);
        }
        _requireBacking(escrowAfter);

        emit WithdrawalExecuted(msg.sender, amount, sharesBurned, remainingRequestShares);
    }

    /// @inheritdoc ICuratorBondEscrow
    function cleanupExpiredRequest(address curator) external returns (bool cleaned) {
        if (_withdrawalEpoch[curator] != shareEpoch) {
            cleaned = _withdrawals[curator].remaining != 0;
            if (cleaned) delete _withdrawals[curator];
        } else {
            cleaned = _withdrawals[curator].cleanupExpired();
        }
        if (cleaned) emit ExpiredWithdrawalCleaned(curator);
    }

    /// @inheritdoc ICuratorBondEscrow
    function requestBridgeWithdrawal(uint256 amount)
        external
        returns (uint256 snapshottedAssets, uint256 snapshottedShares, uint64 unlockTime, uint64 expiryTime)
    {
        CarryWithdrawalWindow.State storage request = _currentBridgeRequest(msg.sender);
        snapshottedAssets = amount;
        uint256 requestable = requestableBridgeAmount(msg.sender);
        if (snapshottedAssets > requestable) snapshottedAssets = requestable;
        if (snapshottedAssets == 0) revert CarryWithdrawalWindow.ZeroRequestAmount();

        snapshottedShares = Math.mulDiv(snapshottedAssets, bridgeTotalShares, bridgeAvailable, Math.Rounding.Ceil);
        (unlockTime, expiryTime) = request.request(snapshottedShares);
        emit BridgeWithdrawalRequested(msg.sender, amount, snapshottedAssets, snapshottedShares, unlockTime, expiryTime);
    }

    /// @inheritdoc ICuratorBondEscrow
    function executeBridgeWithdrawal(uint256 amount) external nonReentrant returns (uint256 remainingRequestShares) {
        uint256 escrowBefore = _requireBacking();
        CarryWithdrawalWindow.State storage request = _currentBridgeRequest(msg.sender);
        uint256 available = bridgeAvailable;
        uint256 supply = bridgeTotalShares;
        if (available == 0 || supply == 0) return request.consume(amount, 0);

        uint256 sharesBurned = Math.mulDiv(amount, supply, available, Math.Rounding.Ceil);
        remainingRequestShares = request.consume(sharesBurned, bridgeSharesOf(msg.sender));

        uint256 excess = excessBridge();
        if (amount > excess) revert AmountExceedsExecutableAssets(amount, excess);

        _setBridgeShares(msg.sender, bridgeSharesOf(msg.sender) - sharesBurned);
        bridgeTotalShares = supply - sharesBurned;
        _recordBridgeOwnershipChange(msg.sender);
        bridgeAvailable = available - amount;
        IERC20 asset = pairedAsset;
        uint256 curatorBefore = asset.balanceOf(msg.sender);
        asset.safeTransfer(msg.sender, amount);
        uint256 escrowAfter = asset.balanceOf(address(this));
        uint256 curatorAfter = asset.balanceOf(msg.sender);
        uint256 escrowDebited = _decrease(escrowBefore, escrowAfter);
        uint256 curatorReceived = _increase(curatorBefore, curatorAfter);
        if (escrowDebited != amount || curatorReceived != amount) {
            revert InexactBridgeWithdrawal(amount, escrowDebited, curatorReceived);
        }
        _requireBacking(escrowAfter);

        if (bridgeAvailable == 0) {
            bridgeTotalShares = 0;
            bridgeShareEpoch += 1;
        }
        emit BridgeWithdrawalExecuted(msg.sender, amount, sharesBurned, remainingRequestShares);
    }

    /// @inheritdoc ICuratorBondEscrow
    function cleanupExpiredBridgeRequest(address curator) external returns (bool cleaned) {
        if (_bridgeWithdrawalEpoch[curator] != bridgeShareEpoch) {
            cleaned = _bridgeWithdrawals[curator].remaining != 0;
            if (cleaned) delete _bridgeWithdrawals[curator];
            _bridgeWithdrawalEpoch[curator] = bridgeShareEpoch;
        } else {
            cleaned = _bridgeWithdrawals[curator].cleanupExpired();
        }
        if (cleaned) emit ExpiredBridgeWithdrawalCleaned(curator);
    }

    /// @inheritdoc ICuratorBondEscrow
    function requiredCanonicalBond() public view returns (uint256) {
        uint256 tracked = ICuratorBondRegistryView(registry).trackedAum(vault);
        return Math.mulDiv(tracked, MAX_PHI_WAD, WAD, Math.Rounding.Ceil);
    }

    /// @inheritdoc ICuratorBondEscrow
    function requiredBond() public view returns (uint256) {
        return requiredBondForAum(ICuratorBondRegistryView(registry).trackedAum(vault));
    }

    /// @inheritdoc ICuratorBondEscrow
    function requiredBondForAum(uint256 canonicalAum) public view returns (uint256) {
        uint256 canonicalRequired = Math.mulDiv(canonicalAum, MAX_PHI_WAD, WAD, Math.Rounding.Ceil);
        return DecimalNormalizer.fromCanonical(canonicalRequired, pairedAssetDecimals, Math.Rounding.Ceil);
    }

    /// @inheritdoc ICuratorBondEscrow
    function requiredCanonicalBridge() public view returns (uint256) {
        return requiredCanonicalBridgeForAum(ICuratorBondRegistryView(registry).redemptionExposure(vault));
    }

    /// @inheritdoc ICuratorBondEscrow
    function requiredCanonicalBridgeForAum(uint256 canonicalAum) public view returns (uint256) {
        (uint256 required,) = _requiredCanonicalBridgeForAum(canonicalAum);
        return required;
    }

    function _requiredCanonicalBridgeForAum(uint256 canonicalAum)
        private
        view
        returns (uint256 required, bool saturated)
    {
        uint256 rateWad = ICuratorBondRegistryView(registry).effectiveRate(vault);
        if (canonicalAum == 0 || rateWad == 0) return (0, false);

        uint256 denominator = WAD * DAYS_PER_YEAR;
        (uint256 productHigh,) = Math.mul512(canonicalAum, rateWad);
        if (productHigh >= denominator) return (type(uint256).max, true);
        uint256 wholeYears = Math.mulDiv(canonicalAum, rateWad, denominator);
        uint256 remainder = mulmod(canonicalAum, rateWad, denominator);
        if (wholeYears > type(uint256).max / BRIDGE_HORIZON_DAYS) return (type(uint256).max, true);
        uint256 wholeHorizon = wholeYears * BRIDGE_HORIZON_DAYS;
        uint256 partialHorizon = Math.mulDiv(remainder, BRIDGE_HORIZON_DAYS, denominator, Math.Rounding.Ceil);
        if (wholeHorizon > type(uint256).max - partialHorizon) return (type(uint256).max, true);
        return (wholeHorizon + partialHorizon, false);
    }

    /// @inheritdoc ICuratorBondEscrow
    function requiredBridge() public view returns (uint256) {
        return requiredBridgeForAum(ICuratorBondRegistryView(registry).redemptionExposure(vault));
    }

    /// @inheritdoc ICuratorBondEscrow
    function requiredBridgeForAum(uint256 canonicalAum) public view returns (uint256) {
        (uint256 canonicalRequired, bool saturated) = _requiredCanonicalBridgeForAum(canonicalAum);
        if (saturated) return type(uint256).max;
        return DecimalNormalizer.fromCanonical(canonicalRequired, pairedAssetDecimals, Math.Rounding.Ceil);
    }

    /// @inheritdoc ICuratorBondEscrow
    function backedBond() public view returns (uint256 bonded) {
        bonded = totalBonded;
        _requireBacking(pairedAsset.balanceOf(address(this)));
    }

    /// @inheritdoc ICuratorBondEscrow
    function backedBridge() public view returns (uint256 available) {
        available = bridgeAvailable;
        _requireBacking(pairedAsset.balanceOf(address(this)));
    }

    /// @inheritdoc ICuratorBondEscrow
    function enforceCoverage(uint256 canonicalAum) external view {
        _enforceCoverage(canonicalAum, ICuratorBondRegistryView(registry).redemptionExposure(vault));
    }

    /// @inheritdoc ICuratorBondEscrow
    function enforceCoverage(uint256 canonicalAum, uint256 canonicalExposure) external view {
        _enforceCoverage(canonicalAum, canonicalExposure);
    }

    function _enforceCoverage(uint256 canonicalAum, uint256 canonicalExposure) private view {
        address canonical = ICuratorBondRegistryView(registry).curatorBondEscrow(vault);
        if (canonical != address(this)) revert NotCanonicalEscrow(vault, canonical);
        uint256 bonded = backedBond();
        uint256 required = requiredBondForAum(canonicalAum);
        if (bonded < required) revert InsufficientPairedBond(vault, bonded, required);
        uint256 available = bridgeAvailable;
        uint256 bridgeRequired = requiredBridgeForAum(canonicalExposure);
        if (available < bridgeRequired) revert InsufficientLenderBridge(vault, available, bridgeRequired);
    }

    /// @inheritdoc ICuratorBondEscrow
    function excessBond() public view returns (uint256) {
        uint256 bonded = totalBonded;
        uint256 required = requiredBond();
        return bonded > required ? bonded - required : 0;
    }

    /// @inheritdoc ICuratorBondEscrow
    function requestableAmount(address curator) public view returns (uint256 amount) {
        amount = excessBond();
        uint256 owned = claimOf(curator);
        if (owned < amount) amount = owned;
    }

    /// @inheritdoc ICuratorBondEscrow
    function executableAmount(address curator) external view returns (uint256 amount) {
        if (ICuratorBondRegistryView(registry).owedPhi(vault) != 0) return 0;
        if (_withdrawalEpoch[curator] != shareEpoch) return 0;
        CarryWithdrawalWindow.State storage request = _withdrawals[curator];
        uint256 executableShares = request.executable(sharesOf(curator));
        uint256 supply = totalShares;
        if (supply == 0) return 0;
        amount = Math.mulDiv(executableShares, totalBonded, supply);
        uint256 excess = excessBond();
        if (excess < amount) amount = excess;
    }

    function _requireNoOwedPhi() private view {
        uint256 owed = ICuratorBondRegistryView(registry).owedPhi(vault);
        if (owed != 0) revert OutstandingPhi(vault, owed);
    }

    /// @inheritdoc ICuratorBondEscrow
    function excessBridge() public view returns (uint256) {
        uint256 available = bridgeAvailable;
        uint256 required = requiredBridge();
        return available > required ? available - required : 0;
    }

    /// @inheritdoc ICuratorBondEscrow
    function requestableBridgeAmount(address curator) public view returns (uint256 amount) {
        amount = excessBridge();
        uint256 owned = bridgeClaimOf(curator);
        if (owned < amount) amount = owned;
    }

    /// @inheritdoc ICuratorBondEscrow
    function executableBridgeAmount(address curator) external view returns (uint256 amount) {
        if (_bridgeWithdrawalEpoch[curator] != bridgeShareEpoch) return 0;
        CarryWithdrawalWindow.State storage request = _bridgeWithdrawals[curator];
        uint256 executableShares = request.executable(bridgeSharesOf(curator));
        uint256 supply = bridgeTotalShares;
        if (supply == 0) return 0;
        amount = Math.mulDiv(executableShares, bridgeAvailable, supply);
        uint256 excess = excessBridge();
        if (excess < amount) amount = excess;
    }

    /// @inheritdoc ICuratorBondEscrow
    function withdrawalRequest(address curator)
        external
        view
        returns (uint256 remainingShares, uint64 unlockTime, uint64 expiryTime)
    {
        if (_withdrawalEpoch[curator] != shareEpoch) return (0, 0, 0);
        CarryWithdrawalWindow.State storage request = _withdrawals[curator];
        remainingShares = request.remaining;
        unlockTime = request.unlockTime;
        expiryTime = request.expiryTimeOf();
    }

    /// @inheritdoc ICuratorBondEscrow
    function bridgeWithdrawalRequest(address curator)
        external
        view
        returns (uint256 remainingShares, uint64 unlockTime, uint64 expiryTime)
    {
        if (_bridgeWithdrawalEpoch[curator] != bridgeShareEpoch) return (0, 0, 0);
        CarryWithdrawalWindow.State storage request = _bridgeWithdrawals[curator];
        remainingShares = request.remaining;
        unlockTime = request.unlockTime;
        expiryTime = request.expiryTimeOf();
    }

    /// @inheritdoc ICuratorBondEscrow
    function debitForLoss(bytes32 incidentId, uint256 amount)
        external
        onlyRegistry
        nonReentrant
        returns (uint256 debited)
    {
        uint256 escrowBefore = _requireBacking();
        if (incidentId == bytes32(0)) revert ZeroIncidentId();
        if (incidentProcessed[incidentId]) revert IncidentAlreadyProcessed(incidentId);
        incidentProcessed[incidentId] = true;

        uint256 bonded = totalBonded;
        uint256 attempted = amount < bonded ? amount : bonded;
        uint256 vaultReceived;
        if (attempted != 0) {
            IERC20 asset = pairedAsset;
            uint256 vaultBefore = asset.balanceOf(vault);
            asset.safeTransfer(vault, attempted);
            uint256 escrowAfter = asset.balanceOf(address(this));
            uint256 vaultAfter = asset.balanceOf(vault);
            uint256 escrowDebited = _decrease(escrowBefore, escrowAfter);
            vaultReceived = _increase(vaultBefore, vaultAfter);
            if (escrowDebited != attempted || vaultReceived != attempted) {
                revert InexactRecapitalization(attempted, escrowDebited, vaultReceived);
            }
            debited = attempted;
            totalBonded = bonded - debited;
            _requireBacking(escrowAfter);

            if (totalBonded == 0) {
                totalShares = 0;
                shareEpoch += 1;
            }
            if (vaultReceived != 0) {
                ICuratorBondRecapitalization(vault).onCuratorBondRecapitalized(vaultReceived);
            }
        }

        emit LossDebited(incidentId, amount, attempted, debited, vaultReceived, totalBonded);
    }

    /// @inheritdoc ICuratorBondEscrow
    function debitPhi(bytes32 incidentId, uint256 amount, address recipient)
        external
        onlyRegistry
        nonReentrant
        returns (uint256 debited)
    {
        uint256 escrowBefore = _requireBacking();
        if (incidentId == bytes32(0)) revert ZeroPhiIncidentId();
        if (recipient == address(0)) revert ZeroPhiRecipient();
        if (amount == 0) revert ZeroPhiAmount();
        if (phiIncidentProcessed[incidentId]) revert PhiIncidentAlreadyProcessed(incidentId);

        uint256 bonded = totalBonded;
        debited = amount < bonded ? amount : bonded;
        phiIncidentProcessed[incidentId] = true;

        if (debited != 0) {
            IERC20 asset = pairedAsset;
            uint256 recipientBefore = asset.balanceOf(recipient);
            asset.safeTransfer(recipient, debited);
            uint256 escrowAfter = asset.balanceOf(address(this));
            uint256 recipientAfter = asset.balanceOf(recipient);
            uint256 escrowDebited = _decrease(escrowBefore, escrowAfter);
            uint256 recipientReceived = _increase(recipientBefore, recipientAfter);
            if (escrowDebited != debited || recipientReceived != debited) {
                revert InexactPhiDebit(debited, escrowDebited, recipientReceived);
            }

            totalBonded = bonded - debited;
            _requireBacking(escrowAfter);
            if (totalBonded == 0) {
                totalShares = 0;
                shareEpoch += 1;
            }
        }

        emit PhiDebited(incidentId, recipient, amount, debited, totalBonded);
    }

    function _setShares(address curator, uint256 newShares) private {
        _ownerEpoch[curator] = shareEpoch;
        _shares[curator] = newShares;
    }

    function _setBridgeShares(address curator, uint256 newShares) private {
        _bridgeOwnerEpoch[curator] = bridgeShareEpoch;
        _bridgeShares[curator] = newShares;
    }

    function _recordBridgeOwnershipChange(address owner) private {
        IBridgeRecoveryLedger ledger = bridgeRecoveryLedger;
        if (address(ledger) == address(0)) return;
        uint256 nonce = ++bridgeMutationNonce;
        ledger.recordBridgeOwnershipChange(
            keccak256(abi.encode(BRIDGE_MUTATION_DOMAIN, address(this), nonce)),
            owner,
            bridgeSharesOf(owner),
            bridgeTotalShares
        );
    }

    function _bridgeDebitKey(uint256 fundingId) private view returns (bytes32) {
        return keccak256(abi.encode(BRIDGE_DEBIT_DOMAIN, address(this), fundingId));
    }

    function _requireBacking() private view returns (uint256 physicalBalance) {
        physicalBalance = pairedAsset.balanceOf(address(this));
        _requireBacking(physicalBalance);
    }

    function _requireBacking(uint256 physicalBalance) private view {
        uint256 credited = totalBonded + bridgeAvailable + historicalCustody;
        if (physicalBalance < credited) revert InsufficientBacking(physicalBalance, credited);
    }

    function _decrease(uint256 beforeBalance, uint256 afterBalance) private pure returns (uint256) {
        return beforeBalance > afterBalance ? beforeBalance - afterBalance : 0;
    }

    function _increase(uint256 beforeBalance, uint256 afterBalance) private pure returns (uint256) {
        return afterBalance > beforeBalance ? afterBalance - beforeBalance : 0;
    }

    /// @dev Preserve the historical 1e18 initial share scale for assets with at
    ///      most 18 decimals. Higher-decimal assets always use 1:1 shares so the
    ///      first contribution cannot select a scale that makes an ordinary
    ///      second contribution overflow the share supply.
    function _initialShares(uint256 received) private view returns (uint256) {
        return pairedAssetDecimals > 18 ? received : received * INITIAL_SHARE_SCALE;
    }

    function _currentRequest(address curator) private returns (CarryWithdrawalWindow.State storage request) {
        request = _withdrawals[curator];
        uint256 epoch = shareEpoch;
        if (_withdrawalEpoch[curator] != epoch) {
            delete _withdrawals[curator];
            _withdrawalEpoch[curator] = epoch;
        }
    }

    function _currentBridgeRequest(address curator) private returns (CarryWithdrawalWindow.State storage request) {
        request = _bridgeWithdrawals[curator];
        uint256 epoch = bridgeShareEpoch;
        if (_bridgeWithdrawalEpoch[curator] != epoch) {
            delete _bridgeWithdrawals[curator];
            _bridgeWithdrawalEpoch[curator] = epoch;
        }
    }
}
