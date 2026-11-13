// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Q85Fixture} from "../Q85Support.sol";

/// @title  Q85AccrualGas
/// @notice Gas probe for board Q85 (floating debt index), on the REAL wiring
///         fixture. It uses only entrypoints that exist before and after the
///         change, so the SAME file runs on the base and on the fix and the
///         logged numbers are compared. Run with `--isolate` so each
///         top-level call is its own transaction (cold storage, real refunds):
///
///           forge test --match-path test/gas/Q85AccrualGas.t.sol --isolate -vv
///
/// @dev    A MEASUREMENT, not a gate: it asserts nothing about the numbers.
///         Every measured call is a STEADY-STATE call: the same call ran once
///         before it and `pending_interest` stays non-zero, so no measured
///         figure contains a first-write (zero to non-zero) storage cost or
///         a clear-to-zero refund. The measured repay is interest-only.
contract Q85AccrualGasTest is Q85Fixture {
    function _last() internal returns (uint256) {
        return vm.lastCallGas().gasTotalUsed;
    }

    function _steadyState(uint256 pid, string memory tag) internal {
        // warm-up: the first accrual and the first repay write fresh slots.
        // The warm-up repay is interest-only (1e12 wei), so `pending_interest`
        // is non-zero before every measured call at every rate.
        skip(1 days);
        _accrue(ALICE, pid);
        skip(1 days);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, 1e12, WETH);

        skip(1 days);
        _accrue(ALICE, pid);
        emit log_named_uint(string.concat("gas accrue  | ", tag), _last());

        skip(1 days);
        _draw(ALICE, pid, 1e18);
        emit log_named_uint(string.concat("gas draw    | ", tag), _last());

        skip(1 days);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, 1e12, WETH);
        emit log_named_uint(string.concat("gas repay   | ", tag), _last());
    }

    function _churn(uint256 regimes) internal returns (uint256 pid) {
        _wireSource(5e16);
        _setSpeed(0);
        pid = _open(ALICE, 100e18);
        for (uint256 i = 0; i < regimes; ++i) {
            src.setRate(5e16 + i * 1e16);
            _draw(ALICE, pid, 50e18);
            skip(1 hours);
        }
        // hold the rate so the measured draw does not add a regime
        emit log_named_uint(string.concat("segments    | ", vm.toString(regimes), " rate regimes"), _segments(pid));
    }

    function test_Q85_Gas_1Regime() public {
        _steadyState(_churn(1), "1 rate regime");
    }

    function test_Q85_Gas_8Regimes() public {
        _steadyState(_churn(8), "8 rate regimes");
    }

    function test_Q85_Gas_32Regimes() public {
        _steadyState(_churn(32), "32 rate regimes");
    }

    /// @dev No avoidance source wired (the config-fallback destination).
    function test_Q85_Gas_UnwiredSource() public {
        uint256 pid = _open(ALICE, 100e18);
        _draw(ALICE, pid, 50e18);
        _steadyState(pid, "no source wired");
    }
}
