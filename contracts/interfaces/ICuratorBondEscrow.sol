// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IBridgeRecoveryLedger} from "./IBridgeRecoveryLedger.sol";

/// @title ICuratorBondEscrow
/// @notice Per-CuratorVault custody for the paired-asset curator bond.
/// @dev Bond contributions and BRIDGE_REFILL are irrevocable gifts to the curator
///      active at receipt. Succession does not move an earlier curator's shares.
///      CLAIM_REPAYMENT funds historical bridge claims without minting shares;
///      any amount above the outstanding deficit is refunded.
interface ICuratorBondEscrow {
    enum BridgeRoute {
        BRIDGE_REFILL,
        CLAIM_REPAYMENT
    }

    event BondContributed(
        address indexed contributor,
        address indexed creditedCurator,
        uint256 requestedAmount,
        uint256 receivedAmount,
        uint256 sharesMinted
    );
    event BridgeContributed(
        address indexed contributor,
        address indexed creditedCurator,
        uint256 requestedAmount,
        uint256 receivedAmount,
        uint256 sharesMinted
    );
    event BridgeClaimRepaid(
        address indexed contributor,
        bytes32 indexed repaymentKey,
        uint256 received,
        uint256 funded,
        uint256 refunded,
        uint256 remainingDeficit,
        uint256 historicalCustody
    );
    event WithdrawalRequested(
        address indexed curator,
        uint256 requestedAssets,
        uint256 snapshottedAssets,
        uint256 snapshottedShares,
        uint64 unlockTime,
        uint64 expiryTime
    );
    event WithdrawalExecuted(
        address indexed curator, uint256 assetsTransferred, uint256 sharesBurned, uint256 remainingRequestShares
    );
    event ExpiredWithdrawalCleaned(address indexed curator);
    event BridgeWithdrawalRequested(
        address indexed curator,
        uint256 requestedAssets,
        uint256 snapshottedAssets,
        uint256 snapshottedShares,
        uint64 unlockTime,
        uint64 expiryTime
    );
    event BridgeWithdrawalExecuted(
        address indexed curator, uint256 assetsTransferred, uint256 sharesBurned, uint256 remainingRequestShares
    );
    event ExpiredBridgeWithdrawalCleaned(address indexed curator);
    event LossDebited(
        bytes32 indexed incidentId,
        uint256 requestedAmount,
        uint256 attemptedAmount,
        uint256 bondDebited,
        uint256 vaultReceived,
        uint256 remainingBond
    );
    event PhiDebited(
        bytes32 indexed incidentId,
        address indexed recipient,
        uint256 requestedAmount,
        uint256 bondDebited,
        uint256 remainingBond
    );
    event BridgeLenderYieldDebited(
        uint256 indexed fundingId,
        uint256 requestedAmount,
        uint256 bridgeDebited,
        uint256 vaultReceived,
        uint256 remainingBridge,
        uint256 bridgeDeficit
    );

