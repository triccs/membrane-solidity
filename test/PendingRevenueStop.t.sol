// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";

/// @notice Unit tests for `absorbFromPendingRevenue` — the per-tranche revenue
///         stop drain the CDP cascade calls before slashing each tranche's
///         capital (BAD_DEBT_WATERFALL.md revenue stops).
contract PendingRevenueStopTest is Test {
    MembraneToken cdt;
    RevenueDistributor rd;

    address constant OWNER = address(0xA11CE);
    address constant GOV = address(0x600D);
    address constant CDP = address(0xCDC);
    bytes32 constant ASSET = bytes32("WETH");

    function setUp() public {
        cdt = new MembraneToken("Credit", "CDT", address(this));

        RevenueDistributor.RevenueSplit memory split = RevenueDistributor.RevenueSplit({
            disco_ratio: 20e16,
            junior_ratio: 64e16,
            senior_ratio: 16e16,
            reserve_ratio: 0
        });
        // founderRecipient = 0 ⇒ no skim (irrelevant to this drain).
        rd = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), split, address(0), 0);

        // CDP is the sole caller of absorbFromPendingRevenue + recordRevenue.
        vm.prank(OWNER);
        rd.initialize(CDP, address(0), address(0));

        // RevDist burns CDT against bad debt → needs BURNER_ROLE.
        cdt.grantRole(cdt.BURNER_ROLE(), address(rd));
        cdt.grantRole(cdt.MINTER_ROLE(), address(this));
    }

    /// @dev Seed `amount` of pending epoch revenue for ASSET, physically backed
    ///      by CDT held in the distributor (recordRevenue only bumps the counter).
    function _seedPending(uint256 amount) internal {
        cdt.mint(address(rd), amount);
        vm.prank(CDP);
        rd.recordRevenue(ASSET, amount);
    }

    function test_AbsorbPending_BurnsAndDecrements() public {
        _seedPending(1_000e18);
        uint256 supplyBefore = cdt.totalSupply();

        vm.prank(CDP);
        uint256 absorbed = rd.absorbFromPendingRevenue(ASSET, 300e18);

        assertEq(absorbed, 300e18, "absorbed == requested (within pool)");
        assertEq(rd.epochRevenueAccumulation(ASSET), 700e18, "epoch reduced");
        assertEq(cdt.totalSupply(), supplyBefore - 300e18, "CDT burned 1:1");
        assertEq(cdt.balanceOf(address(rd)), 700e18, "balance drops by burn");
    }

    function test_AbsorbPending_ClampsToPendingPool() public {
        _seedPending(500e18);

        vm.prank(CDP);
        uint256 absorbed = rd.absorbFromPendingRevenue(ASSET, 10_000e18); // over-ask

        assertEq(absorbed, 500e18, "clamped to pending");
        assertEq(rd.epochRevenueAccumulation(ASSET), 0, "pool drained");
    }

    function test_AbsorbPending_EmptyPool_NoOp() public {
        vm.prank(CDP);
        uint256 absorbed = rd.absorbFromPendingRevenue(ASSET, 100e18);
        assertEq(absorbed, 0, "nothing to absorb");
    }

    function test_AbsorbPending_OnlyCdp() public {
        _seedPending(100e18);
        vm.expectRevert();
        rd.absorbFromPendingRevenue(ASSET, 50e18); // caller != CDP
    }

    function test_AbsorbPending_PerAssetIsolation() public {
        _seedPending(400e18); // ASSET
        bytes32 other = bytes32("WBTC");
        cdt.mint(address(rd), 900e18);
        vm.prank(CDP);
        rd.recordRevenue(other, 900e18);

        vm.prank(CDP);
        rd.absorbFromPendingRevenue(ASSET, 400e18);

        assertEq(rd.epochRevenueAccumulation(ASSET), 0, "ASSET drained");
        assertEq(rd.epochRevenueAccumulation(other), 900e18, "other untouched");
    }
}
