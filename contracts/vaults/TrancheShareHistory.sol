// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IShareTimeLedger} from "../interfaces/IShareTimeLedger.sol";

/// @title TrancheShareHistory
/// @notice Cloneable, neutral TWAB substrate for one TrancheVault's wrapper
///         shares. It preserves exact exiting-user history and supports O(log n)
///         historical endpoints without embedding unbounded arrays in the vault.
contract TrancheShareHistory is IShareTimeLedger {
    struct Checkpoint {
        uint64 timestamp;
        uint256 value;
        uint256 cumulative;
    }

    address public override vault;
    uint256 public totalShares;
    mapping(address => uint256) public userShares;
    Checkpoint[] internal _totalHistory;
    mapping(address => Checkpoint[]) internal _userHistory;

    error AlreadyInitialized();
    error ZeroAddress();
    error NotVault(address caller);
    error ShareDeltaMismatch(uint256 oldUser, uint256 newUser, uint256 oldTotal, uint256 newTotal);
    error InvalidHistoryWindow(uint256 start, uint256 end, uint256 nowTs);

    function initialize(address vault_) external {
        if (vault != address(0)) revert AlreadyInitialized();
        if (vault_ == address(0)) revert ZeroAddress();
        vault = vault_;
    }

    function onShareSet(address user, uint256 userSharesNow, uint256 totalSharesNow) external override {
        if (msg.sender != vault) revert NotVault(msg.sender);
        if (user == address(0)) revert ZeroAddress();

        uint256 oldUser = userShares[user];
        uint256 oldTotal = totalShares;
        if (oldUser == userSharesNow && oldTotal == totalSharesNow) return;
        bool userIncreased = userSharesNow >= oldUser;
        bool totalIncreased = totalSharesNow >= oldTotal;
        uint256 userDelta = userIncreased ? userSharesNow - oldUser : oldUser - userSharesNow;
        uint256 totalDelta = totalIncreased ? totalSharesNow - oldTotal : oldTotal - totalSharesNow;
        if (userIncreased != totalIncreased || userDelta != totalDelta) {
            revert ShareDeltaMismatch(oldUser, userSharesNow, oldTotal, totalSharesNow);
        }
        _write(_userHistory[user], oldUser, userSharesNow);
        _write(_totalHistory, oldTotal, totalSharesNow);
        userShares[user] = userSharesNow;
        totalShares = totalSharesNow;
    }

    function _write(Checkpoint[] storage history, uint256 oldValue, uint256 newValue) internal {
        uint64 nowTs = uint64(block.timestamp);
        uint256 length = history.length;
        if (length == 0) {
            history.push(Checkpoint(nowTs, newValue, 0));
            return;
        }
        Checkpoint storage last = history[length - 1];
        if (last.timestamp == nowTs) {
            last.value = newValue;
            return;
        }
        uint256 cumulative = last.cumulative + oldValue * (uint256(nowTs) - last.timestamp);
        history.push(Checkpoint(nowTs, newValue, cumulative));
    }

    function _integralAt(Checkpoint[] storage history, uint256 timestamp) internal view returns (uint256) {
        uint256 length = history.length;
        if (length == 0 || timestamp < history[0].timestamp) return 0;
        uint256 low;
        uint256 high = length;
        while (low < high) {
            uint256 mid = (low + high) >> 1;
            if (history[mid].timestamp <= timestamp) low = mid + 1;
            else high = mid;
        }
        Checkpoint storage checkpoint = history[low - 1];
        return checkpoint.cumulative + checkpoint.value * (timestamp - uint256(checkpoint.timestamp));
    }

    function totalShareSeconds(uint256 start, uint256 end) external view override returns (uint256) {
        if (start > end || end > block.timestamp) {
            revert InvalidHistoryWindow(start, end, block.timestamp);
        }
        return _integralAt(_totalHistory, end) - _integralAt(_totalHistory, start);
    }

    function userShareSeconds(address user, uint256 start, uint256 end) external view override returns (uint256) {
        if (start > end || end > block.timestamp) {
            revert InvalidHistoryWindow(start, end, block.timestamp);
        }
        return _integralAt(_userHistory[user], end) - _integralAt(_userHistory[user], start);
    }

    function totalCheckpointCount() external view returns (uint256) {
        return _totalHistory.length;
    }

    function userCheckpointCount(address user) external view returns (uint256) {
        return _userHistory[user].length;
    }

    function userCheckpointAt(address user, uint256 index) external view returns (Checkpoint memory) {
        return _userHistory[user][index];
    }

    function userIntegralAt(address user, uint256 timestamp) external view returns (uint256) {
        return _integralAt(_userHistory[user], timestamp);
    }
}