    error ZeroAddress();
    error InvalidPairedDecimals(uint8 decimals);
    error NoActiveCurator();
    error NoAssetsReceived();
    error ZeroSharesMinted();
    error InsufficientBacking(uint256 physicalBalance, uint256 creditedBalance);
    error InexactContribution(uint256 expected, uint256 contributorDebited, uint256 escrowReceived);
    error InexactBridgeContribution(uint256 expected, uint256 contributorDebited, uint256 escrowReceived);
    error InexactWithdrawal(uint256 expected, uint256 escrowDebited, uint256 curatorReceived);
    error InexactBridgeWithdrawal(uint256 expected, uint256 escrowDebited, uint256 curatorReceived);
    error NotRegistry(address caller);
    error NotCanonicalEscrow(address vault, address canonicalEscrow);
    error InsufficientPairedBond(address vault, uint256 bonded, uint256 required);
    error InsufficientLenderBridge(address vault, uint256 available, uint256 required);
    error ZeroIncidentId();
    error IncidentAlreadyProcessed(bytes32 incidentId);
    error AmountExceedsExecutableAssets(uint256 amount, uint256 executableAmount);
    error OutstandingPhi(address vault, uint256 owed);
    error InexactRecapitalization(uint256 expected, uint256 escrowDebited, uint256 vaultReceived);
    error ZeroPhiIncidentId();
    error ZeroPhiAmount();
    error PhiIncidentAlreadyProcessed(bytes32 incidentId);
    error ZeroPhiRecipient();
    error InexactPhiDebit(uint256 expected, uint256 escrowDebited, uint256 recipientReceived);
    error NotVault(address caller);
    error ZeroBridgeFundingId();
    error ZeroBridgeDebitAmount();
    error BridgeFundingAlreadyProcessed(uint256 fundingId);
    error InexactBridgeLenderYieldDebit(uint256 expected, uint256 escrowDebited, uint256 vaultReceived);
    error InvalidBridgeRouteData();
    error ZeroBridgeRepaymentId();
    error BridgeRepaymentAlreadyProcessed(bytes32 repaymentKey);
    error MissingBridgeRecoveryLedger();
    error BridgeRecoveryStateMismatch(uint256 deficit, uint256 due, uint256 custody, uint256 backing);
    error BridgeFundingAllocationMismatch(uint256 allocated, uint256 funded);
    error BridgeFundingNotApplied(bytes32 repaymentKey, uint256 reportedFunding);
    error InexactBridgeRefund(uint256 expected, uint256 escrowDebited, uint256 contributorReceived);
    error BridgeSettlementBalanceMismatch(
        uint256 expectedEscrow, uint256 actualEscrow, uint256 expectedContributor, uint256 actualContributor
    );

    function MAX_PHI_WAD() external view returns (uint256);
    function COOLDOWN() external view returns (uint256);
    function EXECUTION_WINDOW() external view returns (uint256);

    function vault() external view returns (address);
    function registry() external view returns (address);
    function pairedAsset() external view returns (IERC20);
    function pairedAssetDecimals() external view returns (uint8);
    /// @notice Absolute power-of-ten factor; use `pairedAssetDecimals` for direction.
    function pairedScale() external view returns (uint256);

    function totalBonded() external view returns (uint256);
    function backedBond() external view returns (uint256);
    function totalShares() external view returns (uint256);
    function shareEpoch() external view returns (uint256);
    function sharesOf(address curator) external view returns (uint256);
    function claimOf(address curator) external view returns (uint256);
    function incidentProcessed(bytes32 incidentId) external view returns (bool);
    function phiIncidentProcessed(bytes32 incidentId) external view returns (bool);

    /// @notice Gift `amount` paired-asset units to the currently active curator.
    /// @return received Exact native token units received and credited.
    /// @return sharesMinted Nontransferable pro-rata shares minted to that curator.
    function contribute(uint256 amount) external returns (uint256 received, uint256 sharesMinted);

    function bridgeAvailable() external view returns (uint256);
    function backedBridge() external view returns (uint256 available);
    function bridgeTotalShares() external view returns (uint256);
    function bridgeShareEpoch() external view returns (uint256);
    function bridgeSharesOf(address curator) external view returns (uint256);
    function bridgeClaimOf(address curator) external view returns (uint256);
    function bridgeDeficit() external view returns (uint256);
    /// @notice Actual paired assets segregated for historical recovery. Payout remains unimplemented.
    function historicalCustody() external view returns (uint256);
    function bridgeFundingProcessed(uint256 fundingId) external view returns (bool);
    function bridgeRepaymentProcessed(bytes32 repaymentKey) external view returns (bool);

    /// @notice Gift `amount` paired-asset units to the active curator's liquid bridge.
    /// @dev Mints live shares and physical backing; does not repay historical `bridgeDeficit`.
    function contributeBridge(uint256 amount) external returns (uint256 received, uint256 sharesMinted);

