// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {RevenueDistributor} from "../../contracts/RevenueDistributor.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {ProdLikeCollateral} from "./R40Review.t.sol";

/// @title  Re-review of e34c48b3: yield into a share-less tranche is pooled
///         into `undistributedFees` (`_poolOrphanStake`).
contract R40ReviewPooledTest is Test {
    Transmuter internal tr;
    RevenueDistributor internal rd;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant A = address(0x1111);
    address internal constant M = address(0xBAD);
    address internal constant X = address(0x4444);
    address internal constant LQ = address(0x1919);

    bytes32 internal constant ETH = bytes32("eth");
    bytes32 internal constant BTC = bytes32("btc");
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
        rd.initialize(CDP, address(0), address(tr));
        rd.setRevenueSource(address(this), true);
        tr.setLiquidationConsumer(LQ);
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

    function _enterGlobal(address u, uint256 amt) internal {
        bytes32[] memory none = new bytes32[](0);
        bool[] memory noneJ = new bool[](0);
        uint256[] memory noneV = new uint256[](0);
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        tr.enterVault(u, amt, 0, none, noneJ, noneV, bytes32(0));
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

    function _revenueEpoch(uint256 amt) internal {
        cdt.transfer(address(rd), amt);
        rd.recordRevenue(ETH, amt);
        vm.warp(vm.getBlockTimestamp() + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
        rd.distribute(ETH);
    }

    function _accountingHolds(string memory tag) internal view {
        (, uint256 t1) = tr.trancheStates(ETH, true);
        (, uint256 t2) = tr.trancheStates(ETH, false);
        (, uint256 t3) = tr.trancheStates(BTC, false);
        (, uint256 t4) = tr.trancheStates(GS, false);
        assertEq(t1 + t2 + t3 + t4, tr.totalTrancheStaked(), tag);
        assertGe(
            cdt.balanceOf(address(tr)),
            tr.totalTrancheStaked() + tr.undistributedFees() + tr.seniorRefillEscrow(),
            tag
        );
    }

    // -----------------------------------------------------------------
    // (b) JIT on the pooled pot — one block, senior (instant exit).
    // Pre-existing class (same as ordinary swap fees and as JIT before
    // RevDist.distribute on a populated tranche); measured for magnitude.
    // -----------------------------------------------------------------
    function test_P1_jitCapturesProRataShareOfPooledOrphanRevenue() public {
        _enter(A, ETH, false, 1_000e18); // ETH junior empty
        _revenueEpoch(10_000e18); // junior 6,400 -> pot
        assertEq(tr.undistributedFees(), 6_400e18, "empty-junior revenue pooled");
        assertEq(rd.heldTransmuterJuniorFor(ETH), 0, "nothing held in RevDist (F1b closed)");
        _accountingHolds("after pooling");

        // M: deposit 9x the tranche, distribute with full coverage, exit.
        uint256 pre = cdt.balanceOf(M);
        _enter(M, ETH, false, 23_400e18);
        bytes32[] memory as_ = new bytes32[](1);
        bool[] memory js = new bool[](1);
        as_[0] = ETH;
        js[0] = false;
        tr.distributeSwapFees(as_, js);
        _exit(M, ETH, false, tr.userTranches(M, ETH, false));
        uint256 profit = cdt.balanceOf(M) - pre;
        emit log_named_uint("pot (wei)", 6_400e18);
        emit log_named_uint("JIT profit in one block (wei)", profit);
        // A (1,000 + 1,600 senior revenue = 2,600) vs M 23,400 => M takes 90%.
        assertApproxEqAbs(profit, 5_760e18, 2, "pro-rata (90%) JIT share, not 100%");
        _accountingHolds("after JIT");
    }

    // -----------------------------------------------------------------
    // (c) F6 explicit-senior variant: explicit ETH senior is share-less dust,
    // G is exposed. The credit must not revert or park; dust + explicit leg
    // pool, G gets its s:E share.
    // -----------------------------------------------------------------
    function test_P2_explicitSeniorDust_withGsExposure_noRevertNoHold() public {
        _enterGlobal(X, 100e18);
        _enter(A, ETH, false, 100e18);
        _enter(A, ETH, true, 100e18);
        _revenueEpoch(1_000e18); // gives G weight on ETH; ETH senior price > 1
        (uint256 s, uint256 t) = tr.trancheStates(ETH, false);
        vm.prank(LQ);
        tr.drawForLiquidation(A, ETH, false, t - 1); // ceil burn takes every share
        (s, t) = tr.trancheStates(ETH, false);
        assertEq(s, 0);
        assertEq(t, 1, "explicit senior dust");
        (, uint256 g0) = tr.trancheStates(GS, false);
        uint256 pot0 = tr.undistributedFees();
        _revenueEpoch(10_000e18);
        assertEq(rd.heldTransmuterSeniorFor(ETH), 0, "nothing parked");
        (, uint256 g1) = tr.trancheStates(GS, false);
        (, t) = tr.trancheStates(ETH, false);
        assertEq(t, 0, "dust swept");
        assertGt(g1, g0, "G got its share");
        assertEq(g1 - g0 + (tr.undistributedFees() - pot0), 1_600e18 + 1, "senior portion + dust conserved");
        _accountingHolds("explicit dust");
    }

    // -----------------------------------------------------------------
    // (a)/(D-6) Pre-existing, outside R40: a senior-layer loss on an EMPTY
    // senior layer (explicit S == 0, no G exposure) opens a haircut epoch
    // with snapshotShares == 0. RevDist then routes revenue into the recap
    // for it; that CDT sits in `seniorRefillEscrow` and nobody can claim it.
    // -----------------------------------------------------------------
    function test_P3_zeroShareHaircut_refillIsUnclaimableForever() public {
        _enter(A, ETH, true, 1_000e18); // junior only; senior empty, no G
        vm.prank(CDP);
        (uint256 absorbed, uint256 residual) = tr.absorbFromSenior(ETH, 500e18);
        assertEq(absorbed, 0);
        assertEq(residual, 500e18);
        uint256 e = tr.epochId(ETH);
        assertEq(tr.snapshotShares(e, ETH), 0, "haircut with ZERO seniors of record");
        assertEq(tr.totalOutstandingHole(), 500e18, "hole registered");

        _revenueEpoch(10_000e18); // 100% to recap first, then the split
        assertEq(tr.seniorRefillEscrow(), 500e18, "500 CDT of revenue moved into escrow");
        assertEq(tr.totalOutstandingHole(), 0);

        // Nobody can ever claim it: not a later senior, not anyone else.
        _enter(M, ETH, false, 1_000e18);
        vm.prank(M);
        assertEq(tr.claimRefill(ETH), 0);
        vm.prank(A);
        assertEq(tr.claimRefill(ETH), 0);
        assertEq(tr.seniorRefillEscrow(), 500e18, "observed: 500 CDT stranded in escrow");
    }
}
