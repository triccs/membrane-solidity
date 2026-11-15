// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

/// @notice TEST-ONLY state machine for the settled anti-reset properties of
///         the seven-day free-cost grace. `key` is deliberately opaque: this
///         model does not select or recommend a production source identity.
contract TestOnlyGraceClockModel {
    uint64 internal constant GRACE = 7 days;

    mapping(bytes32 => uint64) public graceExpiry;
    mapping(bytes32 => uint256) public liveExposure;

    function draw(bytes32 key, uint256 amount) external {
        require(amount != 0, "zero draw");
        if (graceExpiry[key] == 0) graceExpiry[key] = uint64(block.timestamp) + GRACE;
        liveExposure[key] += amount;
    }

    function retire(bytes32 key, uint256 amount) external {
        uint256 exposure = liveExposure[key];
        require(amount <= exposure, "over-retire");
        liveExposure[key] = exposure - amount;
    }

    function isFree(bytes32 key) external view returns (bool) {
        uint64 expiry = graceExpiry[key];
        return expiry != 0 && block.timestamp < expiry;
    }
}

/// @title  GraceSourceAttributionHarness
/// @notice Candidate-model harness for the unresolved draw-source identity.
///
///         Current authenticated production facts stop on opposite sides of
///         the missing attribution seam:
///         - Transmuter `drawnOf` / `retiredOf` / `redeemedOf` and the carry
///           ledger exposure checkpoints are CuratorVault-wide.
///         - CuratorCarryLedger venue basis and receipts use the wrapper
///           address supplied by CuratorVault.
///         - DeploymentVault variants expose inner venues through unrelated
///           getters (`venue`, `pool`, `yVault`, `sUsde`), with no common
///           authenticated canonical-source identity.
///
///         The scenario labels below express only relationships needed to
///         falsify naive keys. They are not a proposed onchain mapping.
contract GraceSourceAttributionHarnessTest is Test {
    uint256 internal constant T0 = 30 days;

    address internal constant VAULT_A = address(0xA001);
    address internal constant VAULT_B = address(0xB001);
    address internal constant WRAPPER_A = address(0xA101);
    address internal constant WRAPPER_ALIAS = address(0xA102);
    address internal constant VENUE_A = address(0xA201);
    address internal constant VENUE_REPLACEMENT = address(0xA202);
    address internal constant CURATOR_A = address(0xA301);
    address internal constant CURATOR_SUCCESSOR = address(0xA302);

    bytes32 internal constant RELATIONSHIP_A = keccak256("test-only relationship A");

    TestOnlyGraceClockModel internal clock;

    function setUp() public {
        vm.warp(T0);
        clock = new TestOnlyGraceClockModel();
    }

    /// @notice The clock behavior that every identity candidate must preserve:
    ///         top-ups, partial/full retirement, and redraw never restamp it.
    function test_CandidateInvariant_FirstDrawTopUpRetireAndRedrawKeepOneExpiry() public {
        clock.draw(RELATIONSHIP_A, 100);
        uint64 fixedExpiry = clock.graceExpiry(RELATIONSHIP_A);
        assertEq(fixedExpiry, T0 + 7 days, "first draw stamps one fixed expiry");

        vm.warp(T0 + 1 days);
        clock.draw(RELATIONSHIP_A, 50);
        assertEq(clock.graceExpiry(RELATIONSHIP_A), fixedExpiry, "top-up reset grace");

        vm.warp(T0 + 2 days);
        clock.retire(RELATIONSHIP_A, 80);
        assertEq(clock.graceExpiry(RELATIONSHIP_A), fixedExpiry, "partial retire reset grace");

        vm.warp(T0 + 3 days);
        clock.retire(RELATIONSHIP_A, 70);
        assertEq(clock.liveExposure(RELATIONSHIP_A), 0, "precondition: fully retired");
        assertEq(clock.graceExpiry(RELATIONSHIP_A), fixedExpiry, "full retire erased grace");

        vm.warp(T0 + 4 days);
        clock.draw(RELATIONSHIP_A, 10);
        assertEq(clock.graceExpiry(RELATIONSHIP_A), fixedExpiry, "redraw reset grace");
        assertTrue(clock.isFree(RELATIONSHIP_A), "redraw should receive only remaining time");

        vm.warp(T0 + 8 days);
        clock.retire(RELATIONSHIP_A, 10);
        clock.draw(RELATIONSHIP_A, 1);
        assertEq(clock.graceExpiry(RELATIONSHIP_A), fixedExpiry, "post-expiry redraw reopened grace");
        assertFalse(clock.isFree(RELATIONSHIP_A), "draw after expiry must accrue immediately");
    }

    /// @notice Vault-wide is too coarse: two independent source relationships
    ///         inside one CuratorVault silently share the first source's clock.
    function test_CandidateVaultWideKey_IncorrectlySharesIndependentSources() public {
        bytes32 key = _vaultKey(VAULT_A);
        clock.draw(key, 100); // source relationship A
        uint64 sourceAExpiry = clock.graceExpiry(key);

        vm.warp(T0 + 6 days);
        clock.draw(key, 100); // independent source relationship B in same vault
        uint64 independentSourceBExpiry = uint64(block.timestamp + 7 days);

        assertEq(clock.graceExpiry(key), sourceAExpiry, "precondition: vault key shares one slot");
        assertLt(sourceAExpiry, independentSourceBExpiry, "vault key did not collapse independent grace");
    }

    /// @notice Wrapper address is too fine: a second admitted wrapper over the
    ///         same inner source obtains a fresh slot and restarts the clock.
    function test_CandidateWrapperKey_AliasIncorrectlyRestartsSameRelationship() public {
        bytes32 originalKey = _wrapperKey(WRAPPER_A);
        clock.draw(originalKey, 100);
        uint64 fixedExpiry = clock.graceExpiry(originalKey);

        vm.warp(T0 + 6 days);
        bytes32 aliasKey = _wrapperKey(WRAPPER_ALIAS);
        clock.draw(aliasKey, 1);

        assertGt(clock.graceExpiry(aliasKey), fixedExpiry, "wrapper alias did not restart grace");
        assertTrue(clock.isFree(aliasKey), "alias starts a new seven-day window");
    }

    /// @notice Venue address is too fine across a replacement: replacing the
    ///         adapter/venue address for the same relationship restarts grace.
    function test_CandidateVenueKey_ReplacementIncorrectlyRestartsSameRelationship() public {
        bytes32 originalKey = _venueKey(VENUE_A);
        clock.draw(originalKey, 100);
        uint64 fixedExpiry = clock.graceExpiry(originalKey);

        vm.warp(T0 + 6 days);
        bytes32 replacementKey = _venueKey(VENUE_REPLACEMENT);
        clock.draw(replacementKey, 1);

        assertGt(clock.graceExpiry(replacementKey), fixedExpiry, "replacement venue did not reset grace");
    }

    /// @notice Venue address alone is also too coarse across vaults: the same
    ///         venue can back distinct vault/source relationships.
    function test_CandidateVenueKey_IncorrectlySharesAcrossVaultRelationships() public {
        bytes32 venueOnlyKey = _venueKey(VENUE_A);
        clock.draw(venueOnlyKey, 100); // VAULT_A relationship
        uint64 vaultAExpiry = clock.graceExpiry(venueOnlyKey);

        vm.warp(T0 + 6 days);
        clock.draw(venueOnlyKey, 100); // VAULT_B relationship, same venue
        uint64 independentVaultBExpiry = uint64(block.timestamp + 7 days);

        assertEq(clock.graceExpiry(venueOnlyKey), vaultAExpiry, "precondition: venue key shares one slot");
        assertLt(vaultAExpiry, independentVaultBExpiry, "venue key did not collapse vault relationships");
    }

    /// @notice Curator address is too fine under succession: the obligation's
    ///         clock survives a curator change, while this key restarts it.
    function test_CandidateCuratorKey_SuccessionIncorrectlyRestartsSameRelationship() public {
        bytes32 incumbentKey = _curatorKey(CURATOR_A);
        clock.draw(incumbentKey, 100);
        uint64 fixedExpiry = clock.graceExpiry(incumbentKey);

        vm.warp(T0 + 6 days);
        bytes32 successorKey = _curatorKey(CURATOR_SUCCESSOR);
        clock.draw(successorKey, 1);

        assertGt(clock.graceExpiry(successorKey), fixedExpiry, "curator succession did not reset grace");
    }

    /// @notice Curator address alone is also too coarse: one curator may run
    ///         independent relationships whose clocks must not be merged.
    function test_CandidateCuratorKey_IncorrectlySharesIndependentRelationships() public {
        bytes32 curatorOnlyKey = _curatorKey(CURATOR_A);
        clock.draw(curatorOnlyKey, 100); // VAULT_A/source A
        uint64 relationshipAExpiry = clock.graceExpiry(curatorOnlyKey);

        vm.warp(T0 + 6 days);
        clock.draw(curatorOnlyKey, 100); // VAULT_B/source B, same curator
        uint64 independentRelationshipBExpiry = uint64(block.timestamp + 7 days);

        assertEq(clock.graceExpiry(curatorOnlyKey), relationshipAExpiry, "precondition: curator key shares slot");
        assertLt(
            relationshipAExpiry,
            independentRelationshipBExpiry,
            "curator key did not collapse independent relationships"
        );
    }

    /// @notice Candidate-gap proof: even with the obvious conservation and
    ///         principal bounds, current vault-wide exposure plus per-wrapper
    ///         principal admits multiple incompatible draw allocations.
    function test_CandidateGap_CurrentFactsCannotAuthenticateDrawToSourceAllocation() public pure {
        uint256 vaultWideExposure = 100;
        uint256 wrapperAPrincipal = 100;
        uint256 wrapperBPrincipal = 100;

        // Both allocations fit every currently available aggregate bound.
        assertTrue(_consistent(vaultWideExposure, wrapperAPrincipal, wrapperBPrincipal, 100, 0));
        assertTrue(_consistent(vaultWideExposure, wrapperAPrincipal, wrapperBPrincipal, 0, 100));
        assertNotEq(
            keccak256(abi.encode(uint256(100), uint256(0))),
            keccak256(abi.encode(uint256(0), uint256(100))),
            "candidate allocations unexpectedly identical"
        );
    }

    function _consistent(
        uint256 totalExposure,
        uint256 principalA,
        uint256 principalB,
        uint256 allocatedA,
        uint256 allocatedB
    ) private pure returns (bool) {
        return allocatedA + allocatedB == totalExposure && allocatedA <= principalA && allocatedB <= principalB;
    }

    function _vaultKey(address vault) private pure returns (bytes32) {
        return keccak256(abi.encode("vault", vault));
    }

    function _wrapperKey(address wrapper) private pure returns (bytes32) {
        return keccak256(abi.encode("wrapper", wrapper));
    }

    function _venueKey(address venue) private pure returns (bytes32) {
        return keccak256(abi.encode("venue", venue));
    }

    function _curatorKey(address curator) private pure returns (bytes32) {
        return keccak256(abi.encode("curator", curator));
    }
}