    /// @notice Explicitly choose live-share refill or no-share historical claim repayment.
    /// @dev `repaymentId` is caller-scoped by the escrow. Repayment allocations must
    ///      fund the entire capped amount in the ledger's oldest-first order.
    ///      BRIDGE_REFILL requires zero repaymentId, an empty page, and maxLots=0.
    ///      A zero-due repayment receives and refunds the full amount exactly,
    ///      consumes its identity permanently, and records no ledger funding.
    /// @return received Gross exact incoming paired units before any refund.
    /// @return sharesMinted Live curator bridge shares, zero for CLAIM_REPAYMENT.
    /// @return funded Paired units segregated for historical recovery.
    /// @return refunded Exact paired units returned above the deficit cap.
    function contributeBridge(
        uint256 amount,
        BridgeRoute route,
        bytes32 repaymentId,
        IBridgeRecoveryLedger.FundingAllocation[] calldata allocations,
        uint256 maxLots
    ) external returns (uint256 received, uint256 sharesMinted, uint256 funded, uint256 refunded);

    /// @notice Spend available bridge capital once to fund lender yield in the vault.
    /// @dev Vault-only. `fundingId` is consumed even when the bridge is empty, so
    ///      later contributions cannot make the same funding instruction payable.
    ///      The debit is capped by `bridgeAvailable`; `bridgeDeficit` records only
    ///      capital actually transferred and is not physical backing.
    function debitBridgeForLenderYield(uint256 fundingId, uint256 amount) external returns (uint256 debited);

    /// @notice Open the caller's 14-day cooldown for at most their live excess.
    /// @dev The request snapshots shares, so later contributions cannot expand it.
    function requestWithdrawal(uint256 amount)
        external
        returns (uint256 snapshottedAssets, uint256 snapshottedShares, uint64 unlockTime, uint64 expiryTime);

    /// @notice Transfer exact native assets and burn the caller's shares, rounded up.
    function executeWithdrawal(uint256 amount) external returns (uint256 remainingRequestShares);

    /// @notice Permissionlessly delete an expired request's stale storage.
    /// @dev Expiry relocks automatically even if nobody calls this function.
    function cleanupExpiredRequest(address curator) external returns (bool cleaned);

    function requestBridgeWithdrawal(uint256 amount)
        external
        returns (uint256 snapshottedAssets, uint256 snapshottedShares, uint64 unlockTime, uint64 expiryTime);

    function executeBridgeWithdrawal(uint256 amount) external returns (uint256 remainingRequestShares);

    function cleanupExpiredBridgeRequest(address curator) external returns (bool cleaned);

    function requiredCanonicalBond() external view returns (uint256);
    function requiredBond() external view returns (uint256);
    function requiredBondForAum(uint256 canonicalAum) external view returns (uint256);
    function requiredCanonicalBridge() external view returns (uint256);
    function requiredCanonicalBridgeForAum(uint256 canonicalAum) external view returns (uint256);
    function requiredBridge() external view returns (uint256);
    function requiredBridgeForAum(uint256 canonicalAum) external view returns (uint256);
    function enforceCoverage(uint256 canonicalAum) external view;
    /// @notice Enforce disjoint coverage bases atomically: ordinary bond
    ///         against tracked/proposed AUM and lender bridge against explicit
    ///         live Transmuter exposure.
    function enforceCoverage(uint256 canonicalAum, uint256 canonicalExposure) external view;
    function excessBond() external view returns (uint256);
    function requestableAmount(address curator) external view returns (uint256);
    function executableAmount(address curator) external view returns (uint256);
    function excessBridge() external view returns (uint256);
    function requestableBridgeAmount(address curator) external view returns (uint256);
    function executableBridgeAmount(address curator) external view returns (uint256);

    function withdrawalRequest(address curator)
        external
        view
        returns (uint256 remainingShares, uint64 unlockTime, uint64 expiryTime);

    function bridgeWithdrawalRequest(address curator)
        external
        view
        returns (uint256 remainingShares, uint64 unlockTime, uint64 expiryTime);

    /// @notice Apply one exact-once realized-loss debit and recapitalize the vault.
    /// @dev Registry-only. `totalBonded` falls by `min(amount, totalBonded)`;
    ///      the vault callback receives its actual balance increase.
    function debitForLoss(bytes32 incidentId, uint256 amount) external returns (uint256 debited);

    /// @notice Transfer one exact-once curator-funded phi amount to `recipient`.
    /// @dev Registry-only. Debits ordinary bond value pro rata without touching
    ///      bridge custody or invoking the vault recapitalization callback.
    function debitPhi(bytes32 incidentId, uint256 amount, address recipient) external returns (uint256 debited);
}
