// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CreditPriceController} from "../contracts/CreditPriceController.sol";
import {ICapController} from "../contracts/interfaces/ICapController.sol";
import {ICDTOracle} from "../contracts/interfaces/ICDTOracle.sol";

/// @notice L7 kill-test set for CreditPriceController. FAST + DETERMINISTIC
///         (no fuzz, no long loops) so the mutation campaign scopes to this
///         file alone — no timeouts, every branch and rail driven to its exact
///         boundary. Expected values are recomputed with CORRECT arithmetic so
///         AOR mutants diverge and are caught by assertEq.
contract MockCap is ICapController {
    uint256 internal b;
    bool internal act;

    function setB(uint256 x) external {
        b = x;
        act = x > 0;
    }

    function updateOnSwap(uint256, uint256) external {}

    function getCurrentCap() external pure returns (uint256) {
        return 0;
    }

    function getCdtSideAllocation() external pure returns (uint256) {
        return 0;
    }

    function getStateView() external view returns (uint256, uint256, uint256, uint256, bool) {
        return (0, b, b, block.timestamp, act);
    }
}

contract MockOracle is ICDTOracle {
    uint256 internal p;
    bool internal r;

    function set(uint256 _p, bool _r) external {
        p = _p;
        r = _r;
    }

    function getPrice() external view returns (uint256, bool) {
        return (p, r);
    }

    function getRawReadings() external pure returns (uint256[] memory) {
        return new uint256[](0);
    }

    function getClampedReadings() external pure returns (uint256[] memory) {
        return new uint256[](0);
    }
}

