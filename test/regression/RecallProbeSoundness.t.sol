// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RealWiringFixture} from "../RealWiringFixture.sol";
import {CS3MockTransmuter} from "../CS3Fixture.sol";
import {DVFixture} from "../DeploymentVault/DVFixture.sol";
import {MockAToken, MockAaveV3Pool} from "../DeploymentVault/MockAaveV3.sol";
import {MockMorphoVaultV2} from "../DeploymentVault/MockMorphoVaultV2.sol";
import {MockExternalVenue} from "../DeploymentVault/MockExternalVenue.sol";

import {CuratorRegistry} from "../../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../../contracts/CuratorAllocator.sol";
import {CuratorVaultFactory} from "../../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultAaveV3} from "../../contracts/vaults/DeploymentVaultAaveV3.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";

/// @notice RECALL PROBE SOUNDNESS — the class detector for B1 / B2 / B7
///         (docs/RESEARCH-RECALL-COVERAGE-DATASET.md Appendix B).
///
///         The class: a venue's recall PROBE (`retrievableCdt`, and the
///         `maxWithdraw` / `_venueLiquid` reads under it) reports liquidity
///         that the DELIVERY path (`repayUserDebt` → venue withdraw) cannot
///         pay. `LiquidationEngine._step1_5_venueRecall` asks for what the
///         probe reported and measures its own CDT balance delta; a ZERO
///         delta after a positive probe calls `Cdp.markVenueLiquidationFailed`,
///         which bans the venue GLOBALLY for 1 day — for every position that
///         uses it, at exactly the moment (stress) the recall is needed.
///
///         The property, asserted as balance deltas:
///             probe > 0  ⇒  delivered > 0          (the ban condition)
///             delivered == the probe-bounded ask   (CDT-denominated legs)
///         Attacker direction: the probe ABOVE delivery. B1 reaches it with a
///         donation of any size; B7 with a DeploymentVault whose only liquidity
///         is its CDT buffer; B2 by admitting a venue whose `maxWithdraw` is
///         hard-coded to 0 (probe and delivery both 0, capital locked).
///
///         Instance regressions: `test/DeploymentVault/AaveV3.t.sol` (B1) and
///         the B2/B7 tests below. Real-bytecode evidence for B1:
///         `test/DeploymentVault/L0Conformance.t.sol`
///         (`test_ForkConformance_AaveV3_B1_*`, FORK_URL-gated).

// =====================================================================
// B1 class — DeploymentVaultAaveV3 under fuzzed reserve stress
// =====================================================================

contract DvAaveRecallProbeSoundnessTest is DVFixture {
    MockAToken internal aToken;
    MockAaveV3Pool internal pool;
    DeploymentVaultAaveV3 internal dv; // CDT-denominated: delivery is 1:1, no fee

    function setUp() public override {
        super.setUp();
        DeploymentVaultAaveV3 impl = new DeploymentVaultAaveV3();
        vm.prank(OWNER);
        factory.registerImplementation(bytes32("aave-v3"), address(impl));
        aToken = new MockAToken(IERC20(address(cdt)));
        pool = new MockAaveV3Pool(aToken);
        aToken.setPool(address(pool));
        vm.startPrank(CREATOR);
        cdt.approve(address(factory), type(uint256).max);
        dv = DeploymentVaultAaveV3(
            factory.createVault(
                bytes32("aave-v3"),
                address(cdt),
                "dvA",
                "dvA",
                abi.encode(address(pool), address(aToken)),
                10_000e18
            )
        );
        vm.stopPrank();
    }

    /// @dev Fuzzed stress: utilization, an unbooked donation, pause/inactive,
    ///      and optionally an empty idle buffer (the zero-delta = ban shape).
    function _stress(
        uint256 amount,
        uint256 utilBps,
        uint256 donation,
        uint8 flags
    ) internal {
        amount = bound(amount, 1_000e18, 1_000_000e18);
        utilBps = bound(utilBps, 0, 10_000);
        donation = bound(donation, 0, 2_000_000e18);
        _deposit(dv, ALICE, amount);
        aToken.borrowOut(address(0xdead), pool.virtualUnderlyingBalance() * utilBps / 10_000);
        if (donation > 0) {
            vm.prank(OWNER);
            cdt.mint(address(aToken), donation);
        }
        if (flags & 1 != 0) pool.setReservePaused(true);
        if (flags & 2 != 0) pool.setReserveInactive(true);
        if (flags & 4 != 0) {
            uint256 idle = dv.idleLedger();
            vm.prank(LE);
            dv.repayUserDebt(ALICE, idle);
        }
    }

    /// @notice LE Step 1.5, verbatim: probe, ask for the probe, measure delta.
    function testFuzz_probeSound_leRecall(
        uint256 amount,
        uint256 utilBps,
        uint256 donation,
        uint8 flags
    ) public {
        _stress(amount, utilBps, donation, flags);
        uint256 probe = dv.retrievableCdt(ALICE);
        uint256 pre = cdt.balanceOf(LE);
        vm.prank(LE);
        dv.repayUserDebt(ALICE, probe);
        uint256 delta = cdt.balanceOf(LE) - pre;
        if (probe > 0) assertGt(delta, 0, "positive probe, zero delivery: the LE bans the venue");
        // Two-sided: never short of the probe (ban/griefing direction) and
        // never above the ask (the LE would book CDT nobody accounted for).
        assertEq(delta, probe, "delivery != probe-bounded ask");
    }

    /// @notice H11 twin on the user path: `maxWithdraw` is a promise.
    function testFuzz_probeSound_userWithdrawAtMax(
        uint256 amount,
        uint256 utilBps,
        uint256 donation,
        uint8 flags
    ) public {
        _stress(amount, utilBps, donation, flags);
        uint256 maxW = dv.maxWithdraw(ALICE);
        vm.assume(maxW > 0);
        uint256 pre = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        dv.withdraw(maxW, ALICE, ALICE);
        // Short delivery = shares burned for value forfeited to the pool.
        assertEq(cdt.balanceOf(ALICE) - pre, maxW, "maxWithdraw promised more than it paid");
    }
}

