// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TransmuterTest} from "./Transmuter.t.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {LqProfileRegistry} from "../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../contracts/TranchePotAdapter.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

/// @title  Transmuter W6 Stage 2 — LQ virtual-bid toggle + draw path
/// @notice Covers 2a (`toggleLqBid`/`untoggleLqBid`, userTranches bound,
///         HP-49 double-dip, aggregate seed into the real `LqProfileRegistry`)
///         and 2b (`drawForLiquidation` auth + rate-assurance preservation).
contract TransmuterW6Test is TransmuterTest {
    LqProfileRegistry internal reg;
    TranchePotAdapter internal adapter;
    address internal constant CONSUMER = address(0x60D5);

    function setUp() public override {
        super.setUp();
        reg = new LqProfileRegistry(OWNER, GOV);
        adapter = new TranchePotAdapter(address(cdt), address(tr));
        vm.startPrank(OWNER);
        reg.initialize(address(adapter)); // F1 external-pot over the transmuter CDT
        reg.setVirtualSeeder(address(tr)); // the transmuter drives the aggregate seed
        tr.setLqRegistry(address(reg));
        tr.setLiquidationConsumer(CONSUMER);
        vm.stopPrank();
    }

    function _rate(bytes32 asset, bool junior) internal view returns (uint256) {
        (uint256 supply, uint256 staked) = tr.trancheStates(asset, junior);
        if (supply == 0) return 0;
        return (staked * MembraneConstants.DECIMAL_FRACTIONAL) / supply;
    }

    // ---- 2a: toggle / untoggle -------------------------------------------

    function test_toggle_boundedByUserTranches_andDoubleDip() public {
        _enter(ALICE, ASSET, true, 100e18);
        uint256 shares = _juniorShares(ALICE, ASSET);
        assertGt(shares, 0, "alice has junior shares");

        // Elect part of the stake.
        vm.prank(ALICE);
        tr.toggleLqBid(ASSET, true, 60e18, 1);
        assertEq(tr.lqElected(ALICE, ASSET, true, 1), 60e18, "elected tier 1");
        assertEq(tr.lqElectedTotal(ALICE, ASSET, true), 60e18, "elected total");

        // HP-49 double-dip: the stake did NOT move.
        assertEq(_juniorShares(ALICE, ASSET), shares, "stake stays in the tranche");
        // Aggregate virtual depth reached the registry.
        assertEq(reg.beliefOf(ASSET, 1), 60e18, "registry aggregate depth");

        // Bound: electing beyond the remaining stake reverts.
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(Transmuter.LqBidExceedsStake.selector, uint256(60e18 + 50e18), shares)
        );
        tr.toggleLqBid(ASSET, true, 50e18, 2);

        // Exactly up to the bound is allowed (electing across a different tier).
        vm.prank(ALICE);
        tr.toggleLqBid(ASSET, true, shares - 60e18, 2);
        assertEq(tr.lqElectedTotal(ALICE, ASSET, true), shares, "elected total == full stake");
        assertEq(reg.beliefOf(ASSET, 2), shares - 60e18, "tier-2 slot depth");
    }

    function test_untoggle_deflatesAndBounds() public {
        _enter(ALICE, ASSET, true, 100e18);
        vm.prank(ALICE);
        tr.toggleLqBid(ASSET, true, 60e18, 1);

        vm.prank(ALICE);
        tr.untoggleLqBid(ASSET, true, 20e18, 1);
        assertEq(tr.lqElected(ALICE, ASSET, true, 1), 40e18, "elected reduced");
        assertEq(tr.lqElectedTotal(ALICE, ASSET, true), 40e18, "total reduced");
        assertEq(reg.beliefOf(ASSET, 1), 40e18, "aggregate depth deflated");

        // Over-retraction reverts.
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(Transmuter.LqBidUnderflow.selector, uint256(41e18), uint256(40e18))
        );
        tr.untoggleLqBid(ASSET, true, 41e18, 1);
    }

    function test_toggle_aggregatesAcrossUsers() public {
        _enter(ALICE, ASSET, true, 100e18);
        _enter(BOB, ASSET, true, 100e18);

        vm.prank(ALICE);
        tr.toggleLqBid(ASSET, true, 30e18, 1);
        vm.prank(BOB);
        tr.toggleLqBid(ASSET, true, 45e18, 1);

        // F2: both users fold into ONE aggregate (asset, tier) profile.
        assertEq(reg.beliefOf(ASSET, 1), 75e18, "aggregate across users");
        assertEq(reg.slotRegistryLength(ASSET, 1), 1, "single aggregate profile");
    }

    function test_toggle_revertsWhenRegistryUnwired() public {
        // Fresh transmuter with no lqRegistry wired.
        Transmuter.TConfig memory cfg = _defaultConfig();
        Transmuter t2 = new Transmuter(OWNER, GOV, cfg, cdt, paired);
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.NotWired.selector);
        t2.toggleLqBid(ASSET, true, 1e18, 1);
    }

    // ---- 2b: drawForLiquidation ------------------------------------------

    function test_draw_authOnlyConsumer() public {
        _enter(ALICE, ASSET, false, 100e18);

        vm.prank(address(0xBAD));
        vm.expectRevert(Transmuter.NotLiquidationConsumer.selector);
        tr.drawForLiquidation(ASSET, false, 10e18);
    }

    function test_draw_revertsWhenConsumerUnwired() public {
        Transmuter.TConfig memory cfg = _defaultConfig();
        Transmuter t2 = new Transmuter(OWNER, GOV, cfg, cdt, paired);
        vm.prank(CONSUMER);
        vm.expectRevert(Transmuter.NotWired.selector);
        t2.drawForLiquidation(ASSET, false, 1e18);
    }

    function test_draw_movesCdt_andPreservesRate() public {
        _enter(ALICE, ASSET, false, 100e18);
        uint256 rateBefore = _rate(ASSET, false);
        (uint256 supBefore, uint256 stakedBefore) = tr.trancheStates(ASSET, false);
        uint256 trBalBefore = cdt.balanceOf(address(tr));

        vm.prank(CONSUMER);
        tr.drawForLiquidation(ASSET, false, 10e18);

        // CDT physically moved to the consumer.
        assertEq(cdt.balanceOf(CONSUMER), 10e18, "consumer received CDT");
        assertEq(cdt.balanceOf(address(tr)), trBalBefore - 10e18, "pot drained by draw");

        // RATE-NEUTRAL: the tranche ledger is untouched, so the share rate is
        // preserved (rate-assurance holds; HP-49 double-dip — no user is slashed).
        (uint256 supAfter, uint256 stakedAfter) = tr.trancheStates(ASSET, false);
        assertEq(supAfter, supBefore, "supply untouched");
        assertEq(stakedAfter, stakedBefore, "staked untouched");
        assertEq(_rate(ASSET, false), rateBefore, "share rate preserved");
    }

    function test_draw_zeroReverts() public {
        vm.prank(CONSUMER);
        vm.expectRevert(Transmuter.ZeroAmount.selector);
        tr.drawForLiquidation(ASSET, false, 0);
    }
}
