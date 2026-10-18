// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {RevenueDistributor} from "../../contracts/RevenueDistributor.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {ProdLikeCollateral} from "./R40Review.t.sol";

/// @title  Re-review of the F1 fix (16e0b7f7): refuse yield into a share-less
///         tranche + sweep residue on the first mint.
/// @notice REAL RevenueDistributor -> REAL Transmuter, default split
///         (disco 20 / junior 64 / senior 16 / reserve 0), founder skim off.
contract R40ReviewF1FixTest is Test {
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
            collateral_contract: address(new ProdLikeCollateral()),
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

    // =================================================================
    // F1b — the orphan is RELOCATED, not removed. Revenue for a share-less
    // tranche is parked in RevDist, and the first holder (1 wei) collects
    // ALL of it with the permissionless `flushHeld`.
    // =================================================================

    function test_F1b_parkedJuniorRevenue_capturedByOneWeiHolderViaFlushHeld() public {
        _enter(A, ETH, false, 1_000e18); // senior has a holder; junior is empty
        _revenueEpoch(10_000e18);
        uint256 parked = rd.heldTransmuterJuniorFor(ETH);
        assertEq(parked, 6_400e18, "64% junior portion parked (NoTrancheHolders)");

        // Attacker: 1 wei of junior, then the permissionless crank.
        _enter(M, ETH, true, 1);
        vm.prank(M);
        rd.flushHeld(ETH);
        assertEq(rd.heldTransmuterJuniorFor(ETH), 0);
        assertEq(_claim(M, ETH, true), 6_400e18 + 1, "observed: 1 wei owns the whole parked epoch");

        // Extraction through the ordinary junior exit (7-day intent).
        vm.prank(M);
        uint256 id = tr.requestSwitch(Transmuter.IntentKind.JuniorExit, abi.encode(ETH, uint256(1), M));
        vm.warp(vm.getBlockTimestamp() + 7 days);
        tr.executeSwitch(id);
        uint256 got = _exit(M, ETH, true, 1);
        emit log_named_uint("attacker paid (wei)", 1);
        emit log_named_uint("attacker got  (wei)", got);
        assertEq(got, 6_400e18 + 1, "F1b: first holder captured the parked junior revenue");
    }

    function test_F1b_parkedSeniorRevenue_capturedInstantly() public {
        // Nobody in ETH senior, no global senior: the 16% senior portion parks.
        _enter(A, ETH, true, 1_000e18);
        _revenueEpoch(10_000e18);
        uint256 parked = rd.heldTransmuterSeniorFor(ETH);
        assertEq(parked, 1_600e18, "senior portion parked");

        uint256 pre = cdt.balanceOf(M);
        _enter(M, ETH, false, 1);
        vm.prank(M);
        rd.flushHeld(ETH);
        uint256 got = _exit(M, ETH, false, 1);
        assertEq(cdt.balanceOf(M), pre - 1 + got);
        emit log_named_uint("attacker got in one block (wei)", got);
        assertEq(got, 1_600e18 + 1, "F1b: instant capture of parked senior revenue");
    }

    // =================================================================
    // F6 — a NEW revert the fix introduced: orphan dust in the GLOBAL senior
    // tranche (S_G == 0, T_G > 0, e.g. last holder's draw/exit rounding)
    // still yields E >= 1, so `addRevenue` computes gsCut > 0 and
    // `_creditYield(GS)` reverts NoTrancheHolders — the WHOLE senior credit
    // for the asset (explicit holders included) reverts and parks.
    // =================================================================

    function test_F6_globalSeniorOrphanDust_blocksAssetSeniorRevenue() public {
        // G: one holder. ETH senior: A. RevDist revenue gives G weight on ETH.
        bytes32[] memory none = new bytes32[](0);
        bool[] memory noneJ = new bool[](0);
        uint256[] memory noneV = new uint256[](0);
        vm.startPrank(X);
        cdt.approve(address(tr), 100e18);
        tr.enterVault(X, 100e18, 0, none, noneJ, noneV, bytes32(0));
        vm.stopPrank();
        _enter(A, ETH, false, 100e18);
        _enter(A, ETH, true, 100e18); // junior holder too, so only senior matters
        _revenueEpoch(1_000e18); // senior 160e18 split s:E with G
        (uint256 sG, uint256 tG) = tr.trancheStates(GS, false);
        assertGt(tG, sG, "G share price > 1");

        // The liquidation consumer draws X's whole G claim but 1 wei: the
        // ceil share burn takes every share and leaves 1 wei of stake.
        vm.prank(OWNER);
        tr.setLiquidationConsumer(LQ);
        vm.prank(LQ);
        tr.drawForLiquidation(X, GS, false, tG - 1);
        (sG, tG) = tr.trancheStates(GS, false);
        assertEq(sG, 0, "G share-less");
        assertEq(tG, 1, "G orphan dust");
        assertEq(tr.globalSeniorExposure(ETH), 1, "E = 1 wei from the dust");

        // Next epoch: the senior credit for ETH (A is a live explicit holder)
        // reverts inside the Transmuter and parks in RevDist.
        uint256 aBefore = _claim(A, ETH, false);
        _revenueEpoch(10_000e18);
        assertEq(rd.heldTransmuterSeniorFor(ETH), 1_600e18, "observed: ETH senior revenue parked");
        assertEq(_claim(A, ETH, false), aBefore, "explicit ETH seniors got nothing");
        // flushHeld keeps failing until somebody mints into G.
        rd.flushHeld(ETH);
        assertEq(rd.heldTransmuterSeniorFor(ETH), 1_600e18, "still parked");
    }
}
