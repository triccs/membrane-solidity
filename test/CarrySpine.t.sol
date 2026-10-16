// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CdpFixture, MockTransmuterPegSwap} from "./Cdp.t.sol";
import {CS3Fixture} from "./CS3Fixture.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
import {MembraneMath} from "../contracts/lib/Math.sol";

/// @dev Test double for the CuratorAllocator measured-principal/callback
///      surface. It never asks a vault to self-report economic coverage.
contract MockMeasuredPrincipalAllocator {
    enum Mode { Normal, Revert, GasBomb }

    Cdp public cdp;
    Mode public mode;
    mapping(address => mapping(address => uint256)) internal _principal;

    function setCdp(Cdp cdp_) external {
        cdp = cdp_;
    }

    function setMode(Mode mode_) external { mode = mode_; }

    function principalOf(address user, address venue) external view returns (uint256) {
        if (mode == Mode.Revert) revert("principalOf: hostile");
        if (mode == Mode.GasBomb) {
            uint256 x = 1;
            for (uint256 i = 0;; ++i) {
                x = uint256(keccak256(abi.encode(x, i)));
                if (x == 0) return x;
            }
        }
        return _principal[user][venue];
    }

    function bind(uint256 positionId, address user, address venue, uint256 principal) external {
        _principal[user][venue] = principal;
        cdp.bindCuratorAllocation(positionId, user, venue, user);
    }

    function sync(uint256 positionId, address user, address venue, uint256 principal) external {
        _principal[user][venue] = principal;
        cdp.syncCuratorPrincipal(positionId, user, venue);
    }
}

