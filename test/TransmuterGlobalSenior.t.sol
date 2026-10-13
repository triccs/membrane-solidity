// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {V3PoolSelector} from "../contracts/lib/V3PoolSelector.sol";

/// @notice Global senior tranche (owner ruling 2026-09-27,
///         docs/GLOBAL-SENIOR-TRANCHE-DESIGN.md). Driven against the REAL
///         Collateral so `graduatedPeerCount` (the `N` in `E = G/N`) is the
///         production code, not a stand-in (validation §7.2).
contract TransmuterGlobalSeniorTest is Test {
    using stdStorage for StdStorage;

    Transmuter internal tr;
    Collateral internal col;
    MembraneToken internal cdt;
    MembraneToken internal paired;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant REVDIST = address(0xDDD);
    address internal constant DISCO = address(0xD15C0);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant CAROL = address(0x3333);

    bytes32 internal constant GS = MembraneConstants.GLOBAL_SENIOR_KEY;
    bytes32 internal constant ETH = bytes32("eth");
    bytes32 internal constant BTC = bytes32("btc");
    bytes32 internal constant NEW = bytes32("new");

    function _params(bytes32 denom) internal pure returns (Collateral.AssetParams memory p) {
        p.denom = denom;
        p.temp_ltv = 5e17;
        p.max_threshold_to_delay = 95e16;
        p.oracle_source = address(0xFEED);
        p.enabled = true;
    }

    function setUp() public {
        vm.warp(10 days);
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](2);
        genesis[0] = _params(ETH);
        genesis[1] = _params(BTC);
        col = new Collateral(OWNER, GOV, genesis);
        vm.prank(OWNER);
        col.initialize(address(0), DISCO);

        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("Paired", "PAIR", OWNER);
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(col),
            acquisition_contract: address(0),
            revenue_distributor: REVDIST,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        tr = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));

        bytes32 minter = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minter, OWNER);
        vm.startPrank(OWNER);
        cdt.mint(ALICE, 1_000_000e18);
        cdt.mint(BOB, 1_000_000e18);
        cdt.mint(CAROL, 1_000_000e18);
        cdt.mint(REVDIST, 1_000_000e18);
        vm.stopPrank();
        vm.prank(REVDIST);
        cdt.approve(address(tr), type(uint256).max);
    }

    // ------------------------------------------------------------ helpers

    function _enterGs(address u, uint256 amt) internal {
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        tr.enterVault(u, amt, 0, new bytes32[](0), new bool[](0), new uint256[](0), bytes32(0));
        vm.stopPrank();
    }

    function _enter(address u, bytes32 asset, bool junior, uint256 amt) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        j[0] = junior;
        v[0] = amt;
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        tr.enterVault(u, amt, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    function _exit(address u, bytes32 asset, uint256 vt) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        v[0] = vt;
        vm.prank(u);
        tr.exitVault(u, u, a, j, v, Transmuter.WithdrawAs.CDT);
    }

    function _staked(bytes32 asset, bool junior) internal view returns (uint256 s) {
        (, s) = tr.trancheStates(asset, junior);
    }

    function _onboard(bytes32 denom) internal {
        V3PoolSelector.Route memory route;
        route.pools = new address[](1);
        route.fees = new uint24[](1);
        route.zeroForOne = new bool[](1);
        route.length = 1;
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(DISCO);
        col.maybeOnboard(denom, route, 4e17, we);
    }

    // ------------------------------------------------------------ entry / exit

    function test_gs_untranchedDepositCreditsGlobalSenior() public {
        _enterGs(ALICE, 100e18);
        assertEq(tr.userTranches(ALICE, GS, false), 100e18, "shares");
        assertEq(_staked(GS, false), 100e18, "GS stake");
        assertEq(tr.totalTrancheStaked(), 100e18, "total");
        assertEq(tr.userStakeCdt(ALICE, GS, false), 100e18, "value");
        assertEq(cdt.balanceOf(address(tr)), 100e18, "custody delta");
        // No explicit tranche was touched and no asset's onboarding cap moved.
        assertEq(tr.trancheTotalStaked(ETH), 0, "GS excluded from onboarding cap");
        // First GS deposit stamps the join epoch (new-entrant exclusion).
        assertEq(tr.seniorJoinedAtEpoch(GS, ALICE), 1);
    }

    function test_gs_shapeAndZeroGuards() public {
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 1e18);
        vm.expectRevert(Transmuter.ZeroAmount.selector);
        tr.enterVault(ALICE, 0, 0, new bytes32[](0), new bool[](0), new uint256[](0), bytes32(0));
        vm.expectRevert(Transmuter.WindowMalformed.selector);
        tr.enterVault(ALICE, 1e18, 0, new bytes32[](0), new bool[](1), new uint256[](0), bytes32(0));
        vm.expectRevert(Transmuter.WindowMalformed.selector);
        tr.enterVault(ALICE, 1e18, 0, new bytes32[](0), new bool[](0), new uint256[](1), bytes32(0));
        vm.stopPrank();
    }

    /// The sentinel is unregistrable, so the asset-validated surface can never
    /// be pointed at it: GS shares only arise from the untranched path and GS
    /// revenue only from the senior split.
    function test_gs_sentinelRejectedOnValidatedPaths() public {
        bytes32[] memory a = new bytes32[](1);
        a[0] = GS;
        uint256[] memory v = new uint256[](1);
        v[0] = 1e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 2e18);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidCollateralAsset.selector, GS));
        tr.enterVault(ALICE, 1e18, 0, a, new bool[](1), v, bytes32(0));
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidCollateralAsset.selector, GS));
        tr.addRevenue(GS, false, 1e18);
        vm.stopPrank();
    }

    function test_gs_exitPaysValueAndBurns() public {
        _enterGs(ALICE, 100e18);
        uint256 before = cdt.balanceOf(ALICE);
        _exit(ALICE, GS, 40e18);
        assertEq(cdt.balanceOf(ALICE) - before, 40e18, "paid");
        assertEq(tr.userTranches(ALICE, GS, false), 60e18);
        assertEq(_staked(GS, false), 60e18);
        assertEq(tr.totalTrancheStaked(), 60e18);
    }

    // ------------------------------------------------------------ revenue

    /// RevDist senior credit on `asset` (borrower-paid interest). Records the
    /// exposure weight, then splits.
    function _rev(bytes32 asset, uint256 amt) internal {
        vm.prank(REVDIST);
        tr.addRevenue(asset, false, amt);
    }

    function test_gs_seniorRevenueSplitsByExposure() public {
        _enterGs(ALICE, 100e18);
        _enter(BOB, ETH, false, 50e18);
        _enter(CAROL, ETH, true, 10e18);

        // First RevDist revenue anywhere: ETH carries all weight ⇒ E = G = 100,
        // C = 150 ⇒ GS takes 2/3.
        _rev(ETH, 30e18);
        assertEq(_staked(GS, false), 120e18, "GS got E/(s+E)");
        assertEq(_staked(ETH, false), 60e18, "explicit senior got the rest");

        // BTC has no explicit senior: its senior revenue is all GS's.
        _rev(BTC, 30e18);
        assertEq(_staked(GS, false), 150e18);
        assertEq(_staked(BTC, false), 0);

        // Junior revenue is never shared: GS has no junior leg.
        vm.prank(REVDIST);
        tr.addRevenue(ETH, true, 4e18);
        assertEq(_staked(ETH, true), 14e18);
        assertEq(_staked(GS, false), 150e18);
        assertEq(tr.totalTrancheStaked(), 150e18 + 60e18 + 14e18, "conservation");
        // Weights ETH:BTC = 1:1 ⇒ E_eth = 75.
        assertEq(tr.globalSeniorExposure(ETH), 75e18);
    }

    /// Attacker direction: an explicit senior on a listing wants GS to bear
    /// its losses (or a GS holder wants GS to take revenue) without real
    /// borrower interest behind it. A non-RevDist donation must buy NO weight.
    function test_gs_donationBuysNoExposure() public {
        _enterGs(ALICE, 100e18);
        _enter(BOB, BTC, false, 10e18);
        vm.startPrank(BOB);
        cdt.approve(address(tr), 5e18);
        tr.addRevenue(BTC, false, 5e18);
        vm.stopPrank();
        assertEq(_staked(GS, false), 100e18, "donation not shared");
        assertEq(_staked(BTC, false), 15e18);
        assertEq(tr.globalSeniorExposure(BTC), 0, "no exposure manufactured");
        vm.prank(CDP);
        tr.absorbFromSenior(BTC, 50e18);
        assertEq(_staked(GS, false), 100e18, "GS untouched by the donated-to asset");
    }

    /// Weights decay on a global grid in lockstep: ratios hold without new
    /// revenue and move only when revenue lands.
    function test_gs_weightsDecayInLockstep() public {
        _enterGs(ALICE, 400e18);
        _rev(ETH, 100e18);
        _rev(BTC, 300e18);
        uint256 e1 = tr.globalSeniorExposure(ETH);
        assertEq(e1, (_staked(GS, false) * 100) / 400);
        vm.warp(block.timestamp + 60 days);
        assertEq(tr.globalSeniorExposure(ETH), e1, "lockstep decay keeps the ratio");
        _rev(ETH, 100e18); // ETH weight 25+100 vs BTC 75 (after two halvings)
        assertEq(tr.globalSeniorExposure(ETH), (_staked(GS, false) * 125) / 200);
    }

    function test_gs_distributeSwapFeesIncludesGs() public {
        _enterGs(ALICE, 300e18);
        _enter(BOB, ETH, false, 100e18);
        stdstore.target(address(tr)).sig("undistributedFees()").checked_write(40e18);
        vm.prank(OWNER);
        cdt.mint(address(tr), 40e18);

        bytes32[] memory a = new bytes32[](2);
        bool[] memory j = new bool[](2);
        a[0] = ETH;
        a[1] = GS;
        tr.distributeSwapFees(a, j);
        assertEq(_staked(ETH, false), 110e18);
        assertEq(_staked(GS, false), 330e18);
        assertEq(tr.undistributedFees(), 0, "full coverage empties the pot");
    }

    // ------------------------------------------------------------ loss

    /// N10: a GS holder profits if its share of a loss rounds DOWN; an
    /// explicit senior profits if it rounds UP. Both bounds are asserted.
    function testFuzz_gs_lossSplitTwoSided(uint256 g, uint256 s, uint256 rEth, uint256 rBtc, uint256 x)
        public
    {
        g = bound(g, 1e6, 1e27);
        s = bound(s, 1, 1e27);
        rEth = bound(rEth, 1, 1e24);
        rBtc = bound(rBtc, 0, 1e24);
        vm.startPrank(OWNER);
        cdt.mint(ALICE, g);
        cdt.mint(BOB, s);
        cdt.mint(REVDIST, rEth + rBtc);
        vm.stopPrank();
        _enterGs(ALICE, g);
        _enter(BOB, ETH, false, s);
        _rev(ETH, rEth);
        // R40 review F1: yield into a share-less tranche reverts, so BTC needs
        // an explicit senior holder before its revenue sets G's BTC weight
        // (when E_btc rounds to 0 the whole credit lands on explicit BTC).
        // The ETH split under test is unaffected: only the weights matter.
        if (rBtc > 0) {
            _enter(CAROL, BTC, false, 1e18); // CAROL is funded in setUp
            _rev(BTC, rBtc);
        }

        uint256 g0 = _staked(GS, false);
        uint256 s0 = _staked(ETH, false);
        uint256 e = tr.globalSeniorExposure(ETH);
        assertLe(e, g0, "exposure never exceeds G");
        uint256 c = s0 + e;
        x = bound(x, 1, c * 2);

        vm.prank(CDP);
        (uint256 absorbed, uint256 residual) = tr.absorbFromSenior(ETH, x);

        uint256 gLoss = g0 - _staked(GS, false);
        uint256 sLoss = s0 - _staked(ETH, false);
        assertEq(absorbed + residual, x, "absorbed + residual == amount");
        assertEq(gLoss + sLoss, absorbed, "split conserves the absorbed amount");
        if (x < c) {
            assertEq(residual, 0);
            // Upper: GS never pays more than pro-rata (explicit seniors cannot
            // push loss onto GS). Lower: GS pays at least pro-rata minus one
            // wei (GS cannot push loss onto explicit seniors).
            assertLe(gLoss * c, x * e, "gsLoss <= x*E/C");
            assertGe((gLoss + 1) * c, x * e, "gsLoss + 1 >= x*E/C");
        } else {
            assertEq(gLoss, e, "GS drained exactly its exposure");
            assertEq(sLoss, s0, "explicit drained");
            assertEq(residual, x - c);
            uint256 rGs = (residual * e) / c;
            assertEq(tr.outstandingClaim(tr.epochId(GS), GS), rGs, "GS hole");
            assertEq(tr.totalOutstandingHole(), residual, "holes conserve the residual");
        }
    }

    /// Concentration bound: one event on one asset takes at most E_a from GS.
    function test_gs_lossBoundedByExposure() public {
        _enterGs(ALICE, 900e18);
        _rev(ETH, 100e18); // G = 1000
        _rev(BTC, 200e18); // G = 1200; weights ETH:BTC = 1:2
        assertEq(_staked(GS, false), 1200e18);
        assertEq(tr.globalSeniorExposure(ETH), 400e18);
        vm.prank(CDP);
        (uint256 absorbed, uint256 residual) = tr.absorbFromSenior(ETH, 10_000e18);
        assertEq(absorbed, 400e18, "E_eth");
        assertEq(residual, 9_600e18);
        assertEq(_staked(GS, false), 800e18, "the BTC-weighted two-thirds survive");
    }

    function test_gs_noExposureMeansLegacyBehaviour() public {
        _enter(BOB, ETH, false, 100e18);
        vm.prank(CDP);
        (uint256 absorbed, uint256 residual) = tr.absorbFromSenior(ETH, 150e18);
        assertEq(absorbed, 100e18);
        assertEq(residual, 50e18);
        assertEq(tr.outstandingClaim(1, ETH), 50e18, "whole hole on the asset");
        assertEq(tr.epochId(GS), 0, "no GS epoch");
    }

    /// Residual beyond both tranches splits `s : E` into two ordinary claims,
    /// both healed by the global largest-first recap and claimable by each
    /// tranche's holders-of-record.
    function test_gs_residualSplitRefillAndClaim() public {
        _enterGs(ALICE, 200e18);
        _enter(BOB, ETH, false, 300e18);
        _rev(ETH, 100e18); // E = 200, C = 500 ⇒ GS +40, explicit +60
        _rev(BTC, 100e18); // GS +100 ⇒ G = 340; E_eth = 170
        assertEq(_staked(GS, false), 340e18);
        assertEq(_staked(ETH, false), 360e18);
        assertEq(tr.globalSeniorExposure(ETH), 170e18);

        vm.prank(CDP);
        (uint256 absorbed, uint256 residual) = tr.absorbFromSenior(ETH, 1060e18);
        assertEq(absorbed, 530e18);
        assertEq(residual, 530e18);
        assertEq(tr.outstandingClaim(1, ETH), 360e18, "explicit s/C");
        assertEq(tr.outstandingClaim(1, GS), 170e18, "global E/C");
        assertEq(tr.totalOutstandingHole(), 530e18);
        assertEq(_staked(GS, false), 170e18, "GS keeps its BTC-weighted half");

        vm.prank(REVDIST);
        assertEq(tr.refillLargestFirst(530e18), 530e18);
        assertEq(tr.totalOutstandingHole(), 0);

        uint256 a0 = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        assertEq(tr.claimRefill(GS), 170e18, "GS holder-of-record refilled");
        assertEq(cdt.balanceOf(ALICE) - a0, 170e18, "balance delta");
        vm.prank(BOB);
        assertEq(tr.claimRefill(ETH), 360e18);
        assertEq(tr.seniorRefillEscrow(), 0);
    }

    /// Opens a 50e18 GS hole with GS still solvent (E_eth = G/2).
    function _gsHaircut() internal {
        _enterGs(ALICE, 200e18);
        _rev(ETH, 50e18); // G = 250
        _rev(BTC, 50e18); // G = 300, E_eth = 150
        vm.prank(CDP);
        tr.absorbFromSenior(ETH, 200e18); // s = 0 ⇒ GS −150, GS hole 50
        assertEq(tr.outstandingClaim(1, GS), 50e18);
        assertEq(_staked(GS, false), 150e18);
    }

    /// BAD_DEBT_WATERFALL §5.3 for GS: a deposit after the GS haircut earns
    /// nothing from that haircut's refill.
    function test_gs_newEntrantExcludedFromRefill() public {
        _gsHaircut();
        _enterGs(BOB, 100e18);
        assertEq(tr.seniorJoinedAtEpoch(GS, BOB), 2);
        vm.prank(REVDIST);
        tr.refillLargestFirst(50e18);
        vm.prank(BOB);
        assertEq(tr.claimRefill(GS), 0, "new entrant excluded");
        vm.prank(ALICE);
        assertEq(tr.claimRefill(GS), 50e18, "pre-haircut holder gets all");
    }

    /// A pre-haircut GS holder who exits keeps the refill claim.
    function test_gs_exitThenClaimRefill() public {
        _gsHaircut();
        _exit(ALICE, GS, tr.userTranches(ALICE, GS, false));
        vm.prank(REVDIST);
        tr.refillLargestFirst(50e18);
        vm.prank(ALICE);
        assertEq(tr.claimRefill(GS), 50e18);
    }

    /// REGRESSION (review finding #3, 2026-09-27): a pre-haircut holder who
    /// TOPS UP before claiming was snapshotted lazily at the inflated balance
    /// and over-claimed, draining escrow owed to other claims. The q-racing
    /// Treasury sink tops up every crank, so GS would hit this by accident.
    function test_gs_topUpAfterHaircutCannotInflateRefill() public {
        _gsHaircut(); // ALICE: sole GS holder-of-record, GS hole 50
        // An unrelated hole whose escrow must survive: an onboarding asset
        // has no GS exposure, so this hole is purely explicit.
        _onboard(NEW);
        _enter(BOB, NEW, false, 10e18);
        vm.prank(CDP);
        tr.absorbFromSenior(NEW, 50e18);
        assertEq(tr.outstandingClaim(1, NEW), 40e18);

        _enterGs(ALICE, 10_000e18); // top-up AFTER the GS haircut

        vm.prank(REVDIST);
        tr.refillLargestFirst(90e18);
        vm.prank(ALICE);
        assertEq(tr.claimRefill(GS), 50e18, "no inflation from the top-up");
        vm.prank(BOB);
        assertEq(tr.claimRefill(NEW), 40e18, "other claims' escrow intact");
        assertEq(tr.seniorRefillEscrow(), 0);
    }

    /// Same class on an EXPLICIT senior tranche (pre-existing, not GS-only).
    function test_explicitTopUpAfterHaircutCannotInflateRefill() public {
        _enter(ALICE, ETH, false, 100e18);
        _enter(CAROL, ETH, false, 100e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ETH, 300e18); // hole 100, snapshotShares 200
        // R40: the wiped tranche (T == 0, S == 200e18) refuses mints. Reopen it
        // with the smallest revenue that lifts the price to the 1e-9 floor
        // (2e11 wei). ALICE keeps her pre-haircut shares, so her top-up still
        // exercises the snapshot-before-mint guard; it now mints at the floor
        // price (~1e27 shares) instead of 1:1 into the zombie supply.
        _rev(ETH, 2e11);
        _enter(ALICE, ETH, false, 1_000e18); // top-up before claiming
        vm.prank(REVDIST);
        tr.refillLargestFirst(100e18);
        vm.prank(ALICE);
        assertEq(tr.claimRefill(ETH), 50e18, "ALICE: 100/200 of the refill, not 1100/200");
        vm.prank(CAROL);
        assertEq(tr.claimRefill(ETH), 50e18, "CAROL not starved");
    }

    /// `assignBadDebt` (the LE's `transmuterAssign` sink) and the Cdp cascade's
    /// `absorbFromSenior` share one senior-layer absorber.
    function test_gs_assignBadDebtMatchesAbsorbFromSenior() public {
        _enterGs(ALICE, 200e18);
        _enter(BOB, ETH, false, 60e18);
        _rev(ETH, 60e18);
        _rev(BTC, 60e18);
        uint256 snap = vm.snapshotState();
        vm.prank(CDP);
        tr.absorbFromSenior(ETH, 100e18);
        uint256 gA = _staked(GS, false);
        uint256 sA = _staked(ETH, false);
        vm.revertToState(snap);
        vm.prank(CDP);
        tr.assignBadDebt(ETH, 100e18);
        assertEq(_staked(GS, false), gA);
        assertEq(_staked(ETH, false), sA);
        assertLt(gA, 200e18 + 60e18 + 60e18, "GS took part of it");
    }

    function test_gs_juniorAbsorbsFirstInAssignBadDebt() public {
        _enterGs(ALICE, 200e18);
        _rev(ETH, 10e18); // G = 210, E_eth = 210
        _enter(CAROL, ETH, true, 30e18);
        vm.prank(CDP);
        tr.assignBadDebt(ETH, 50e18);
        assertEq(_staked(ETH, true), 0, "junior first");
        assertEq(_staked(GS, false), 190e18, "GS takes the senior-layer remainder");
    }

    // ------------------------------------------------------------ onboarding / auto-grow

    /// The ruling's core property: a newly onboarded asset is covered by GS
    /// once it graduates, with no re-entry; while it onboards GS neither earns
    /// from nor absorbs for it, and GS exits are never blocked by it.
    function test_gs_autoGrowAtGraduationWithoutReentry() public {
        _enterGs(ALICE, 300e18);
        _rev(ETH, 100e18); // G = 400
        uint256 aliceShares = tr.userTranches(ALICE, GS, false);
        _onboard(NEW);
        assertTrue(col.isAssetInOnboarding(NEW));

        // Onboarding: NEW's revenue is weighted but not shared yet.
        _enter(BOB, NEW, false, 100e18);
        _rev(NEW, 10e18);
        assertEq(_staked(GS, false), 400e18, "no GS revenue from an onboarding asset");
        assertEq(tr.globalSeniorExposure(NEW), 0);
        vm.prank(CDP);
        tr.absorbFromSenior(NEW, 20e18);
        assertEq(_staked(GS, false), 400e18, "no GS loss from an onboarding asset");
        assertEq(tr.trancheTotalStaked(NEW), 90e18, "onboarding cap: explicit capital only");

        // Explicit senior exit on NEW is locked; the GS exit is not.
        bytes32[] memory a = new bytes32[](1);
        a[0] = NEW;
        uint256[] memory v = new uint256[](1);
        v[0] = 1e18;
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.AssetInOnboarding.selector, NEW));
        tr.exitVault(BOB, BOB, a, new bool[](1), v, Transmuter.WithdrawAs.CDT);
        _exit(ALICE, GS, 1e18);

        // Graduation: coverage switches on with no transaction by ALICE.
        vm.warp(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        assertGt(tr.globalSeniorExposure(NEW), 0, "NEW now covered");
        uint256 g = _staked(GS, false);
        _rev(NEW, 10e18);
        assertGt(_staked(GS, false), g, "GS now earns on NEW");
        assertEq(tr.userTranches(ALICE, GS, false), aliceShares - 1e18, "no re-entry");
    }

    // ------------------------------------------------------------ Collateral

    function test_collateral_rejectsSentinelKey() public {
        Collateral.AssetParams[] memory g = new Collateral.AssetParams[](1);
        g[0] = _params(GS);
        vm.expectRevert(Collateral.InvalidParams.selector);
        new Collateral(OWNER, GOV, g);

        V3PoolSelector.Route memory route;
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(DISCO);
        vm.expectRevert(Collateral.InvalidParams.selector);
        col.maybeOnboard(GS, route, 4e17, we);
    }
}
