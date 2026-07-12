// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CreditPriceController} from "../contracts/CreditPriceController.sol";
import {ICapController} from "../contracts/interfaces/ICapController.sol";
import {ICDTOracle} from "../contracts/interfaces/ICDTOracle.sol";

/// @notice Mock CapController exposing a settable baseline external-ratio TWAP.
contract MockCapController is ICapController {
    uint256 public baseline;
    bool public activatedFlag;

    function setBaseline(uint256 b) external {
        baseline = b;
        activatedFlag = b > 0;
    }

    function updateOnSwap(uint256, uint256) external {}

    function getCurrentCap() external pure returns (uint256) {
        return 0;
    }

    function getCdtSideAllocation() external pure returns (uint256) {
        return 0;
    }

    function getStateView() external view returns (uint256, uint256, uint256, uint256, bool) {
        return (0, baseline, baseline, block.timestamp, activatedFlag);
    }
}

/// @notice Mock CDT oracle with settable price/ready.
contract MockCdtOracle is ICDTOracle {
    uint256 public price;
    bool public ready;

    function set(uint256 p, bool r) external {
        price = p;
        ready = r;
    }

    function getPrice() external view returns (uint256, bool) {
        return (price, ready);
    }

    function getRawReadings() external pure returns (uint256[] memory) {
        return new uint256[](0);
    }

    function getClampedReadings() external pure returns (uint256[] memory) {
        return new uint256[](0);
    }
}

