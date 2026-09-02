// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// SELF-TEST FIXTURE for scripts/check-denom-key-conformance.py.
// NOT COMPILED, NOT DEPLOYED, NOT IMPORTED BY ANYTHING.
//
// This file reproduces the LE-D-16 defect shape verbatim so the gate can prove
// it still detects it. A gate that has silently degraded into a no-op is worse
// than no gate — it reports green forever. `--self-test` asserts this file
// still trips every detection path:
//
//   1. a direct credit-denom identifier      -> recordPendingBadDebt(creditDenom, ..)
//   2. a one-hop alias through a ternary     -> cd = creditDenom == 0 ? "cdt" : creditDenom
//   3. a bare credit-denom string literal    -> assignBadDebt(bytes32("CDT"), ..)
//
// If you change the detector and this file stops failing, the detector is
// broken — do not "fix" it by editing this fixture.

interface ISink {
    function recordPendingBadDebt(bytes32 asset, uint256 amount) external;
    function assignBadDebt(bytes32 asset, uint256 amount) external;
    function queueAuction(bytes32 asset, uint256 residual) external returns (uint256);
}

contract KnownBadMiskey {
    bytes32 public creditDenom;
    ISink public sink;

    // (1) direct credit-denom identifier in a collateral-key position.
    function directMiskey(uint256 badDebt) external {
        sink.recordPendingBadDebt(creditDenom, badDebt);
    }

    // (2) THE ORIGINAL SHAPE: hidden behind a two-letter local alias.
    function aliasedMiskey(uint256 badDebt) external {
        bytes32 cd = creditDenom == bytes32(0) ? bytes32("cdt") : creditDenom;
        sink.recordPendingBadDebt(cd, badDebt);
    }

    // (3) bare funds-denom literal.
    function literalMiskey(uint256 badDebt) external {
        sink.assignBadDebt(bytes32("CDT"), badDebt);
    }

    // CORRECT — a real collateral denom. Must NOT be flagged (guards against a
    // detector that just fails everything).
    function correctKeying(bytes32 asset, uint256 badDebt) external {
        sink.queueAuction(asset, badDebt);
    }
}