/// @notice Carry rate-accounting regressions after allocator-measured
///         auto-binding replaced vault/factory-authored coverage authority.
contract CarrySpineTest is CdpFixture {
    MockMeasuredPrincipalAllocator internal allocator;

    uint256 internal constant COLLAT = 1000e18;
    uint256 internal constant PRINCIPAL = 100e18;
    uint256 internal constant WINDOW = 30 days;
    address internal constant VENUE = address(0xCA771);

    event CoverageApplied(uint256 indexed positionId, uint256 coverage, uint256 principalDebt);

    function setUp() public override {
        super.setUp();
        allocator = new MockMeasuredPrincipalAllocator();
        vm.prank(OWNER);
        cdp.setCuratorAllocator(address(allocator));
        allocator.setCdp(cdp);
    }

    function _pending(uint256 pid) internal view returns (uint256 pi) {
        (,, pi,,,) = cdp.position(pid);
    }

    function _openBorrower(address user) internal returns (uint256 pid) {
        pid = _depositAtom(user, COLLAT);
        vm.prank(user);
        cdp.increaseDebt(pid, ATOM, PRINCIPAL);
    }

    function _openCovered(address user, uint256 principal) internal returns (uint256 pid) {
        pid = _openBorrower(user);
        allocator.bind(pid, user, VENUE, principal);
    }

    function test_fullCoverage_zeroSecondWindow_firstWindowCharged() public {
        uint256 covered = _openCovered(ALICE, PRINCIPAL * 2);
        uint256 baseline = _openBorrower(BOB);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(covered));
        cdp.accrue(BOB, _idArr(baseline));
        uint256 firstWindow = _pending(covered);
        assertGt(firstWindow, 0, "cold snapshot must charge");
        assertEq(firstWindow, _pending(baseline), "cold snapshot must match baseline");

        skip(WINDOW);
        vm.expectEmit(true, false, false, true, address(cdp));
        emit CoverageApplied(covered, PRINCIPAL * 2, PRINCIPAL);
        cdp.accrue(ALICE, _idArr(covered));
        cdp.accrue(BOB, _idArr(baseline));
        assertEq(_pending(covered), firstWindow, "fully covered steady window accrued");
        assertEq(_pending(baseline), firstWindow * 2, "baseline stopped accruing");
    }

    function test_partialCoverage_halfPrincipal_halfInterest() public {
        uint256 covered = _openCovered(ALICE, PRINCIPAL / 2);
        uint256 baseline = _openBorrower(BOB);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(covered));
        cdp.accrue(BOB, _idArr(baseline));
        uint256 coveredFirst = _pending(covered);
        uint256 baselineFirst = _pending(baseline);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(covered));
        cdp.accrue(BOB, _idArr(baseline));
        uint256 coveredDelta = _pending(covered) - coveredFirst;
        uint256 baselineDelta = _pending(baseline) - baselineFirst;
        assertApproxEqAbs(coveredDelta, baselineDelta / 2, 1, "half coverage charge mismatch");
    }

    function test_lateCoverage_doesNotEraseElapsedInterest() public {
        uint256 covered = _openBorrower(ALICE);
        uint256 baseline = _openBorrower(BOB);

        skip(WINDOW);
        allocator.bind(covered, ALICE, VENUE, PRINCIPAL);
        cdp.accrue(ALICE, _idArr(covered));
        cdp.accrue(BOB, _idArr(baseline));
        assertEq(_pending(covered), _pending(baseline), "late bind erased elapsed interest");
    }

    function test_principalDrop_chargesDropWindowInFull() public {
        uint256 pid = _openCovered(ALICE, PRINCIPAL);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 firstWindow = _pending(pid);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid), firstWindow, "steady covered window accrued");

        allocator.sync(pid, ALICE, VENUE, 0);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid) - firstWindow, firstWindow, "drop window not fully charged");
        assertEq(cdp.deployedToLength(pid), 0, "zero principal left recall pointer");
    }

    function test_revertingAllocatorPrincipal_treatedAsZero_noDoS() public {
        uint256 pid = _openCovered(ALICE, PRINCIPAL * 2);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 firstWindow = _pending(pid);

        allocator.setMode(MockMeasuredPrincipalAllocator.Mode.Revert);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(
            _pending(pid) - firstWindow,
            firstWindow,
            "reverting allocator amount source did not fail to charge side"
        );
    }

    function test_gasBombAllocatorPrincipal_isCappedAndTreatedAsZero() public {
        uint256 pid = _openCovered(ALICE, PRINCIPAL * 2);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 firstWindow = _pending(pid);

        allocator.setMode(MockMeasuredPrincipalAllocator.Mode.GasBomb);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(
            _pending(pid) - firstWindow,
            firstWindow,
            "gas-bomb allocator amount source did not fail to charge side"
        );
    }

    function test_borrowerRegistrationSelectors_areAbsent() public {
        uint256 pid = _openBorrower(ALICE);
        vm.prank(ALICE);
        (bool registered,) = address(cdp).call(
            abi.encodeWithSignature(
                "registerDeploymentVenue(uint256,address,uint256)", pid, VENUE, PRINCIPAL
            )
        );
        assertFalse(registered, "borrower register selector remains callable");

        vm.prank(ALICE);
        (bool deregistered,) = address(cdp).call(
            abi.encodeWithSignature("deregisterDeploymentVenue(uint256,address)", pid, VENUE)
        );
        assertFalse(deregistered, "borrower deregister selector remains callable");
    }

    function test_allocatorBinding_isSinglePositionUntilPrincipalIsZero() public {
        uint256 pid1 = _openBorrower(ALICE);
        uint256 pid2 = _openBorrower(ALICE);
        allocator.bind(pid1, ALICE, VENUE, PRINCIPAL);

        vm.expectRevert(
            abi.encodeWithSelector(Cdp.PositionBindingClaimed.selector, ALICE, VENUE, pid1)
        );
        allocator.bind(pid2, ALICE, VENUE, PRINCIPAL);

        allocator.sync(pid1, ALICE, VENUE, 0);
        allocator.bind(pid2, ALICE, VENUE, PRINCIPAL);
        assertEq(cdp.venueCoverageClaimedBy(ALICE, VENUE), pid2, "binding did not move after zero");
    }

    function test_pegPool_isAlsoZeroRated() public {
        uint256 pid = _depositAtom(ALICE, COLLAT);
        MockTransmuterPegSwap peg = new MockTransmuterPegSwap();
        vm.prank(OWNER);
        cdp.setTransmuterForPeg(address(peg));
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, PRINCIPAL, true);
        allocator.bind(pid, ALICE, VENUE, PRINCIPAL);

        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 firstWindow = _pending(pid);
        assertGt(firstWindow, 0, "cold peg window must charge");
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid), firstWindow, "covered peg pool accrued");
    }

    function testFuzz_coverageDiscount_noNegativeCarry(uint256 covSeed, uint256 warpSeed)
        public
    {
        uint256 covHi = bound(covSeed, 0, 2 * PRINCIPAL);
        uint256 covLo = covHi / 2;
        uint256 window = bound(warpSeed, 1 hours, 365 days);

        uint256 pidHi = _openBorrower(ALICE);
        if (covHi != 0) allocator.bind(pidHi, ALICE, VENUE, covHi);
        uint256 pidLo = _openBorrower(BOB);
        if (covLo != 0) allocator.bind(pidLo, BOB, VENUE, covLo);
        uint256 pidBase = _openBorrower(LIQ);

        skip(window);
        cdp.accrue(ALICE, _idArr(pidHi));
        cdp.accrue(BOB, _idArr(pidLo));
        cdp.accrue(LIQ, _idArr(pidBase));
        uint256 hi1 = _pending(pidHi);
        uint256 lo1 = _pending(pidLo);
        uint256 base1 = _pending(pidBase);
        assertEq(hi1, base1, "warm-up window undiscounted");
        assertEq(lo1, base1, "warm-up window undiscounted");

        skip(window);
        cdp.accrue(ALICE, _idArr(pidHi));
        cdp.accrue(BOB, _idArr(pidLo));
        cdp.accrue(LIQ, _idArr(pidBase));
        uint256 dHi = _pending(pidHi) - hi1;
        uint256 dLo = _pending(pidLo) - lo1;
        uint256 dBase = _pending(pidBase) - base1;

        assertGt(dBase, 0, "baseline window accrues");
        assertLe(dHi, dBase, "coverage increased the charge");
        assertLe(dLo, dBase, "coverage increased the charge");
        assertLe(dHi, dLo, "charge is not monotone in coverage");
        if (covHi >= PRINCIPAL) {
            assertEq(dHi, 0, "full coverage must zero the interest charge");
        } else {
            assertEq(
                dHi,
                MembraneMath.mulRatio(dBase, PRINCIPAL - covHi, PRINCIPAL),
                "high-coverage charge is not the uncovered fraction"
            );
        }
        if (covLo < PRINCIPAL) {
            assertEq(
                dLo,
                MembraneMath.mulRatio(dBase, PRINCIPAL - covLo, PRINCIPAL),
                "low-coverage charge is not the uncovered fraction"
            );
        }
    }
}