contract CreditPriceControllerTest is Test {
    CreditPriceController cpc;
    MockCapController cap;
    MockCdtOracle oracle;
    address owner = address(0xB0B);

    uint256 constant UPPER = 105e16; // 1.05
    uint256 constant LOWER = 95e16; // 0.95
    uint256 constant SEED_RP = 1e18; // 1.00

    function setUp() public {
        cap = new MockCapController();
        oracle = new MockCdtOracle();
        cpc = new CreditPriceController(address(cap), owner, UPPER, LOWER, SEED_RP);
        vm.prank(owner);
        cpc.setOracle(address(oracle));
        vm.warp(1_000_000);
    }

    function _activate() internal {
        cap.setBaseline(1e18); // 100% ≥ 30%
        cpc.syncActivation();
    }

    // ----------------------------------------------------------------- wiring

    function test_setOracle_onlyOwner() public {
        CreditPriceController c2 = new CreditPriceController(address(cap), owner, UPPER, LOWER, SEED_RP);
        vm.expectRevert(CreditPriceController.NotOwner.selector);
        c2.setOracle(address(oracle));
    }

    function test_setOracle_oneShot() public {
        vm.prank(owner);
        vm.expectRevert(CreditPriceController.OracleAlreadySet.selector);
        cpc.setOracle(address(oracle));
    }

    function test_badSeed_reverts() public {
        vm.expectRevert(CreditPriceController.BadSeed.selector);
        new CreditPriceController(address(cap), owner, LOWER, UPPER, SEED_RP); // lower>upper
    }

    // ----------------------------------------------------------------- activation

    function test_dormantBelowThreshold() public {
        cap.setBaseline(20e16); // 20% < 30%
        assertFalse(cpc.syncActivation());
        assertFalse(cpc.isActivated());
        assertEq(cpc.getRedemptionRate(), 0);
    }

    function test_activatesAt30() public {
        cap.setBaseline(30e16);
        assertTrue(cpc.syncActivation());
        assertTrue(cpc.isActivated());
    }

    function test_activationLatches_evenIfBaselineDropsLater() public {
        _activate();
        cap.setBaseline(10e16); // drops below 30% later
        assertTrue(cpc.isActivated()); // still latched
    }

    function test_pokeNoOpWhileDormant() public {
        cap.setBaseline(20e16);
        oracle.set(2e18, true);
        vm.warp(block.timestamp + 7 days);
        cpc.poke();
        (uint256 u, uint256 l) = cpc.getBandEdges();
        assertEq(u, UPPER);
        assertEq(l, LOWER);
        assertEq(cpc.redemptionPrice(), SEED_RP);
    }

    // ----------------------------------------------------------------- above ceiling

    function test_aboveCeiling_ceilingUp_redemptionDown_floorFrozen() public {
        _activate();
        oracle.set(2e18, true); // well above ceiling
        vm.warp(block.timestamp + 7 days);
        cpc.poke();

        (uint256 u, uint256 l) = cpc.getBandEdges();
        assertGt(u, UPPER); // ceiling rose
        assertEq(l, LOWER); // floor frozen
        assertLt(cpc.redemptionPrice(), SEED_RP); // redemption fell
        assertEq(cpc.getRedemptionRate(), cpc.REDEMPTION_RATE_CAP()); // capped (huge dev)
    }

    // ----------------------------------------------------------------- below floor

    function test_belowFloor_redemptionUp_floorFrozen_ceilingFrozen() public {
        _activate();
        oracle.set(5e17, true); // 0.50 < floor 0.95
        vm.warp(block.timestamp + 7 days);
        cpc.poke();

        (uint256 u, uint256 l) = cpc.getBandEdges();
        assertEq(u, UPPER); // ceiling untouched
        assertEq(l, LOWER); // floor frozen
        assertGt(cpc.redemptionPrice(), SEED_RP); // redemption rose
    }

    // ----------------------------------------------------------------- within band

    function test_withinBand_noMovement() public {
        _activate();
        oracle.set(1e18, true); // within [0.95, 1.05]
        vm.warp(block.timestamp + 7 days);
        cpc.poke();

        (uint256 u, uint256 l) = cpc.getBandEdges();
        assertEq(u, UPPER);
        assertEq(l, LOWER);
        assertEq(cpc.redemptionPrice(), SEED_RP);
        assertEq(cpc.getRedemptionRate(), 0);
    }

    // ----------------------------------------------------------------- oracle not ready

    function test_oracleNotReady_noMovement() public {
        _activate();
        oracle.set(2e18, false);
        vm.warp(block.timestamp + 7 days);
        cpc.poke();
        (uint256 u,) = cpc.getBandEdges();
        assertEq(u, UPPER);
    }

    // ----------------------------------------------------------------- elapsed bound

    function test_maxElapsedBound() public {
        _activate();
        oracle.set(2e18, true);

        // Controller A poked after exactly 7 days.
        CreditPriceController a = new CreditPriceController(address(cap), owner, UPPER, LOWER, SEED_RP);
        vm.prank(owner);
        a.setOracle(address(oracle));
        uint256 start = block.timestamp;
        vm.warp(start + 7 days);
        a.poke();
        (uint256 uA,) = a.getBandEdges();

        // Controller B poked after 100 days — elapsed clamps to 7 days ⇒ same.
        CreditPriceController b = new CreditPriceController(address(cap), owner, UPPER, LOWER, SEED_RP);
        vm.prank(owner);
        b.setOracle(address(oracle));
        vm.warp(start + 100 days);
        b.poke();
        (uint256 uB,) = b.getBandEdges();

        assertEq(uA, uB);
    }

    // ----------------------------------------------------------------- rails / monotonicity

    function test_ceilingMonotone_andRail() public {
        _activate();
        oracle.set(100e18, true); // extreme, drives ceiling up each poke
        uint256 prev = UPPER;
        for (uint256 i = 0; i < 60; i++) {
            vm.warp(block.timestamp + 7 days);
            cpc.poke();
            (uint256 u,) = cpc.getBandEdges();
            assertGe(u, prev); // monotone non-decreasing
            assertLe(u, cpc.MAX_CEILING()); // rail
            prev = u;
        }
    }

    function test_redemptionRail_neverBelowMin() public {
        _activate();
        oracle.set(100e18, true);
        for (uint256 i = 0; i < 200; i++) {
            vm.warp(block.timestamp + 7 days);
            cpc.poke();
            assertGe(cpc.redemptionPrice(), cpc.MIN_REDEMPTION());
        }
    }

    function test_rateAlwaysAtOrBelowCap() public {
        _activate();
        oracle.set(50e18, true);
        vm.warp(block.timestamp + 7 days);
        cpc.poke();
        assertLe(cpc.getRedemptionRate(), cpc.REDEMPTION_RATE_CAP());
    }

    // ----------------------------------------------------------------- pre-activation valuation continuity

    function test_redemptionPriceSeedsAtPeg() public view {
        assertEq(cpc.getRedemptionPrice(), SEED_RP); // == peg ⇒ no LTV jump at latch
    }

    // ----------------------------------------------------------------- L4 property fuzz

    /// @notice Core controller invariants over arbitrary (price, extRatio, dt)
    ///         in the activated regime.
    function testFuzz_controllerInvariants(uint256 price, uint256 extRatio, uint32 dt) public {
        price = bound(price, 1, 1000e18);
        uint256 er = bound(extRatio, ACTIVATION_RANGE_LO(), 1e18);
        uint256 elapsed = bound(uint256(dt), 0, 60 days);

        cap.setBaseline(er);
        cpc.syncActivation();
        oracle.set(price, true);

        (uint256 u0,) = cpc.getBandEdges();
        uint256 rp0 = cpc.redemptionPrice();
        vm.warp(block.timestamp + elapsed);
        cpc.poke();

        (uint256 u1, uint256 l1) = cpc.getBandEdges();

        // rate ≤ cap
        assertLe(cpc.getRedemptionRate(), cpc.REDEMPTION_RATE_CAP());
        // ceiling monotone non-decreasing + hard rail
        assertGe(u1, u0);
        assertLe(u1, cpc.MAX_CEILING());
        // floor frozen
        assertEq(l1, LOWER);
        // redemption within rails
        assertGe(cpc.redemptionPrice(), cpc.MIN_REDEMPTION());
        assertLe(cpc.redemptionPrice(), cpc.MAX_REDEMPTION());

        if (price > u0) {
            // above ceiling: ceiling cannot fall; redemption cannot rise
            assertLe(cpc.redemptionPrice(), rp0);
        } else if (price < LOWER) {
            // below floor: redemption cannot fall; ceiling frozen
            assertGe(cpc.redemptionPrice(), rp0);
            assertEq(u1, u0);
        } else {
            // within band: no movement at all
            assertEq(u1, u0);
            assertEq(cpc.redemptionPrice(), rp0);
            assertEq(cpc.getRedemptionRate(), 0);
        }
    }

    /// @notice Below the 30% gate the controller never activates or moves,
    ///         regardless of price/time.
    function testFuzz_dormantBelowGate_neverMoves(uint256 price, uint256 extRatio, uint32 dt) public {
        price = bound(price, 1, 1000e18);
        uint256 er = bound(extRatio, 0, ACTIVATION_THRESHOLD_MINUS_1());
        uint256 elapsed = bound(uint256(dt), 0, 60 days);

        cap.setBaseline(er);
        oracle.set(price, true);
        vm.warp(block.timestamp + elapsed);
        cpc.poke();

        (uint256 u, uint256 l) = cpc.getBandEdges();
        assertEq(u, UPPER);
        assertEq(l, LOWER);
        assertEq(cpc.redemptionPrice(), SEED_RP);
        assertFalse(cpc.isActivated());
        assertEq(cpc.getRedemptionRate(), 0);
    }

    function ACTIVATION_RANGE_LO() internal view returns (uint256) {
        return cpc.ACTIVATION_THRESHOLD();
    }

    function ACTIVATION_THRESHOLD_MINUS_1() internal view returns (uint256) {
        return cpc.ACTIVATION_THRESHOLD() - 1;
    }
}
