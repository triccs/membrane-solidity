// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {RotationStrategist} from "../contracts/vaults/rulevaults/RotationStrategist.sol";
import {RuleVaultLens} from "../contracts/lens/RuleVaultLens.sol";
import {
    MockToken,
    MockVenue,
    MockRegistry,
    MockDrawTracker,
    MockEngine,
    MockCdpEngineSource
} from "./CuratorVault.t.sol";
import {AllowAllDeploymentVaultProvenance, deployCuratorIncentiveFacet} from "./mocks/MockDeploymentVaultProvenance.sol";

/// @title  RotationStrategist (W7 Template 1) — deployment-rotation rule vault
/// @notice The strategist is the CuratorVault's ALLOCATOR; the CuratorVault core
///         is UNCHANGED. Tests: rotate shifts toward the higher realized-yield
///         venue within caps; cadence guard; permissionless crank; zero
///         discretion (no owner/setter); performance view.
contract RotationStrategistTest is Test {
    MockToken internal cdt;
    MockRegistry internal registry;
    MockDrawTracker internal drawTracker;
    CuratorAllocator internal protocolAllocator;

    CuratorVault internal vault; // CDT-denominated instance
    MockVenue internal venueA;
    MockVenue internal venueB;
    RotationStrategist internal strat;

    address internal constant OWNER = address(0xA11CE);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALICE = address(0x1111);
    address internal constant RANDO = address(0x3333);
    address internal constant REVDIST = address(0xDDDD);

    uint256 internal constant TL = 1 days;
    uint64 internal constant CADENCE = 6 hours;
    uint256 internal constant MAX_SHIFT_BPS = 2000; // 20% per crank

    RuleVaultLens internal rlens;

    function setUp() public {
        rlens = new RuleVaultLens();
        vm.warp(30 days);
        cdt = new MockToken("CDT", "CDT");
        registry = new MockRegistry();
        MockToken paired = new MockToken("USDC", "USDC");
        registry.setCdt(address(cdt));
        registry.setRevenueDistributor(REVDIST);
        protocolAllocator = new CuratorAllocator(registry, address(cdt), address(paired));
        registry.setCuratorAllocator(address(protocolAllocator));
        drawTracker = new MockDrawTracker(cdt, paired);
        registry.setTransmuter(address(drawTracker));

        vault = new CuratorVault(
            CuratorVault.CoreParams({
                owner: OWNER,
                asset: address(cdt),
                name: "cvCDT",
                symbol: "cvCDT",
                cdt: address(cdt),
                registry: address(registry),
                drawTracker: address(drawTracker),
                revenueDistributor: REVDIST,
                timelock: TL,
                bufferTargetWad: 0
            }),
            address(new AllowAllDeploymentVaultProvenance()),
            deployCuratorIncentiveFacet()
        );

        venueA = new MockVenue(IERC20(address(cdt)));
        venueB = new MockVenue(IERC20(address(cdt)));

        vm.startPrank(OWNER);
        vault.setCurator(CURATOR);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();

        // Caps: raise both (timelocked), then split routing by lowering A.
        vm.startPrank(CURATOR);
        vault.submitCap(address(venueA), 1_000_000e18);
        vault.submitCap(address(venueB), 1_000_000e18);
        vm.stopPrank();
        vm.warp(block.timestamp + TL);
        vault.acceptCap(address(venueA));
        vault.acceptCap(address(venueB));

        // Deploy the strategist over the (empty) venue set and wire it as the
        // vault's SOLE allocator — the role collapse.
        address[] memory venues = new address[](2);
        venues[0] = address(venueA);
        venues[1] = address(venueB);
        strat = new RotationStrategist(vault, venues, CADENCE, MAX_SHIFT_BPS);

        vm.prank(OWNER);
        vault.setIsAllocator(address(strat), true);

        // Bootstrap the supply queue via the permissionless strategist crank.
        strat.syncSupplyQueue();

        cdt.mint(ALICE, 10_000_000e18);
    }

    // ---------------- helpers ----------------

    function _deposit(address user, uint256 amount) internal {
        vm.startPrank(user);
        cdt.approve(address(protocolAllocator), amount);
        protocolAllocator.allocate(address(vault), amount);
        vm.stopPrank();
    }

    function _accrue(MockVenue venue, uint256 amount) internal {
        cdt.mint(address(this), amount);
        cdt.approve(address(venue), amount);
        venue.accrueYield(amount);
    }

    function _posA() internal view returns (uint256) {
        return venueA.convertToAssets(venueA.balanceOf(address(vault)));
    }

    function _posB() internal view returns (uint256) {
        return venueB.convertToAssets(venueB.balanceOf(address(vault)));
    }

    /// @dev Deposit split across both venues so each carries a live position.
    function _seedBothVenues() internal {
        // Lower A to 100 (immediate) so a 200 deposit overflows 100 into B.
        vm.prank(CURATOR);
        vault.submitCap(address(venueA), 100e18);
        _deposit(ALICE, 200e18);
        assertEq(_posA(), 100e18, "A seeded to cap");
        assertEq(_posB(), 100e18, "B took overflow");
        // Restore A's cap headroom (immediate is only for LOWER; RAISE is
        // timelocked — submit + warp + accept).
        vm.prank(CURATOR);
        vault.submitCap(address(venueA), 1_000_000e18);
        vm.warp(block.timestamp + TL);
        vault.acceptCap(address(venueA));
    }

    // ================================================================
    // Rotation shifts toward the higher realized-yield venue
    // ================================================================

    function test_rotate_shiftsTowardHigherYieldVenue() public {
        _seedBothVenues();

        // B out-earns A over the interval: +20 vs +2 CDT.
        _accrue(venueA, 2e18);
        _accrue(venueB, 20e18);

        uint256 aBefore = _posA();
        uint256 bBefore = _posB();

        vm.warp(block.timestamp + CADENCE);
        vm.prank(RANDO); // permissionless
        strat.rotate();

        // Capital shifted A → B (toward the higher realized yield).
        assertLt(_posA(), aBefore, "worst (A) position decreased");
        assertGt(_posB(), bBefore, "best (B) position increased");
        assertEq(strat.rotateCount(), 1, "one rotation recorded");

        // The move is bounded by maxShiftBps of total deployed.
        uint256 total = aBefore + bBefore;
        uint256 moved = aBefore - _posA();
        assertApproxEqAbs(moved, (total * MAX_SHIFT_BPS) / 1e4, 1, "bounded shift");
        // Net-zero: total deployed is preserved by the reallocation.
        assertApproxEqAbs(_posA() + _posB(), total, 2, "net-zero preserved");
    }

    // ================================================================
    // Cadence guard
    // ================================================================

    function test_rotate_cadenceGuard() public {
        // Immediately after construction (< cadence elapsed): the inception
        // guard reverts before any vault interaction.
        vm.expectRevert();
        strat.rotate();

        _seedBothVenues(); // warps +TL (> cadence) to accept the raised cap
        _accrue(venueA, 2e18);
        _accrue(venueB, 20e18);

        // Cadence now elapsed since inception: succeeds.
        strat.rotate();
        uint64 lr = strat.lastRotate();

        // Immediately again: cadence not elapsed since the last rotate.
        vm.expectRevert(
            abi.encodeWithSelector(RotationStrategist.CadenceNotElapsed.selector, lr + CADENCE)
        );
        strat.rotate();
    }

    // ================================================================
    // Permissionless + no-discretion
    // ================================================================

    function test_rotate_isPermissionless() public {
        _seedBothVenues();
        _accrue(venueB, 20e18);
        vm.warp(block.timestamp + CADENCE);
        // A completely unrelated address can crank it.
        vm.prank(address(0xBEEF));
        strat.rotate();
        assertEq(strat.rotateCount(), 1);
    }

    function test_ruleParamsAreImmutable() public view {
        // The rule surface is fixed at construction — the only knobs are views.
        assertEq(strat.cadence(), CADENCE);
        assertEq(strat.maxShiftBps(), MAX_SHIFT_BPS);
        assertEq(strat.venuesLength(), 2);
        assertTrue(strat.isVenue(address(venueA)));
        assertTrue(strat.isVenue(address(venueB)));
        // No owner/guardian/admin exists on the strategist — there is nothing
        // to call that could change the venue set, cadence, or shift bound.
    }

    function test_acceptCuratorRole_completesOwnerlessHandoff() public {
        MockEngine engine = new MockEngine(address(cdt));
        MockCdpEngineSource cdpSource = new MockCdpEngineSource(address(engine));

        // CuratorVault verifies its Cdp against registry -> allocator -> cdp.
        // Preserve this suite's legacy allocator behavior while supplying the
        // canonical read used only by the ownerless-admission checks.
        vm.mockCall(address(protocolAllocator), abi.encodeWithSignature("cdp()"), abi.encode(address(cdpSource)));
        vm.prank(OWNER);
        vault.setCdpContract(address(cdpSource));

        vm.prank(CURATOR);
        vault.setCurator(address(strat));
        vm.prank(RANDO); // anyone may relay acceptance by the fixed nominee
        strat.acceptCuratorRole();

        assertEq(vault.curator(), address(strat), "automation accepted as curator");
        vm.prank(OWNER);
        vault.renounceOwnership();
        assertEq(vault.owner(), address(0), "temporary owner removed");

        // The old allocator grant is dormant once owner == 0. This call still
        // succeeds because the strategist's accepted curator role survives.
        vm.prank(RANDO);
        strat.syncSupplyQueue();
    }

    function test_acceptCuratorRole_cannotTakeAnotherNomineesRole() public {
        vm.prank(CURATOR);
        vault.setCurator(ALICE);

        vm.expectRevert();
        strat.acceptCuratorRole();
        assertEq(vault.curator(), CURATOR, "failed relay cannot change curator");
    }

    function test_rotate_revertsWhenNoProfitableShift() public {
        _seedBothVenues();
        // Equal (zero) yield on both venues ⇒ no strictly-improving move.
        vm.warp(block.timestamp + CADENCE);
        vm.expectRevert(RotationStrategist.NoProfitableShift.selector);
        strat.rotate();
        // A no-op call did not consume the cadence clock (still 0 rotations).
        assertEq(strat.rotateCount(), 0);
    }

    // ================================================================
    // Performance view (HP-57)
    // ================================================================

    function test_performanceView() public {
        _seedBothVenues();
        _accrue(venueA, 2e18);
        _accrue(venueB, 20e18);
        vm.warp(block.timestamp + CADENCE);
        strat.rotate();

        RuleVaultLens.Performance memory p = rlens.performance(address(strat));
        assertGt(p.netRealizedApyWad, 0, "positive net realized APY");
        assertEq(p.rotateCount, 1);
        assertEq(p.lastRotate, uint64(block.timestamp));
        assertGt(p.currentSharePrice, 0);
    }

    /// @dev Wave-1 lens parity (docs/LENS-MIGRATION-MAP.md): the lens must
    ///      report EXACTLY what the on-strategist view reports — fresh state
    ///      and after a yield-bearing rotation — before the view is retired.
    function test_lens_performance() public {
        // Fresh state: no growth, no drawdown, no rotations. (Exact parity vs
        // the retired on-strategist view was proven pre-removal.)
        RuleVaultLens.Performance memory p0 = rlens.performance(address(strat));
        assertEq(p0.netRealizedApyWad, 0, "fresh: no apy");
        assertEq(p0.drawdownWad, 0, "fresh: no drawdown");
        assertEq(p0.lastRotate, 0, "fresh: never rotated");
        assertEq(p0.rotateCount, 0, "fresh: zero rotations");
        assertEq(
            p0.currentSharePrice,
            vault.convertToAssets(1e18),
            "price == convertToAssets(1e18)"
        );

        // After a yield-bearing rotation (mirrors test_performanceView).
        _seedBothVenues();
        _accrue(venueA, 2e18);
        _accrue(venueB, 20e18);
        vm.warp(block.timestamp + CADENCE);
        strat.rotate();

        RuleVaultLens.Performance memory p = rlens.performance(address(strat));
        assertGt(p.netRealizedApyWad, 0, "positive net realized APY");
        assertEq(p.rotateCount, 1);
        assertEq(p.lastRotate, uint64(block.timestamp));
        assertGt(p.currentSharePrice, 0);
    }
}