// =====================================================================
// B2 / B7 — CuratorVault over DeploymentVault, real Cdp + LE
// =====================================================================

contract CvRecallProbeSoundnessTest is RealWiringFixture {
    DeploymentVaultFactory internal dvFactory;
    DeploymentVaultAaveV3 internal dvAave; // the contained DV, USDC-denominated
    MockAToken internal aToken;
    MockAaveV3Pool internal pool;
    CuratorVaultFactory internal cvFactory;
    CuratorRegistry internal registry;
    CuratorAllocator internal curatorAllocator;
    CuratorVault internal cv;
    CS3MockTransmuter internal tm;

    address internal constant SELL_WALL = address(0x50AA);
    address internal constant REVDIST_SINK = address(0xDDDD);
    address internal constant KEEPER = address(0x4EEE); // DV creator/owner
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALLOC = address(0xA110C);

    uint256 internal constant FEE_WAD = 1e16; // 1% Transmuter usage fee
    uint256 internal constant CV_TIMELOCK = 1 days;
    uint256 internal constant DV_SEED = 10_000e18;
    uint256 internal constant STAKE = 50_000e18;
    uint256 internal constant COLLAT = 100e18; // WETH @ $2000
    uint256 internal constant BORROW = 20_000e18;

    /// @dev The registry's redemption engine is this contract (fixture-only).
    function servedAsset() external view returns (address) {
        return address(usdc);
    }

    function setUp() public virtual override {
        super.setUp();

        vm.startPrank(OWNER);
        engine.initialize(
            address(0), address(0), address(0), address(0), address(cdp), address(0), address(0)
        );
        engine.setCdtToken(IERC20(address(cdt)));
        vm.stopPrank();

        tm = new CS3MockTransmuter(IERC20(address(usdc)), IERC20(address(cdt)), FEE_WAD);
        aToken = new MockAToken(IERC20(address(usdc)));
        pool = new MockAaveV3Pool(aToken);
        aToken.setPool(address(pool));
        cvFactory = new CuratorVaultFactory();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        curatorAllocator = new CuratorAllocator(registry, address(cdt), address(usdc));
        dvFactory = new DeploymentVaultFactory(
            OWNER,
            GOV,
            address(cdt),
            address(usdc),
            address(tm),
            address(engine),
            address(cdp),
            SELL_WALL
        );

        vm.startPrank(OWNER);
        registry.initialize(
            REVDIST_SINK, address(cvFactory), address(this), address(curatorAllocator)
        );
        dvFactory.registerImplementation(bytes32("aave-v3"), address(new DeploymentVaultAaveV3()));
        dvFactory.registerImplementation(bytes32("erc4626"), address(new DeploymentVault4626()));
        dvFactory.setCuratorRegistry(address(registry));
        cdt.mint(address(tm), 100_000_000e18); // Transmuter CDT inventory
        usdc.mint(KEEPER, 10 * DV_SEED);
        usdc.mint(ALICE, STAKE);
        cdp.setDeploymentVaultFactory(address(dvFactory));
        vm.stopPrank();

        vm.startPrank(KEEPER);
        usdc.approve(address(dvFactory), type(uint256).max);
        dvAave = DeploymentVaultAaveV3(
            dvFactory.createVault(
                bytes32("aave-v3"),
                address(usdc),
                "dvA",
                "dvA",
                abi.encode(address(pool), address(aToken)),
                DV_SEED
            )
        );
        vm.stopPrank();

        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "cv",
            symbol: "cv",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(tm),
            revenueDistributor: REVDIST_SINK,
            timelock: CV_TIMELOCK,
            bufferTargetWad: 0
        });
        cv = CuratorVault(payable(cvFactory.createCuratorVault(p, bytes32("probe"))));
        registry.list(address(cv));

        vm.startPrank(OWNER);
        dvFactory.registerCanonicalCoverageVault(address(cv));
        cv.setCdpContract(address(cdp));
        cv.setCurator(CURATOR);
        cv.setIsAllocator(ALLOC, true);
        vm.stopPrank();

        vm.prank(CURATOR);
        cv.submitCap(address(dvAave), 1_000_000e18);
        skip(CV_TIMELOCK);
        cv.acceptCap(address(dvAave));
        address[] memory q = new address[](1);
        q[0] = address(dvAave);
        vm.prank(ALLOC);
        cv.setSupplyQueue(q);

        // ALICE's capital: CV → DV → Aave.
        vm.startPrank(ALICE);
        usdc.approve(address(curatorAllocator), STAKE);
        curatorAllocator.allocate(address(cv), STAKE);
        vm.stopPrank();
        assertGt(dvAave.balanceOf(address(cv)), 0, "fixture: CV holds a DV position");
    }

    /// @dev Make the DV liquid ONLY in CDT: an all-CDT buffer of `cdtSliceBps`
    ///      (bps of the DV's assets, within its [2%, 25%] bounds), every idle
    ///      USDC deployed, then Aave utilization drains `utilBps` of the
    ///      reserve's booked liquidity (10_000 = the user's "Aave at 100%").
    function _stageCdtOnlyDv(uint16 cdtSliceBps, uint256 utilBps) internal {
        tm.setFee(0); // exact conversion so idle lands on exactly 0
        vm.startPrank(KEEPER);
        dvAave.setBufferBps(cdtSliceBps, 10_000);
        vm.stopPrank();
        dvAave.rebalanceBuffer();
        tm.setFee(FEE_WAD);
        assertEq(dvAave.idleLedger(), 0, "fixture: DV holds no idle USDC");
        assertGt(dvAave.cdtBufferLedger(), 0, "fixture: DV holds a CDT buffer");
        aToken.borrowOut(address(0xdead), pool.virtualUnderlyingBalance() * utilBps / 10_000);
    }

    function _openAndRegister() internal returns (uint256 pid) {
        pid = _openBorrow(ALICE, COLLAT, BORROW);
        vm.prank(ALICE);
        cdp.registerDeploymentVenue(pid, address(cv), STAKE);
    }

    // -----------------------------------------------------------------
    // B7 — a DV pays a USDC CuratorVault IN CDT; the CDT must be booked
    // -----------------------------------------------------------------

    function test_B7_cdtOnlyDv_leRecallThroughCv_deliversAndDoesNotBan() public {
        uint256 pid = _openAndRegister();
        _stageCdtOnlyDv(200, 10_000); // Aave at 100% utilization

        uint256 probe = cv.retrievableCdt(ALICE);
        assertGt(probe, 0, "the probe counts the DV's CDT slice");
        (uint256 debtBefore,,) = cdp.positionDebt(pid, ALICE);

        oracle.setPrice(WETH, 240e18); // 83.3% > 80% max LTV
        vm.prank(address(cdp));
        engine.liquidate(pid, ALICE, KEEPER);

        assertEq(
            cdp.globalVenueBannedUntil(address(cv)),
            0,
            "B7: positive probe, zero delivery - the CV is banned for every position"
        );
        (uint256 debtAfter,,) = cdp.positionDebt(pid, ALICE);
        assertLt(debtAfter, debtBefore, "B7: the recall offset no debt");
        assertEq(
            cdt.balanceOf(address(cv)),
            cv.cdtBufferLedger(),
            "B7: CDT received from the DV sits outside totalAssets"
        );
    }

    function test_B7_reallocateOutOfCdtOnlyDv_conservesTotalAssets() public {
        _stageCdtOnlyDv(200, 10_000);
        uint256 taBefore = cv.totalAssets();
        uint256 current = dvAave.convertToAssets(dvAave.balanceOf(address(cv)));

        // The DV can only answer in CDT. Attacker direction: totalAssets DOWN
        // (every depositor loses the stranded slice; the allocator — or the
        // permissionless refill — can trigger it at will). Up would mean
        // value from nowhere. Assert equality: both directions are defects.
        CuratorVault.Reallocation[] memory r = new CuratorVault.Reallocation[](1);
        r[0] = CuratorVault.Reallocation({venue: address(dvAave), targetAssets: current - 500e18});
        vm.prank(ALLOC);
        cv.reallocate(r);

        assertApproxEqAbs(cv.totalAssets(), taBefore, 2, "B7: reallocate destroyed vault value");
        assertEq(
            cdt.balanceOf(address(cv)),
            cv.cdtBufferLedger(),
            "B7: CDT received from the DV sits outside totalAssets"
        );
    }

    /// @notice Class detector over the CV→DV leg: any CDT slice, any utilization.
    function testFuzz_cvRecall_positiveProbeNeverDeliversZero(uint16 cdtSliceBps, uint256 utilBps)
        public
    {
        cdtSliceBps = uint16(bound(cdtSliceBps, 200, 2500));
        utilBps = bound(utilBps, 0, 10_000);
        uint256 pid = _openAndRegister();
        _stageCdtOnlyDv(cdtSliceBps, utilBps);

        uint256 probe = cv.retrievableCdt(ALICE);
        (uint256 debtBefore,,) = cdp.positionDebt(pid, ALICE);
        oracle.setPrice(WETH, 240e18);
        vm.prank(address(cdp));
        engine.liquidate(pid, ALICE, KEEPER);

        if (probe > 0) {
            assertEq(cdp.globalVenueBannedUntil(address(cv)), 0, "positive probe banned the CV");
            (uint256 debtAfter,,) = cdp.positionDebt(pid, ALICE);
            assertLt(debtAfter, debtBefore, "positive probe offset no debt");
        }
        assertEq(cdt.balanceOf(address(cv)), cv.cdtBufferLedger(), "unbooked CDT on the CV");
    }

    // -----------------------------------------------------------------
    // B2 — Morpho Vault V2 hard-codes maxWithdraw to 0: reject at admission
    // -----------------------------------------------------------------

    function test_B2_morphoVaultV2_rejectedAtSubmitCap() public {
        MockMorphoVaultV2 v2 = new MockMorphoVaultV2(IERC20(address(usdc)));
        vm.prank(CURATOR);
        vm.expectRevert(abi.encodeWithSignature("UnsupportedVenue(address)", address(v2)));
        cv.submitCap(address(v2), 1_000_000e18);
    }

    function test_B2_morphoVaultV2_rejectedAtDeploymentVaultCreation() public {
        MockMorphoVaultV2 v2 = new MockMorphoVaultV2(IERC20(address(usdc)));
        vm.prank(KEEPER);
        vm.expectRevert(abi.encodeWithSignature("UnsupportedVenue(address)", address(v2)));
        dvFactory.createVault(
            bytes32("erc4626"), address(usdc), "dv2", "dv2", abi.encode(address(v2)), DV_SEED
        );
    }

    /// @notice Positive control: an honest ERC-4626 is still admitted.
    function test_B2_plain4626_stillAdmitted() public {
        MockExternalVenue plain = new MockExternalVenue(IERC20(address(usdc)));
        vm.prank(CURATOR);
        cv.submitCap(address(plain), 1_000_000e18);
        (uint192 pending,) = cv.pendingCap(address(plain));
        assertEq(pending, 1_000_000e18, "an honest 4626 cap raise is queued");
    }
}
