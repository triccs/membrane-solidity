// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IFieldGate} from "../src/FieldGate.sol";

/// TEST DOUBLE for the WagerEscrow MECHANICS suites only (bracket math, rake,
/// ties, venue presets, rules pinning, the freeze): every ref resolves to
/// itself, i.e. the pre-2026-10-03 "field any carId" behaviour, so those suites
/// keep racing their engine-direct brains. It is NOT the fielding rule. The
/// real gate (src/FieldGate.sol) runs against the real PocketGP / PetLens /
/// WorldCampaign / CommunityCampaign / Breeding / Genesis stack in
/// test/WagerEscrowFielding.t.sol and in every DeployStack-based suite.
contract OpenFieldGate is IFieldGate {
    function resolve(address, uint256 ref) external pure returns (uint256) {
        return ref;
    }
}
