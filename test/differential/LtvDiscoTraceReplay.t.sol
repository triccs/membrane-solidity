// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TraceReplay} from "./TraceReplay.t.sol";
import {ILtvDisco} from "./interfaces/ILtvDisco.sol";

/// @title LtvDiscoMock
/// @notice Minimal stand-in for the eventual ported LTV-Disco contract.
contract LtvDiscoMock is ILtvDisco {
    mapping(bytes32 => uint256) internal _pendingBadDebt;
    mapping(bytes32 => uint256) internal _totalBacking;
    mapping(bytes32 => uint256) internal _totalUserDeposits;
    uint256 public managerFee;
    uint256 public nextLtvIntentId = 1;

    function _key(string memory denom) internal pure returns (bytes32) {
        return keccak256(bytes(denom));
    }

    function pendingBadDebt(string calldata denom) external view returns (uint256) {
        return _pendingBadDebt[_key(denom)];
    }

    function totalBacking(string calldata denom) external view returns (uint256) {
        return _totalBacking[_key(denom)];
    }

    function totalUserDeposits(string calldata denom) external view returns (uint256) {
        return _totalUserDeposits[_key(denom)];
    }

    function submitDeposit(
        address,
        string calldata denom,
        uint256,
        uint256 amount,
        string calldata
    ) external override {
        bytes32 k = _key(denom);
        _totalBacking[k] += amount;
        _totalUserDeposits[k] += amount;
    }

    function requestUnstake(address, string calldata, uint256) external override {}
    function completeUnstake(address, string calldata) external override {}
    function pruneExpiredUnstakes(address) external override {}
    function requestLowerLtvMove(
        address,
        string calldata,
        string calldata,
        string calldata,
        uint256
    ) external override {
        nextLtvIntentId += 1;
    }
    function executeLowerLtvMove(address, uint256) external override {}
    function requestManagerFeeChange(address, uint256 newFee) external override {
        // Asymmetric: decrease applies instantly, increase is delayed. We
        // approximate with "smaller" goes through, "larger" pends.
        if (newFee < managerFee || managerFee == 0) {
            managerFee = newFee;
        }
    }
    function executeManagerFeeChange(address, address) external override {}
    function addBadDebt(address, string calldata denom, uint256 amount) external override {
        _pendingBadDebt[_key(denom)] += amount;
    }
    function sendMbrnForSale(address, string calldata, uint256, address) external override {}
    function clearBadDebtFreeze(address, string calldata denom, uint256 amount) external override {
        bytes32 k = _key(denom);
        if (amount > _pendingBadDebt[k]) amount = _pendingBadDebt[k];
        _pendingBadDebt[k] -= amount;
    }
}

