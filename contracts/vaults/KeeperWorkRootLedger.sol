// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IKeeperWorkRootLedger} from "../interfaces/IKeeperWorkRootLedger.sol";

/// @notice Dormant K2 fact journal. The bound vault must authenticate demand, yield,
///         productive transitions, funding, custody, and any later payment atomically.
/// @dev This ledger deliberately chooses no source-to-work eligibility, fee priority,
///      reward curve, auction, reserve recovery, or surplus destination policy.
contract KeeperWorkRootLedger is IKeeperWorkRootLedger {
    address public immutable override vault;

    struct Root {
        bool exists;
        bool finalizeLocked;
        uint256 feeCeiling;
        uint256 feeCommitted;
        uint256 lockedBase;
        uint256[4] stageMaximums;
    }

    struct SourceLot {
        bytes32 factsHash;
        uint256 allowance;
        uint256 charged;
    }

    struct Action {
        uint256 baseBudget;
        uint256 supplementBudget;
        uint256 baseSpent;
        uint256 supplementSpent;
        uint256 quoteVersion;
        bool paid;
    }

    struct SourceCredit {
        bytes32 lotId;
        bytes32 rootId;
        bytes32 actionId;
        uint256 amount;
        SourceRoute route;
        bool exists;
    }

    struct RootlessReserveContribution {
        bytes32 lotId;
        bytes32 rootId;
        bytes32 actionId;
        uint256 amount;
        SourceRoute route;
        bool exists;
    }

    mapping(bytes32 => Root) private _roots;
    mapping(bytes32 => SourceLot) private _lots;
    mapping(bytes32 => bytes32) private _recognitionLots;
    mapping(bytes32 => Action) private _actions;
    mapping(bytes32 => bytes32) private _creditFacts;
    mapping(bytes32 => SourceCredit) private _sourceCredits;
    mapping(bytes32 => RootlessReserveContribution) private _rootlessReserveContributions;
    mapping(bytes32 => mapping(SourceRoute => uint256)) private _sourceRouteTotals;
    mapping(bytes32 => mapping(SourceRoute => uint256)) private _rootRouteTotals;

    error OnlyVault();
    error InvalidFact();
    error UnknownRoot();
    error UnknownLot();
    error FactConflict();
    error AlreadyPaid();
    error BudgetExceeded();
    error FinalizeNotLocked();

    event RootCreated(bytes32 indexed rootId, uint256 feeCeiling);
    event SourceLotRecorded(bytes32 indexed lotId, uint256 allowance);
    event CreditRecorded(bytes32 indexed creditId, bytes32 indexed action, uint256 amount, uint8 kind);
    event SourceCreditRouted(
        bytes32 indexed creditId,
        bytes32 indexed lotId,
        bytes32 indexed rootId,
        bytes32 actionId,
        uint256 amount,
        SourceRoute route
    );
    event RootlessReserveContributionRecorded(
        bytes32 indexed contributionId,
        bytes32 indexed lotId,
        bytes32 indexed rootId,
        bytes32 actionId,
        uint256 amount,
        SourceRoute route
    );
    event FinalizeLocked(bytes32 indexed rootId, uint256 amount);
    event ActionPaid(bytes32 indexed action, uint256 baseAmount, uint256 supplementAmount, uint256 quoteVersion);

    constructor(address vault_) {
        if (vault_ == address(0)) revert InvalidFact();
        vault = vault_;
    }

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    function root(bytes32 rootId) external view returns (Root memory) {
        return _roots[rootId];
    }

    function sourceLot(bytes32 lotId) external view returns (SourceLot memory) {
        return _lots[lotId];
    }

    function action(bytes32 rootId, Stage stage, uint256 index) external view returns (Action memory) {
        return _actions[actionKey(rootId, stage, index)];
    }

    function creditFacts(bytes32 creditId) external view returns (bytes32) {
        return _creditFacts[creditId];
    }

    function sourceCredit(bytes32 creditId) external view returns (SourceCredit memory) {
        return _sourceCredits[creditId];
    }

    function rootlessReserveContribution(bytes32 contributionId)
        external
        view
        returns (RootlessReserveContribution memory)
    {
        return _rootlessReserveContributions[contributionId];
    }

    function sourceRouteTotal(bytes32 lotId, SourceRoute route) external view override returns (uint256) {
        return _sourceRouteTotals[lotId][route];
    }

    function rootRouteTotal(bytes32 rootId, SourceRoute route) external view override returns (uint256) {
        return _rootRouteTotals[rootId][route];
    }

    /// @dev Vault is part of the stable identity through this instance binding; quote version is excluded.
    function actionKey(bytes32 rootId, Stage stage, uint256 index) public view override returns (bytes32) {
        return keccak256(abi.encode(vault, rootId, stage, index));
    }

    function createRoot(bytes32 rootId, uint256 feeCeiling, uint256[4] calldata maximums)
        external
        override
        onlyVault
        returns (bool)
    {
        if (rootId == bytes32(0)) revert InvalidFact();
        Root storage r = _roots[rootId];
        if (r.exists) {
            if (r.feeCeiling != feeCeiling) revert FactConflict();
            for (uint256 i; i < 4; ++i) {
                if (r.stageMaximums[i] != maximums[i]) revert FactConflict();
            }
            return false;
        }
        r.exists = true;
        r.feeCeiling = feeCeiling;
        r.stageMaximums = maximums;
        emit RootCreated(rootId, feeCeiling);
        return true;
    }

    function recordSourceLot(
        bytes32 lotId,
        address venue,
        bytes32 recognitionId,
        uint256 grossYield,
        uint64 recognizedAt
    ) external override onlyVault returns (bool) {
        if (lotId == bytes32(0) || venue == address(0) || recognitionId == bytes32(0) || grossYield == 0) {
            revert InvalidFact();
        }
        bytes32 facts = keccak256(abi.encode(vault, venue, recognitionId, grossYield, recognizedAt));
        bytes32 recognitionKey = keccak256(abi.encode(vault, venue, recognitionId));
        bytes32 priorLot = _recognitionLots[recognitionKey];
        if (priorLot != bytes32(0) && priorLot != lotId) revert FactConflict();
        SourceLot storage lot = _lots[lotId];
        if (lot.factsHash != bytes32(0)) {
            if (lot.factsHash != facts) revert FactConflict();
            return false;
        }
        lot.factsHash = facts;
        _recognitionLots[recognitionKey] = lotId;
        lot.allowance = Math.mulDiv(grossYield, 500, 10_000);
        emit SourceLotRecorded(lotId, lot.allowance);
        return true;
    }

    /// @dev This root-bound fact cannot pre-fund the curator's general keeper reserve before work exists.
    function fundSourceCredit(
        bytes32 creditId,
        bytes32 lotId,
        bytes32 rootId,
        Stage stage,
        uint256 index,
        uint256 amount,
        SourceRoute route
    ) external override onlyVault returns (bool) {
        return _fundSourceCredit(creditId, lotId, rootId, stage, index, amount, route);
    }

    function recordRootlessReserveContribution(bytes32 contributionId, bytes32 lotId, uint256 amount)
        external
        override
        onlyVault
        returns (bool)
    {
        SourceLot storage lot = _lots[lotId];
        if (lot.factsHash == bytes32(0)) revert UnknownLot();
        if (amount == 0) revert InvalidFact();
        bytes32 facts =
            keccak256(abi.encode(uint8(3), lotId, bytes32(0), bytes32(0), amount, SourceRoute.CURATOR_RESERVE));
        if (!_newCredit(contributionId, facts)) return false;
        if (amount > lot.allowance - lot.charged) revert BudgetExceeded();
        lot.charged += amount;
        _sourceRouteTotals[lotId][SourceRoute.CURATOR_RESERVE] += amount;
        _rootlessReserveContributions[contributionId] =
            RootlessReserveContribution(lotId, bytes32(0), bytes32(0), amount, SourceRoute.CURATOR_RESERVE, true);
        emit RootlessReserveContributionRecorded(
            contributionId, lotId, bytes32(0), bytes32(0), amount, SourceRoute.CURATOR_RESERVE
        );
        return true;
    }

    function _fundSourceCredit(
        bytes32 creditId,
        bytes32 lotId,
        bytes32 rootId,
        Stage stage,
        uint256 index,
        uint256 amount,
        SourceRoute route
    ) private returns (bool) {
        SourceLot storage lot = _lots[lotId];
        if (lot.factsHash == bytes32(0)) revert UnknownLot();
        bytes32 key = actionKey(rootId, stage, index);
        bytes32 facts = keccak256(abi.encode(uint8(0), lotId, rootId, key, amount, route));
        if (!_newCredit(creditId, facts)) return false;
        Root storage r = _root(rootId);
        if (amount > lot.allowance - lot.charged || amount > r.feeCeiling - r.feeCommitted) {
            revert BudgetExceeded();
        }
        _fundBase(r, key, stage, index, amount);
        lot.charged += amount;
        r.feeCommitted += amount;
        _sourceRouteTotals[lotId][route] += amount;
        _rootRouteTotals[rootId][route] += amount;
        _sourceCredits[creditId] = SourceCredit(lotId, rootId, key, amount, route, true);
        emit SourceCreditRouted(creditId, lotId, rootId, key, amount, route);
        emit CreditRecorded(creditId, key, amount, 0);
        return true;
    }

    function fundVoluntaryBase(bytes32 creditId, bytes32 rootId, Stage stage, uint256 index, uint256 amount)
        external
        override
        onlyVault
        returns (bool)
    {
        bytes32 key = actionKey(rootId, stage, index);
        if (!_newCredit(creditId, keccak256(abi.encode(uint8(1), key, amount)))) return false;
        _fundBase(_root(rootId), key, stage, index, amount);
        emit CreditRecorded(creditId, key, amount, 1);
        return true;
    }

    function fundSupplement(bytes32 creditId, bytes32 rootId, Stage stage, uint256 index, uint256 amount)
        external
        override
        onlyVault
        returns (bool)
    {
        if (amount == 0) revert InvalidFact();
        bytes32 key = actionKey(rootId, stage, index);
        if (!_newCredit(creditId, keccak256(abi.encode(uint8(2), key, amount)))) return false;
        _root(rootId);
        _validIndex(stage, index);
        Action storage a = _actions[key];
        if (a.paid) revert AlreadyPaid();
        a.supplementBudget += amount;
        emit CreditRecorded(creditId, key, amount, 2);
        return true;
    }

    function lockFinalize(bytes32 rootId) external override onlyVault returns (bool) {
        Root storage r = _root(rootId);
        uint256 required = r.stageMaximums[uint8(Stage.FINALIZE)];
        if (required == 0) revert InvalidFact();
        if (r.finalizeLocked) return false;
        Action storage a = _actions[actionKey(rootId, Stage.FINALIZE, 0)];
        if (a.paid || a.baseBudget != required) revert BudgetExceeded();
        r.finalizeLocked = true;
        r.lockedBase = required;
        emit FinalizeLocked(rootId, required);
        return true;
    }

    /// @dev Caller must prove a successful productive transition and enforce its quote/minReward.
    function recordPayment(
        bytes32 rootId,
        Stage stage,
        uint256 index,
        uint256 baseAmount,
        uint256 supplementAmount,
        uint256 quoteVersion
    ) external override onlyVault returns (bool) {
        Root storage r = _root(rootId);
        _validIndex(stage, index);
        bytes32 key = actionKey(rootId, stage, index);
        Action storage a = _actions[key];
        if (a.paid) {
            if (a.baseSpent != baseAmount || a.supplementSpent != supplementAmount || a.quoteVersion != quoteVersion) {
                revert FactConflict();
            }
            return false;
        }
        if (baseAmount > a.baseBudget || supplementAmount > a.supplementBudget) revert BudgetExceeded();
        if (stage == Stage.START && baseAmount + supplementAmount != 0 && !r.finalizeLocked) {
            revert FinalizeNotLocked();
        }
        if (stage == Stage.FINALIZE) {
            if (r.finalizeLocked) {
                r.lockedBase = 0;
                r.finalizeLocked = false;
            }
        }
        a.paid = true;
        a.baseSpent = baseAmount;
        a.supplementSpent = supplementAmount;
        a.quoteVersion = quoteVersion;
        emit ActionPaid(key, baseAmount, supplementAmount, quoteVersion);
        return true;
    }

    function _newCredit(bytes32 id, bytes32 facts) private returns (bool) {
        if (id == bytes32(0)) revert InvalidFact();
        bytes32 prior = _creditFacts[id];
        if (prior != bytes32(0)) {
            if (prior != facts) revert FactConflict();
            return false;
        }
        _creditFacts[id] = facts;
        return true;
    }

    function _root(bytes32 id) private view returns (Root storage r) {
        r = _roots[id];
        if (!r.exists) revert UnknownRoot();
    }

    function _fundBase(Root storage r, bytes32 key, Stage stage, uint256 index, uint256 amount) private {
        _validIndex(stage, index);
        if (amount == 0) revert InvalidFact();
        Action storage a = _actions[key];
        if (a.paid) revert AlreadyPaid();
        if (stage == Stage.FINALIZE && r.finalizeLocked) revert FinalizeNotLocked();
        uint256 maximum = r.stageMaximums[uint8(stage)];
        if (amount > maximum - a.baseBudget) revert BudgetExceeded();
        a.baseBudget += amount;
    }

    function _validIndex(Stage stage, uint256 index) private pure {
        if ((stage == Stage.START || stage == Stage.FINALIZE) ? index != 0 : index == 0) {
            revert InvalidFact();
        }
    }
}