contract CreditPriceControllerKillTest is Test {
    MockCap cap;
    MockOracle oracle;
    address owner = address(0xB0B);

    uint256 constant ONE = 1e18;
    uint256 constant CAP = 15e16;
    uint256 constant MAX_CEILING = 10e18;
    uint256 constant MIN_REDEMPTION = 1e17;
    uint256 constant MAX_REDEMPTION = 10e18;
    uint256 constant MAX_ELAPSED = 7 days;
    uint256 constant SECONDS_PER_YEAR = 31_536_000;
    uint256 constant THRESHOLD = 30e16;

    function setUp() public {
        cap = new MockCap();
        oracle = new MockOracle();
        vm.warp(1_000_000);
    }

    function _deploy(uint256 upper, uint256 lower, uint256 rp) internal returns (CreditPriceController c) {
        c = new CreditPriceController(address(cap), owner, upper, lower, rp);
        vm.prank(owner);
        c.setOracle(address(oracle));
    }

    // Correct-arithmetic mirror of the above-ceiling branch.
    function _expAbove(uint256 upper, uint256 rp, uint256 price, uint256 er, uint256 elapsed)
        internal
        pure
        returns (uint256 newUpper, uint256 newRp, uint256 rate)
    {
        uint256 devRate = (price - upper) * ONE / upper;
        rate = devRate * er / ONE;
        if (rate > CAP) rate = CAP;
        uint256 delta = rate * elapsed / SECONDS_PER_YEAR;
        newUpper = upper + upper * delta / ONE;
        if (newUpper > MAX_CEILING) newUpper = MAX_CEILING;
        uint256 down = rp * delta / ONE;
        newRp = rp > down ? rp - down : 0;
        if (newRp < MIN_REDEMPTION) newRp = MIN_REDEMPTION;
    }

    function _expBelow(uint256 lower, uint256 rp, uint256 price, uint256 er, uint256 elapsed)
        internal
        pure
        returns (uint256 newRp, uint256 rate)
    {
        uint256 devRate = (lower - price) * ONE / lower;
        rate = devRate * er / ONE;
        if (rate > CAP) rate = CAP;
        uint256 delta = rate * elapsed / SECONDS_PER_YEAR;
        newRp = rp + rp * delta / ONE;
        if (newRp > MAX_REDEMPTION) newRp = MAX_REDEMPTION;
    }

    // ----------------------------------------------------------------- above ceiling

    function test_kill_aboveCeiling_subCap_exact() public {
        CreditPriceController c = _deploy(2e18, 1e18, ONE);
        cap.setB(5e17); // 50% ⇒ activated, extRatio 0.5
        oracle.set(21e17, true); // 2.1 > ceiling 2.0
        vm.warp(block.timestamp + 7 days);
        c.poke();

        (uint256 eU, uint256 eRp, uint256 eRate) = _expAbove(2e18, ONE, 21e17, 5e17, 7 days);
        assertEq(c.upperBand(), eU);
        assertEq(c.redemptionPrice(), eRp);
        assertEq(c.lowerBand(), 1e18); // floor frozen
        assertEq(c.getRedemptionRate(), eRate);
        assertLt(eRate, CAP); // genuinely sub-cap
        // ceiling not railed; redemption not floored ⇒ kills the != / > rail mutants
        assertLt(c.upperBand(), MAX_CEILING);
        assertTrue(c.upperBand() != MAX_CEILING);
        assertGt(c.redemptionPrice(), MIN_REDEMPTION);
        assertTrue(c.redemptionPrice() != MIN_REDEMPTION);
    }

    function test_kill_aboveCeiling_rateCapped_exact() public {
        CreditPriceController c = _deploy(2e18, 1e18, ONE);
        cap.setB(ONE); // 100%
        oracle.set(100e18, true);
        vm.warp(block.timestamp + 7 days);
        c.poke();

        (uint256 eU, uint256 eRp, uint256 eRate) = _expAbove(2e18, ONE, 100e18, ONE, 7 days);
        assertEq(eRate, CAP); // capped
        assertEq(c.getRedemptionRate(), CAP);
        assertEq(c.upperBand(), eU);
        assertEq(c.redemptionPrice(), eRp);
    }

    function test_kill_ceiling_rail() public {
        CreditPriceController c = _deploy(MAX_CEILING, 1e18, ONE);
        cap.setB(ONE);
        oracle.set(100e18, true);
        vm.warp(block.timestamp + 7 days);
        c.poke();
        assertEq(c.upperBand(), MAX_CEILING); // clamped at rail
    }

    function test_kill_minRedemption_rail() public {
        CreditPriceController c = _deploy(2e18, 1e18, MIN_REDEMPTION + 1e12);
        cap.setB(ONE);
        oracle.set(100e18, true); // big down move
        vm.warp(block.timestamp + 7 days);
        c.poke();
        assertEq(c.redemptionPrice(), MIN_REDEMPTION); // clamped at floor rail
    }

    // ----------------------------------------------------------------- below floor

    function test_kill_belowFloor_exact() public {
        CreditPriceController c = _deploy(2e18, 1e18, ONE);
        cap.setB(5e17);
        oracle.set(9e17, true); // 0.9 < floor 1.0
        vm.warp(block.timestamp + 7 days);
        c.poke();

        (uint256 eRp, uint256 eRate) = _expBelow(1e18, ONE, 9e17, 5e17, 7 days);
        assertEq(c.redemptionPrice(), eRp);
        assertEq(c.getRedemptionRate(), eRate);
        assertEq(c.upperBand(), 2e18); // ceiling frozen
        assertEq(c.lowerBand(), 1e18); // floor frozen
        assertLt(c.redemptionPrice(), MAX_REDEMPTION);
        assertTrue(c.redemptionPrice() != MAX_REDEMPTION);
    }

    /// @notice Floor/price chosen so `lowerBand - price` != `lowerBand % price`
    ///         (2e18 % 0.5e18 == 0, but 2e18 - 0.5e18 == 1.5e18). Kills the AOR
    ///         `-`→`%` mutant on the below-floor devRate, which the 1e18/0.9e18
    ///         case can't (there `%` and `-` coincide at 0.1e18).
    function test_kill_belowFloor_modVsSub_distinct() public {
        CreditPriceController c = _deploy(3e18, 2e18, ONE);
        cap.setB(ONE); // 100%
        oracle.set(5e17, true); // 0.5 < floor 2.0; 2e18 % 0.5e18 == 0
        vm.warp(block.timestamp + 7 days);
        c.poke();

        (uint256 eRp,) = _expBelow(2e18, ONE, 5e17, ONE, 7 days);
        assertEq(c.redemptionPrice(), eRp); // exact rise; mutant (% ⇒ devRate 0) gives no move
        assertGt(c.redemptionPrice(), ONE); // mutant would leave it at peg
    }

    function test_kill_maxRedemption_rail() public {
        CreditPriceController c = _deploy(2e18, 1e18, MAX_REDEMPTION);
        cap.setB(ONE);
        oracle.set(5e17, true); // below floor ⇒ redemption rises past MAX
        vm.warp(block.timestamp + 7 days);
        c.poke();
        assertEq(c.redemptionPrice(), MAX_REDEMPTION); // clamped at rail
    }

    // ----------------------------------------------------------------- exact boundaries

    function test_kill_priceEqUpper_noMove() public {
        CreditPriceController c = _deploy(2e18, 1e18, ONE);
        cap.setB(ONE);
        oracle.set(2e18, true); // == ceiling ⇒ NOT above (strict >)
        vm.warp(block.timestamp + 7 days);
        c.poke();
        assertEq(c.upperBand(), 2e18);
        assertEq(c.redemptionPrice(), ONE);
        assertEq(c.getRedemptionRate(), 0);
    }

    function test_kill_priceEqLower_noMove() public {
        CreditPriceController c = _deploy(2e18, 1e18, ONE);
        cap.setB(ONE);
        oracle.set(1e18, true); // == floor ⇒ NOT below (strict <)
        vm.warp(block.timestamp + 7 days);
        c.poke();
        assertEq(c.upperBand(), 2e18);
        assertEq(c.redemptionPrice(), ONE);
        assertEq(c.getRedemptionRate(), 0);
    }

    function test_kill_withinBand_noMove() public {
        CreditPriceController c = _deploy(2e18, 1e18, ONE);
        cap.setB(ONE);
        oracle.set(15e17, true); // 1.5 ∈ (1.0, 2.0)
        vm.warp(block.timestamp + 7 days);
        c.poke();
        assertEq(c.upperBand(), 2e18);
        assertEq(c.redemptionPrice(), ONE);
        assertEq(c.getRedemptionRate(), 0);
    }

    // ----------------------------------------------------------------- elapsed

    function test_kill_elapsedSmall_exact() public {
        CreditPriceController c = _deploy(2e18, 1e18, ONE);
        cap.setB(5e17);
        oracle.set(21e17, true);
        vm.warp(block.timestamp + 1 days); // < MAX_ELAPSED ⇒ no clamp
        c.poke();
        (uint256 eU,,) = _expAbove(2e18, ONE, 21e17, 5e17, 1 days);
        assertEq(c.upperBand(), eU); // distinguishes elapsed = (ts - last), not (ts + last)
    }

    function test_kill_elapsedBound() public {
        // 7-day and 100-day pokes from the same start clamp to MAX_ELAPSED ⇒ equal.
        CreditPriceController a = _deploy(2e18, 1e18, ONE);
        CreditPriceController b = _deploy(2e18, 1e18, ONE);
        cap.setB(ONE);
        oracle.set(100e18, true);
        uint256 start = block.timestamp;
        vm.warp(start + 7 days);
        a.poke();
        vm.warp(start + 100 days);
        b.poke();
        assertEq(a.upperBand(), b.upperBand());
        // and the clamped result equals an explicit MAX_ELAPSED computation
        (uint256 eU,,) = _expAbove(2e18, ONE, 100e18, ONE, MAX_ELAPSED);
        assertEq(a.upperBand(), eU);
    }

    // ----------------------------------------------------------------- activation

    function test_kill_activation_exactBoundary() public {
        CreditPriceController c = _deploy(2e18, 1e18, ONE);
        cap.setB(THRESHOLD); // exactly 30%
        assertTrue(c.syncActivation()); // kills >= → >
        assertTrue(c.isActivated());

        CreditPriceController c2 = _deploy(2e18, 1e18, ONE);
        cap.setB(THRESHOLD - 1);
        assertFalse(c2.syncActivation());
        assertFalse(c2.isActivated());
    }

    function test_kill_dormant_noMove() public {
        CreditPriceController c = _deploy(2e18, 1e18, ONE);
        cap.setB(20e16); // 20% < 30%
        oracle.set(100e18, true);
        vm.warp(block.timestamp + 7 days);
        c.poke();
        assertEq(c.upperBand(), 2e18);
        assertEq(c.redemptionPrice(), ONE);
        assertEq(c.getRedemptionRate(), 0);
        assertFalse(c.isActivated());
    }

    function test_kill_oracleNotReady_noMove() public {
        CreditPriceController c = _deploy(2e18, 1e18, ONE);
        cap.setB(ONE);
        oracle.set(100e18, false); // not ready
        vm.warp(block.timestamp + 7 days);
        c.poke();
        assertEq(c.upperBand(), 2e18);
        assertEq(c.redemptionPrice(), ONE);
    }

    // ----------------------------------------------------------------- constructor seed validation

    function test_kill_seed_lowerZero_reverts() public {
        vm.expectRevert(CreditPriceController.BadSeed.selector);
        new CreditPriceController(address(cap), owner, 2e18, 0, ONE);
    }

    function test_kill_seed_lowerGtUpper_reverts() public {
        vm.expectRevert(CreditPriceController.BadSeed.selector);
        new CreditPriceController(address(cap), owner, 1e18, 2e18, ONE); // upper<lower
    }

    function test_kill_seed_upperGtMaxCeiling_reverts() public {
        vm.expectRevert(CreditPriceController.BadSeed.selector);
        new CreditPriceController(address(cap), owner, MAX_CEILING + 1, 1e18, ONE);
    }

    function test_kill_seed_redemptionBelowMin_reverts() public {
        vm.expectRevert(CreditPriceController.BadSeed.selector);
        new CreditPriceController(address(cap), owner, 2e18, 1e18, MIN_REDEMPTION - 1);
    }

    function test_kill_seed_redemptionAboveMax_reverts() public {
        vm.expectRevert(CreditPriceController.BadSeed.selector);
        new CreditPriceController(address(cap), owner, 2e18, 1e18, MAX_REDEMPTION + 1);
    }

    /// @notice Zero-address guard: each address checked independently. Kills the
    ///         `cap==0 || owner==0` → `&&` LOR mutant (which would only revert
    ///         when BOTH are zero, letting a single zero address through).
    function test_kill_ctor_zeroCap_reverts() public {
        vm.expectRevert(CreditPriceController.ZeroAddress.selector);
        new CreditPriceController(address(0), owner, 2e18, 1e18, ONE);
    }

    function test_kill_ctor_zeroOwner_reverts() public {
        vm.expectRevert(CreditPriceController.ZeroAddress.selector);
        new CreditPriceController(address(cap), address(0), 2e18, 1e18, ONE);
    }

    function test_kill_seed_valid_ok() public {
        // boundary-valid seeds must NOT revert (kills >/>= flips that over-reject)
        CreditPriceController c = _deploy(MAX_CEILING, 1, MIN_REDEMPTION);
        assertEq(c.upperBand(), MAX_CEILING);
        CreditPriceController c2 = _deploy(2e18, 1e18, MAX_REDEMPTION);
        assertEq(c2.redemptionPrice(), MAX_REDEMPTION);
    }

    // ----------------------------------------------------------------- wiring

    function test_kill_setOracle_onlyOwner_oneShot() public {
        CreditPriceController c = new CreditPriceController(address(cap), owner, 2e18, 1e18, ONE);
        vm.expectRevert(CreditPriceController.NotOwner.selector);
        c.setOracle(address(oracle));
        vm.prank(owner);
        c.setOracle(address(oracle));
        vm.prank(owner);
        vm.expectRevert(CreditPriceController.OracleAlreadySet.selector);
        c.setOracle(address(oracle));
    }
}