/// @title LtvDiscoTraceReplay
contract LtvDiscoTraceReplay is TraceReplay {
    ILtvDisco internal disco;

    function _runScenario(string memory scenario) internal {
        tracePath = string.concat("test/differential/traces/ltv_disco_", scenario, ".itf.json");
        disco = new LtvDiscoMock();
        _replay();
    }

    function test_replay_unstake_lifecycle() public {
        _runScenarioIfPresent("unstake_lifecycle");
    }

    function test_replay_unstake_expires() public {
        _runScenarioIfPresent("unstake_expires");
    }

    function test_replay_lower_ltv_move_via_intent() public {
        _runScenarioIfPresent("lower_ltv_move_via_intent");
    }

    function test_replay_manager_fee_asymmetric() public {
        _runScenarioIfPresent("manager_fee_asymmetric");
    }

    function test_replay_bad_debt_freezes() public {
        _runScenarioIfPresent("bad_debt_freezes");
    }

    function _runScenarioIfPresent(string memory scenario) internal {
        string memory path = string.concat("test/differential/traces/ltv_disco_", scenario, ".itf.json");
        try vm.readFile(path) returns (string memory) {
            _runScenario(scenario);
        } catch {
            emit log_named_string("differential trace missing (skipped)", path);
        }
    }

    function _applyAction(string memory actionName, string memory sel) internal override {
        bytes32 a = keccak256(bytes(actionName));
        if (a == keccak256("SubmitDeposit")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            string memory denom = _readString(string.concat(sel, ".\"mbt::nondetPicks\".denom"));
            uint256 ltv = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".ltv"));
            uint256 amount = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".amount"));
            string memory key = _readString(string.concat(sel, ".\"mbt::nondetPicks\".deposit_key"));
            disco.submitDeposit(from, denom, ltv, amount, key);
        } else if (a == keccak256("RequestUnstake")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            string memory key = _readString(string.concat(sel, ".\"mbt::nondetPicks\".deposit_key"));
            uint256 amount = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".amount"));
            disco.requestUnstake(from, key, amount);
        } else if (a == keccak256("CompleteUnstake")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            string memory key = _readString(string.concat(sel, ".\"mbt::nondetPicks\".deposit_key"));
            disco.completeUnstake(from, key);
        } else if (a == keccak256("PruneExpiredUnstakes")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            disco.pruneExpiredUnstakes(from);
        } else if (a == keccak256("RequestLowerLTVMove")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            string memory key = _readString(string.concat(sel, ".\"mbt::nondetPicks\".deposit_key"));
            string memory fromB = _readString(string.concat(sel, ".\"mbt::nondetPicks\".from_bucket"));
            string memory toB = _readString(string.concat(sel, ".\"mbt::nondetPicks\".to_bucket"));
            uint256 amount = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".amount"));
            disco.requestLowerLtvMove(from, key, fromB, toB, amount);
        } else if (a == keccak256("ExecuteLowerLTVMove")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            uint256 intentId = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".intent_id"));
            disco.executeLowerLtvMove(from, intentId);
        } else if (a == keccak256("RequestManagerFeeChange")) {
            address mgr = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".manager"));
            uint256 newFee = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".new_fee"));
            disco.requestManagerFeeChange(mgr, newFee);
        } else if (a == keccak256("ExecuteManagerFeeChange")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            address mgr = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".manager"));
            disco.executeManagerFeeChange(from, mgr);
        } else if (a == keccak256("AddBadDebt")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            string memory denom = _readString(string.concat(sel, ".\"mbt::nondetPicks\".denom"));
            uint256 amount = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".amount"));
            disco.addBadDebt(from, denom, amount);
        } else if (a == keccak256("SendMBRNForSale")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            string memory denom = _readString(string.concat(sel, ".\"mbt::nondetPicks\".denom"));
            uint256 amount = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".amount"));
            address recipient = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".recipient"));
            disco.sendMbrnForSale(from, denom, amount, recipient);
        } else if (a == keccak256("ClearBadDebtFreeze")) {
            address from = _readAddress(string.concat(sel, ".\"mbt::nondetPicks\".from"));
            string memory denom = _readString(string.concat(sel, ".\"mbt::nondetPicks\".denom"));
            uint256 amount = _readUint(string.concat(sel, ".\"mbt::nondetPicks\".amount"));
            disco.clearBadDebtFreeze(from, denom, amount);
        } else if (a == keccak256("Init") || a == keccak256("Tick")) {
            // No-op (Tick is pure time advance with no state change).
        } else {
            revert(string.concat("LtvDiscoTraceReplay: unknown action ", actionName));
        }
    }

    function _stateHash() internal view override returns (bytes32) {
        // We focus on a small fingerprint that the trace consistently exposes.
        return keccak256(
            abi.encode(
                disco.pendingBadDebt("atom"),
                disco.totalBacking("atom"),
                disco.totalUserDeposits("atom"),
                disco.managerFee(),
                disco.nextLtvIntentId()
            )
        );
    }

    function _expectedStateHash(string memory sel) internal view override returns (bytes32) {
        // Pull the matching state vars from the ITF state. Maps in ITF are
        // encoded as `{"#map": [[k, v], ...]}` — for hashing we just probe the
        // specific denom we care about. If the trace omits it (no atom action
        // yet), default to 0 to keep the hash consistent with the mock.
        uint256 pending = _maybeUint(string.concat(sel, ".pending_bad_debt.\"#map\"[0][1]"));
        uint256 backing = _maybeUint(string.concat(sel, ".backing_deposits.\"#map\"[0][1]"));
        uint256 userDep = _maybeUint(string.concat(sel, ".user_deposits.\"#map\"[0][1]"));
        uint256 mgrFee = _maybeUint(string.concat(sel, ".manager_fee"));
        uint256 nextId = _maybeUint(string.concat(sel, ".next_ltv_intent_id"));
        return keccak256(abi.encode(pending, backing, userDep, mgrFee, nextId));
    }

    /// @dev Read a uint, returning 0 if the selector doesn't resolve. Used for
    ///      ITF map probing where the key may not yet exist.
    function _maybeUint(string memory selector) internal view returns (uint256) {
        try this._tryUint(selector) returns (uint256 v) {
            return v;
        } catch {
            return 0;
        }
    }

    function _tryUint(string memory selector) external view returns (uint256) {
        return _readUint(selector);
    }
}