/// @notice R4 exit regression through the production CuratorAllocator and a
///         real CuratorVault. The vault settles the elapsed covered window
///         before its share burn causes the allocator to reduce principal.
contract CarrySpineWithdrawPokeTest is CS3Fixture {
    CuratorVault internal vault;

    uint256 internal constant COLLAT = 1000e18;
    uint256 internal constant DEBT = 100e18;
    uint256 internal constant WINDOW = 30 days;

    function setUp() public override {
        super.setUp();
        vault = _newCuratorVault(address(pairedTok), bytes32("carry-poke"));
        vm.startPrank(OWNER);
        vault.setCdpContract(address(cdp));
        vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(OWNER);
        vault.renounceOwnership();
        registry.list(address(vault));
    }

    function _fundRequiredPairedBond(uint256 amount) internal {
        CuratorBondEscrow escrow = CuratorBondEscrow(cvFactory.bondEscrowOf(address(vault)));
        // This fixture's paired token has 18 decimals, so its native deposit
        // amount is already canonical AUM; no all-decimal conversion is claimed.
        uint256 required = escrow.requiredBondForAum(registry.trackedAum(address(vault)) + amount);
        uint256 backed = escrow.backedBond();
        if (backed < required) {
            uint256 shortfall = required - backed;
            _mintPaired(CURATOR, shortfall);
            uint256 beforeBalance = pairedTok.balanceOf(address(escrow));
            vm.startPrank(CURATOR);
            pairedTok.approve(address(escrow), shortfall);
            escrow.contribute(shortfall);
            vm.stopPrank();
            assertEq(
                pairedTok.balanceOf(address(escrow)) - beforeBalance, shortfall, "physical paired coverage contribution"
            );
        }
        assertGe(escrow.backedBond(), required, "real paired coverage established");
    }

    function _openCoveredReal(address user, uint256 amount) internal returns (uint256 pid) {
        pid = _openPositionWithDebt(user, COLLAT, DEBT);
        _fundRequiredPairedBond(amount);
        _mintPaired(user, amount);
        vm.startPrank(user);
        IERC20(address(pairedTok)).approve(address(curatorAllocator), amount);
        curatorAllocator.allocate(pid, address(vault), amount);
        vm.stopPrank();
        assertEq(cdp.venueCoverageClaimedBy(user, address(vault)), pid);
    }

    function test_legacyAllocateRequiresPositionOnceCdpIsWired() public {
        _mintPaired(ALICE, DEBT);
        vm.startPrank(ALICE);
        pairedTok.approve(address(curatorAllocator), DEBT);
        vm.expectRevert(CuratorAllocator.PositionIdRequired.selector);
        curatorAllocator.allocate(address(vault), DEBT);
        vm.stopPrank();
    }

    function test_R4_redeemPokesAccrual_windowNotRetroCharged() public {
        uint256 pid = _openCoveredReal(ALICE, 4 * DEBT);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 firstWindow = _pending(pid);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid), firstWindow, "covered window accrued");

        skip(WINDOW);
        uint256 shares = vault.balanceOf(ALICE);
        vm.prank(ALICE);
        vault.redeem(shares, ALICE, ALICE);
        uint256 afterExit = _pending(pid);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(afterExit, firstWindow, "redeem retro-charged covered time");
        assertEq(_pending(pid), afterExit, "redeem left an unaccrued window");
    }

    function test_R4_withdrawPokesAccrual_windowNotRetroCharged() public {
        uint256 pid = _openCoveredReal(ALICE, 4 * DEBT);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));
        uint256 firstWindow = _pending(pid);

        skip(WINDOW);
        uint256 maxAssets = vault.maxWithdraw(ALICE);
        vm.prank(ALICE);
        vault.withdraw(maxAssets, ALICE, ALICE);
        uint256 afterExit = _pending(pid);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(afterExit, firstWindow, "withdraw retro-charged covered time");
        assertEq(_pending(pid), afterExit, "withdraw left an unaccrued window");
    }

    function test_R4_pokeIsBestEffort_neverBlocksWithdrawal() public {
        uint256 pid = _openCoveredReal(BOB, 4 * DEBT);
        skip(WINDOW);
        cdp.accrue(BOB, _idArr(pid));
        skip(WINDOW);
        vm.mockCallRevert(
            address(cdp), abi.encodeWithSelector(Cdp.accrue.selector), "accrue exploded"
        );
        uint256 bobBefore = pairedTok.balanceOf(BOB);
        uint256 bobShares = vault.balanceOf(BOB);
        vm.prank(BOB);
        vault.redeem(bobShares, BOB, BOB);
        assertGt(pairedTok.balanceOf(BOB), bobBefore, "reverting poke blocked exit");
        vm.clearMockedCalls();
    }

    function testFuzz_R4_exitLeavesNoUnaccruedWindow(
        uint256 elapsedSeed,
        uint256 fracSeed,
        bool useRedeem
    ) public {
        uint256 elapsed = bound(elapsedSeed, 1 hours, 180 days);
        uint256 fraction = bound(fracSeed, 1, 100);
        uint256 pid = _openCoveredReal(ALICE, DEBT / 2);
        skip(WINDOW);
        cdp.accrue(ALICE, _idArr(pid));

        skip(elapsed);
        uint256 shares = (vault.balanceOf(ALICE) * fraction) / 100;
        if (shares == 0) shares = 1;
        vm.startPrank(ALICE);
        if (useRedeem) {
            vault.redeem(shares, ALICE, ALICE);
        } else {
            uint256 assets = vault.previewRedeem(shares);
            if (assets == 0) assets = 1;
            vault.withdraw(assets, ALICE, ALICE);
        }
        vm.stopPrank();

        uint256 pendingAfterExit = _pending(pid);
        cdp.accrue(ALICE, _idArr(pid));
        assertEq(_pending(pid), pendingAfterExit, "exit left an unaccrued covered window");
    }
}
