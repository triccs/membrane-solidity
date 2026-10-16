// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {RevenueDistributor} from "../../contracts/RevenueDistributor.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {R40Collateral} from "./R40ZombieSenior.t.sol";

/// @title  R40 review F1b / F6 regression — ownerless revenue (orphan stake)
/// @notice Instance regression for N1. REAL RevenueDistributor -> REAL
///         Transmuter, default split (disco 20 / junior 64 / senior 16).
///
///         Orphan stake is the mirror image of a zombie share: stake that no
///         share owns. Booked into a share-less tranche, the first mint took
///         it whole (review F1). Refused instead, the RevenueDistributor held
///         it, and a 1-wei holder collected every held epoch through the
///         permissionless `flushHeld` (review F1b). The refusal also let 1 wei
///         of orphan dust in the global senior block an asset's whole senior
///         credit (review F6). Fix: yield into a share-less tranche, plus any
///         orphan stake there, goes to the swap-fee pot (`undistributedFees`),
///         which `distributeSwapFees` spreads over the tranches with holders.
///
///         Each test asserts the SAFE outcome, so it is RED on the refusal
///         (16e0b7f7) and GREEN on the fix.
contract R40OrphanRevenueTest is Test {
    Transmuter internal tr;
    RevenueDistributor internal rd;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant A = address(0x1111);
    address internal constant M = address(0xBAD); // attacker
    address internal constant X = address(0x4444);
    address internal constant LQ = address(0x1919); // liquidation consumer

    bytes32 internal constant ETH = bytes32("eth");
    bytes32 internal constant GS = MembraneConstants.GLOBAL_SENIOR_KEY;

    function setUp() public {
        vm.warp(10 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        MembraneToken paired = new MembraneToken("USDC", "USDC", OWNER);
        RevenueDistributor.RevenueSplit memory split = RevenueDistributor.RevenueSplit({
            disco_ratio: 20e16, junior_ratio: 64e16, senior_ratio: 16e16, reserve_ratio: 0
        });
        rd = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), split, address(0), 0);
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(new R40Collateral()),
            acquisition_contract: address(0),
            revenue_distributor: address(rd),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 7 days,
            switching_execution_window: 2 days
        });
        tr = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
        vm.startPrank(OWNER);
        rd.initialize(CDP, address(0), address(tr)); // disco unset (held), transmuter wired
        rd.setRevenueSource(address(this), true);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(A, 1e30);
        cdt.mint(M, 1e30);
        cdt.mint(X, 1e30);
        cdt.mint(address(this), 1e30);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

    function _enter(address u, bytes32 a, bool j, uint256 amt) internal {
        bytes32[] memory as_ = new bytes32[](1);
        bool[] memory js = new bool[](1);
        uint256[] memory vs = new uint256[](1);
        as_[0] = a;
        js[0] = j;
        vs[0] = amt;
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        tr.enterVault(u, amt, 0, as_, js, vs, bytes32(0));
        vm.stopPrank();
    }

    function _exit(address u, bytes32 a, bool j, uint256 vt) internal returns (uint256 got) {
        bytes32[] memory as_ = new bytes32[](1);
        bool[] memory js = new bool[](1);
        uint256[] memory vs = new uint256[](1);
        as_[0] = a;
        js[0] = j;
        vs[0] = vt;
        uint256 pre = cdt.balanceOf(u);
        vm.prank(u);
        tr.exitVault(u, u, as_, js, vs, Transmuter.WithdrawAs.CDT);
        got = cdt.balanceOf(u) - pre;
    }

    function _claim(address u, bytes32 a, bool j) internal view returns (uint256 v) {
        (, v,) = tr.previewSettledBalance(u, a, j);
    }

    /// @dev Book `amt` of ETH revenue in the real RevDist and distribute it.
    function _revenueEpoch(uint256 amt) internal {
        cdt.transfer(address(rd), amt);
        rd.recordRevenue(ETH, amt);
        vm.warp(vm.getBlockTimestamp() + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
        rd.distribute(ETH);
    }

    // -----------------------------------------------------------------
    // F1b: revenue for an empty tranche is not held for the first holder
    // -----------------------------------------------------------------

    /// @notice The junior tranche is empty when 10,000 CDT of revenue is
    ///         distributed. Its 6,400 CDT goes to the fee pot, not to RevDist's
    ///         held balance. A 1-wei junior holder who then cranks `flushHeld`
    ///         and exits after the 7-day intent takes out at most what they
    ///         paid. Attacker direction: their payout UP.
    function test_F1b_emptyJuniorRevenue_notCapturedByOneWeiHolder() public {
        _enter(A, ETH, false, 1_000e18); // senior has a holder; junior is empty
        uint256 potBefore = tr.undistributedFees();
        _revenueEpoch(10_000e18);
        assertEq(rd.heldTransmuterJuniorFor(ETH), 0, "F1b: junior revenue held for a later holder");
        assertEq(tr.undistributedFees(), potBefore + 6_400e18, "junior portion pooled for all holders");
        (, uint256 jT) = tr.trancheStates(ETH, true);
        assertEq(jT, 0, "no orphan stake booked on the empty junior");

        _enter(M, ETH, true, 1);
        vm.prank(M);
        rd.flushHeld(ETH);
        assertLe(_claim(M, ETH, true), 1, "F1b: 1 wei owns more than its deposit");

        vm.prank(M);
        uint256 id = tr.requestSwitch(Transmuter.IntentKind.JuniorExit, abi.encode(ETH, uint256(1), M));
        vm.warp(vm.getBlockTimestamp() + 7 days);
        tr.executeSwitch(id);
        uint256 got = _exit(M, ETH, true, 1);
        assertLe(got, 1, "F1b: first holder captured the empty tranche's revenue");
    }

    /// @notice Same with an empty senior tranche and no global senior: the
    ///         16% senior portion is pooled, and a same-block 1-wei
    ///         enter -> flushHeld -> exit gains nothing.
    function test_F1b_emptySeniorRevenue_notCapturedInstantly() public {
        _enter(A, ETH, true, 1_000e18);
        uint256 potBefore = tr.undistributedFees();
        _revenueEpoch(10_000e18);
        assertEq(rd.heldTransmuterSeniorFor(ETH), 0, "F1b: senior revenue held for a later holder");
        assertEq(tr.undistributedFees(), potBefore + 1_600e18, "senior portion pooled");

        _enter(M, ETH, false, 1);
        vm.prank(M);
        rd.flushHeld(ETH);
        uint256 got = _exit(M, ETH, false, 1);
        assertLe(got, 1, "F1b: instant capture of the empty senior's revenue");
    }

    /// @notice The pooled revenue is not stranded: `distributeSwapFees` hands
    ///         it to the tranches that have holders, pro rata to their stake.
    function test_F1b_pooledRevenueReachesHolders() public {
        _enter(A, ETH, false, 1_000e18);
        _revenueEpoch(10_000e18); // junior empty: 6,400 pooled
        uint256 pot = tr.undistributedFees();
        assertEq(pot, 6_400e18);
        uint256 before = _claim(A, ETH, false);
        bytes32[] memory as_ = new bytes32[](2);
        bool[] memory js = new bool[](2);
        as_[0] = ETH;
        js[0] = true; // the empty junior: skipped
        as_[1] = ETH;
        js[1] = false;
        tr.distributeSwapFees(as_, js);
        assertEq(tr.undistributedFees(), 0, "pot fully distributed");
        assertApproxEqAbs(_claim(A, ETH, false), before + pot, 1, "the holder received the pool");
    }

    // -----------------------------------------------------------------
    // F6: orphan dust in the global senior does not block senior revenue
    // -----------------------------------------------------------------

    /// @notice A liquidation draw burns the last global-senior share and
    ///         leaves 1 wei of stake (S_G == 0, T_G == 1), so the exposure is
    ///         E == 1. The next ETH senior credit must still reach the
    ///         explicit ETH seniors; the dust and the gsCut go to the pot.
    function test_F6_globalSeniorOrphanDust_doesNotBlockSeniorRevenue() public {
        bytes32[] memory none = new bytes32[](0);
        bool[] memory noneJ = new bool[](0);
        uint256[] memory noneV = new uint256[](0);
        vm.startPrank(X);
        cdt.approve(address(tr), 100e18);
        tr.enterVault(X, 100e18, 0, none, noneJ, noneV, bytes32(0)); // global senior
        vm.stopPrank();
        _enter(A, ETH, false, 100e18);
        _enter(A, ETH, true, 100e18);
        _revenueEpoch(1_000e18); // senior 160e18 split s:E with G
        (uint256 sG, uint256 tG) = tr.trancheStates(GS, false);
        assertGt(tG, sG, "G share price > 1");

        vm.prank(OWNER);
        tr.setLiquidationConsumer(LQ);
        vm.prank(LQ);
        tr.drawForLiquidation(X, GS, false, tG - 1);
        (sG, tG) = tr.trancheStates(GS, false);
        assertEq(sG, 0, "G share-less");
        assertEq(tG, 1, "G orphan dust");
        assertEq(tr.globalSeniorExposure(ETH), 1, "E = 1 wei from the dust");

        uint256 aBefore = _claim(A, ETH, false);
        _revenueEpoch(10_000e18);
        assertEq(rd.heldTransmuterSeniorFor(ETH), 0, "F6: ETH senior revenue held");
        // gsCut = 1,600e18 * 1 / (T_eth + 1) is a few wei; the rest is A's.
        assertGe(_claim(A, ETH, false), aBefore + 1_600e18 - 1e3, "F6: explicit seniors got their revenue");
        (, tG) = tr.trancheStates(GS, false);
        assertEq(tG, 0, "G dust swept to the pot");
        assertEq(tr.globalSeniorExposure(ETH), 0, "no exposure from dust");
    }
}
