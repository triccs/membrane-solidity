// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";

/// @notice REMEDIATION (Stream 1 / Phase O): tests for Collateral.maybeOnboard
///         semantics — Disco-only auth, idempotent on subsequent calls,
///         window-end re-verified, route is record-only.
contract MaybeOnboardTest is Test {
    Collateral internal col;
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant MOCK_DISCO = address(0xD15C0);
    address internal constant BOB = address(0x2222);
    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant OSMO = bytes32("OSMO");

    function setUp() public {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        col = new Collateral(OWNER, GOV, genesis);
        // Phase O Stream 3.A — fold setLtvDiscoContract into `initialize`.
        vm.prank(OWNER);
        col.initialize(address(0), MOCK_DISCO);
    }

    function _route() internal pure returns (V3PoolSelector.Route memory route) {
        route.pools = new address[](1);
        route.fees = new uint24[](1);
        route.zeroForOne = new bool[](1);
        route.length = 1;
    }

    function test_MaybeOnboard_FirstCallRegisters() public {
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(MOCK_DISCO);
        col.maybeOnboard(OSMO, _route(), 3e17, we);
        assertTrue(col.assetExists(OSMO));
        (,,,,, uint64 windowEnd,) = col.assets(OSMO);
        assertEq(windowEnd, we);
    }

    function test_MaybeOnboard_SecondCallIsNoOp() public {
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(MOCK_DISCO);
        col.maybeOnboard(OSMO, _route(), 3e17, we);

        // Warp into the window so the window-end check would mismatch if
        // the function tried to re-stamp. We expect it to silently no-op.
        vm.warp(block.timestamp + 1 days);
        uint64 differentWe = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(MOCK_DISCO);
        col.maybeOnboard(OSMO, _route(), 4e17, differentWe);

        // Original windowEnd should be untouched.
        (,,,,, uint64 windowEnd,) = col.assets(OSMO);
        assertEq(windowEnd, we);
    }

    function test_MaybeOnboard_NonDiscoCallerReverts() public {
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(BOB);
        vm.expectRevert(Collateral.NotLtvDisco.selector);
        col.maybeOnboard(OSMO, _route(), 3e17, we);
    }

    function test_MaybeOnboard_WindowEndMismatchReverts() public {
        // Disco-supplied windowEnd that does NOT equal `now + 90 days` is
        // rejected — prevents a compromised Disco from stamping a year.
        // Pre-compute values OUTSIDE the prank, then prank once and call.
        uint64 wrong = uint64(block.timestamp + 365 days);
        uint64 expected = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        V3PoolSelector.Route memory route = _route();
        vm.prank(MOCK_DISCO);
        vm.expectRevert(
            abi.encodeWithSelector(Collateral.WindowEndMismatch.selector, wrong, expected)
        );
        col.maybeOnboard(OSMO, route, 3e17, wrong);
    }

    function test_MaybeOnboard_StampsLtvAndWindow() public {
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(MOCK_DISCO);
        col.maybeOnboard(OSMO, _route(), 25e16, we);

        // In-window: returns temp_ltv = 25%.
        assertEq(col.currentMaxLTV(OSMO), 25e16);

        // Out-of-window: Disco oracle is unset, falls back to temp_ltv.
        vm.warp(block.timestamp + col.ONBOARDING_WINDOW_DURATION() + 1);
        assertEq(col.currentMaxLTV(OSMO), 25e16);
    }
}
