// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CdpTest} from "./Cdp.t.sol";
import {MockMeasuredPrincipalAllocator} from "./CarrySpine.t.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {MembraneMath} from "../contracts/lib/Math.sol";

contract MockStressIndex {
    uint256 public cum;
    bool public down;

    function setCum(uint256 c) external {
        cum = c;
    }

    function setDown(bool d) external {
        down = d;
    }

    function checkpoint() external view returns (uint256) {
        require(!down, "index down");
        return cum;
    }

    function cumulativeNow() external view returns (uint256) {
        return cum;
    }
}

/// @notice R16 no-lag surcharge: the CDP charges uncovered principal ×
///         Δ(∫ s dt) / YEAR at every accrual, on EXISTING debt, never on
///         deployed (covered) principal, never back-charged.
contract CdpStressSurchargeTest is CdpTest {
    MockMeasuredPrincipalAllocator internal allocator;
    MockStressIndex internal idx;

    uint256 internal constant COLLAT = 1000e18;
    uint256 internal constant PRINCIPAL = 100e18;
    uint256 internal constant WINDOW = 30 days;
    address internal constant VENUE = address(0xCA771);
    // 50% annual surcharge held for one window.
    uint256 internal constant D_CUM = 0.5e18 * WINDOW;

    function setUp() public override {
        super.setUp();
        idx = new MockStressIndex();
        vm.prank(OWNER);
        cdp.setStressController(address(idx));
    }

    /// Wired per-test: inherited CdpTest cases wire their own allocator.
    function _wireAllocator() internal {
        allocator = new MockMeasuredPrincipalAllocator();
        vm.prank(OWNER);
        cdp.setCuratorAllocator(address(allocator));
        allocator.setCdp(cdp);
    }

    function _pending(uint256 pid) internal view returns (uint256 pi) {
        (,, pi,,,) = cdp.position(pid);
    }

    function _open(address user) internal returns (uint256 pid) {
        pid = _depositAtom(user, COLLAT);
        vm.prank(user);
        cdp.increaseDebt(pid, ATOM, PRINCIPAL);
    }

    function _expected(uint256 uncovered, uint256 dCum) internal pure returns (uint256) {
        return MembraneMath.mulRatio(uncovered, dCum, 1e18 * MembraneMath.SECONDS_PER_YEAR);
    }

    /// Returns the interest of one plain window (no stress) as the baseline.
    function _plainWindow(uint256 pid, address user) internal returns (uint256 w) {
        uint256 before = _pending(pid);
        skip(WINDOW);
        cdp.accrue(user, _idArr(pid));
        w = _pending(pid) - before;
    }

    function test_existingUndeployedDebt_paysFromIndex() public {
        uint256 pid = _open(ALICE);
        uint256 plain = _plainWindow(pid, ALICE);
        idx.setCum(idx.cum() + D_CUM);
        uint256 before = _pending(pid);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 got = _pending(pid) - before - plain;
        assertGt(got, 0);
        assertEq(got, _expected(PRINCIPAL, D_CUM), "surcharge = principal x dCum / YEAR");
    }

    /// The snapshot is taken when debt is opened, so stress in the very first
    /// window after borrowing is charged (not silently skipped).
    function test_firstWindowAfterBorrow_charged() public {
        uint256 pid = _open(ALICE);
        uint256 baseline = _open(BOB);
        idx.setCum(D_CUM);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        cdp.accrue(BOB, _idArr(baseline));
        assertEq(_pending(pid), _pending(baseline), "same terms, same charge");
        assertGe(_pending(pid), _expected(PRINCIPAL, D_CUM), "first window surcharge skipped");
    }

    function test_coveredPrincipal_paysNoSurcharge() public {
        _wireAllocator();
        uint256 pid = _open(ALICE);
        allocator.bind(pid, ALICE, VENUE, PRINCIPAL * 2);
        _plainWindow(pid, ALICE); // warms the coverage snapshot (cold = charged)
        idx.setCum(idx.cum() + D_CUM);
        uint256 before = _pending(pid);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid), before, "deployed debt pays neither interest nor surcharge");
    }

    function test_partialCoverage_surchargeOnUncoveredOnly() public {
        _wireAllocator();
        uint256 pid = _open(ALICE);
        allocator.bind(pid, ALICE, VENUE, PRINCIPAL / 4);
        _plainWindow(pid, ALICE);
        uint256 plain = _plainWindow(pid, ALICE); // warm, 3/4 interest
        idx.setCum(idx.cum() + D_CUM);
        uint256 before = _pending(pid);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid) - before - plain, _expected(PRINCIPAL * 3 / 4, D_CUM));
    }

    function test_newDebt_notBackCharged() public {
        idx.setCum(10 * D_CUM); // stress that predates the position
        uint256 pid = _open(ALICE);
        uint256 baseline = _open(BOB);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        cdp.accrue(BOB, _idArr(baseline));
        assertEq(_pending(pid), _pending(baseline));
        // Neither pays the 10-window history: one plain window only.
        assertLt(_pending(pid), _expected(PRINCIPAL, D_CUM), "history back-charged");
    }

    function test_reverting_index_chargesNothing_thenCatchesUp() public {
        idx.setCum(5 * D_CUM); // non-zero history: a lost or reset snapshot is visible
        uint256 pid = _open(ALICE);
        uint256 plain = _plainWindow(pid, ALICE);
        idx.setCum(idx.cum() + D_CUM);
        idx.setDown(true);
        uint256 before = _pending(pid);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid) - before, plain, "down index: interest only, accrual not blocked");
        idx.setDown(false);
        before = _pending(pid);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid) - before - plain, _expected(PRINCIPAL, D_CUM), "missed window charged later");
    }

    function test_setStressController_ownerOnly_setOnce() public {
        Cdp fresh = cdp;
        vm.expectRevert();
        fresh.setStressController(address(1));
        vm.prank(OWNER);
        vm.expectRevert(Cdp.StressControllerAlreadyWired.selector);
        fresh.setStressController(address(idx));
    }
}
