// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {RealWiringFixture} from "./RealWiringFixture.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {Transmuter} from "../contracts/Transmuter.sol";

/// @dev Only the external paired token's precision changes; every protocol organ is real.
contract FlatFeePairedToken is MembraneToken {
    uint8 private immutable precision;
    constructor(address admin, uint8 decimals_) MembraneToken("Paired", "PAIR", admin) {
        precision = decimals_;
    }
    function decimals() public view override returns (uint8) { return precision; }
}

abstract contract TransmuterFlatPublicFeeFixture is RealWiringFixture {
    function _precision() internal pure virtual returns (uint8);
    function _newPairedToken() internal override returns (MembraneToken) {
        return new FlatFeePairedToken(OWNER, _precision());
    }
    function _canonical(uint256 nativeAmount) internal pure returns (uint256) {
        uint8 d = _precision();
        return d <= 18 ? nativeAmount * 10 ** (18 - d) : nativeAmount / 10 ** (d - 18);
    }
    function _native(uint256 canonicalAmount) internal pure returns (uint256) {
        uint8 d = _precision();
        return d <= 18 ? canonicalAmount / 10 ** (18 - d) : canonicalAmount * 10 ** (d - 18);
    }
    function setUp() public override {
        super.setUp();
        vm.prank(OWNER);
        transmuter.setCompositionTarget(0, 1e18);
        _seedTranche(BOB, WETH, true, 100_000e18);
        if (_precision() == 18) {
            _seedPairedInventory(BOB, WETH, _native(20_000e18));
        } else {
            _seedNativeInventory(_native(20_000e18));
        }
        vm.prank(OWNER);
        usdc.mint(ALICE, _native(100_000e18));
        vm.prank(ALICE);
        usdc.approve(address(transmuter), type(uint256).max);
    }
    /// @dev The shared helper's allocation is native at 18 decimals. Other precisions
    ///      require canonical tranche allocation while enterVault receives native funds.
    function _seedNativeInventory(uint256 amount) internal {
        vm.prank(OWNER);
        usdc.mint(BOB, amount);
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory allocations = new uint256[](1);
        assets[0] = WETH;
        allocations[0] = _canonical(amount);
        vm.startPrank(BOB);
        usdc.approve(address(transmuter), amount);
        transmuter.enterVault(BOB, 0, amount, assets, juniors, allocations, bytes32(0));
        vm.stopPrank();
    }
    struct Before {
        uint256 userPaired;
        uint256 tmPaired;
        uint256 recipientCdt;
        uint256 tmCdt;
        uint256 rdPaired;
        uint256 pot;
        uint256 swapped;
        uint256 history;
        uint256 volume;
        uint256 staked;
        uint256 deposited;
    }
    struct LpOwnership {
        uint256 juniorStake;
        uint256 juniorSupply;
        uint256 seniorStake;
        uint256 seniorSupply;
        uint256 bobJuniorShares;
        uint256 bobSeniorShares;
        uint256 bobPrincipal;
    }
    function _lpOwnership() internal view returns (LpOwnership memory lp) {
        (lp.juniorSupply, lp.juniorStake) = transmuter.trancheStates(WETH, true);
        (lp.seniorSupply, lp.seniorStake) = transmuter.trancheStates(WETH, false);
        lp.bobJuniorShares = transmuter.userTranches(BOB, WETH, true);
        lp.bobSeniorShares = transmuter.userTranches(BOB, WETH, false);
        lp.bobPrincipal = transmuter.userPrincipalBase(BOB);
    }
    function _assertLpOwnership(LpOwnership memory beforeLp) internal view {
        LpOwnership memory afterLp = _lpOwnership();
        // Swap fees remain in the paired pot or move to RevDist. This swap
        // does not distribute that revenue into either tranche ledger.
        assertEq(afterLp.juniorStake, beforeLp.juniorStake, "junior booked stake");
        assertEq(afterLp.seniorStake, beforeLp.seniorStake, "senior booked stake");
        assertEq(afterLp.juniorSupply, beforeLp.juniorSupply, "junior share supply");
        assertEq(afterLp.seniorSupply, beforeLp.seniorSupply, "senior share supply");
        assertEq(afterLp.bobJuniorShares, beforeLp.bobJuniorShares, "seeded junior LP ownership");
        assertEq(afterLp.bobSeniorShares, beforeLp.bobSeniorShares, "seeded senior LP ownership");
        assertEq(afterLp.bobPrincipal, beforeLp.bobPrincipal, "seeded LP principal");
    }
    /// @dev Independent integer oracle: five basis points is exactly 1/2000.
    ///      In particular, this never asks the production rate getter for expectations.
    function _assertPaidSwap(uint256 amount, bool route) internal {
        uint256 expectedFee = amount / 2000;
        uint256 expectedReceipt = _canonical(amount - expectedFee);
        uint256 represented = _native(expectedReceipt);
        uint256 used = represented == 0 ? 0 : represented + expectedFee;
        if (represented == 0) expectedFee = 0;
        uint256 sent = route ? expectedFee / 10 : 0;
        if (route) assertGt(sent, 0, "routing case requires a positive native revenue witness");
        LpOwnership memory lp = _lpOwnership();
        Before memory b = Before({
            userPaired: usdc.balanceOf(ALICE), tmPaired: usdc.balanceOf(address(transmuter)),
            recipientCdt: cdt.balanceOf(BOB), tmCdt: cdt.balanceOf(address(transmuter)),
            rdPaired: usdc.balanceOf(address(revdist)), pot: transmuter.pendingPairedRevenue(),
            swapped: transmuter.cumulativePairedSwappedIn(), history: transmuter.transmuteHistoryLength(),
            volume: transmuter.cumulativeVolume(), staked: transmuter.totalTrancheStaked(),
            deposited: transmuter.cumulativePairedDeposited()
        });
        vm.prank(ALICE);
        (uint256 receipt, uint256 fee) = transmuter.transmute(false, amount, BOB);
        assertEq(fee, expectedFee, "native fee");
        assertEq(receipt, expectedReceipt, "canonical receipt");
        assertEq(b.userPaired - usdc.balanceOf(ALICE), used, "actual native pull");
        assertEq(usdc.balanceOf(address(transmuter)) - b.tmPaired, used - sent, "retained native inventory");
        assertEq(cdt.balanceOf(BOB) - b.recipientCdt, expectedReceipt, "recipient CDT balance");
        assertEq(b.tmCdt - cdt.balanceOf(address(transmuter)), expectedReceipt, "CDT inventory spent");
        assertEq(usdc.balanceOf(address(revdist)) - b.rdPaired, sent, "real revenue recipient");
        if (route) assertGt(usdc.balanceOf(address(revdist)), b.rdPaired, "real RevDist balance increased");
        assertEq(transmuter.pendingPairedRevenue() - b.pot, expectedFee - sent, "paired fee pot");
        assertEq(transmuter.undistributedFees(), 0, "no CDT fee charged");
        assertEq(transmuter.cumulativePairedSwappedIn() - b.swapped, represented, "net native accumulator");
        assertEq(transmuter.totalTrancheStaked(), b.staked, "swap does not create LP stake");
        _assertLpOwnership(lp);
        assertEq(transmuter.cumulativePairedDeposited(), b.deposited, "swap does not create LP budget");
        assertEq(transmuter.cumulativeVolume() - b.volume, expectedReceipt + _canonical(used), "actual volume");
        assertEq(transmuter.transmuteHistoryLength(), b.history + (used == 0 ? 0 : 1), "history count");
        if (used != 0) {
            (bytes32 offeredAsset, uint256 offered, bytes32 receivedAsset, uint256 received, uint64 timestamp) =
                transmuter.transmuteHistory(b.history);
            assertEq(offeredAsset, bytes32("USDC"));
            assertEq(receivedAsset, CDT_DENOM);
            assertEq(offered, used, "history records actual pull");
            assertEq(received, expectedReceipt);
            assertEq(timestamp, block.timestamp);
        }
    }
    function _operational(uint256 legacyFee, bool route) internal {
        vm.prank(OWNER);
        transmuter.updateOperationalConfig(legacyFee, 1e16, route, 1e17, 2e17, 14 days, 2 days);
    }
    function test_FlatFeeRealBalancesAndLocalPot() public {
        _assertPaidSwap(_native(4_000e18), false);
    }
    function test_FlatFeeRoutesToRealRevenueDistributor() public {
        _operational(1e16, true);
        // At zero decimals this charges 10 native units and routes one whole unit.
        _assertPaidSwap(_native(20_000e18), true);
    }
    function test_LegacyConfigZeroAndCapDoNotSetPublicRate() public {
        _operational(0, false);
        (,,,,,,, uint256 storedZero,,,,,,) = transmuter.config();
        assertEq(storedZero, 0, "legacy zero remains stored");
        assertEq(transmuter.currentUtilizationFeeWad(), 5e14);
        _assertPaidSwap(_native(4_000e18), false);
        _operational(5e16, false);
        (,,,,,,, uint256 storedCap,,,,,,) = transmuter.config();
        assertEq(storedCap, 5e16, "legacy cap remains stored");
        assertEq(transmuter.currentUtilizationFeeWad(), 5e14);
        _assertPaidSwap(_native(4_000e18), false);
    }
    function test_UtilizationAndVolumeWindowDoNotChangePublicRate() public {
        assertEq(transmuter.cumulativePairedSwappedIn(), 0);
        assertEq(transmuter.currentUtilizationFeeWad(), 5e14);
        vm.prank(OWNER);
        transmuter.setSwapAllowlisted(ALICE, true);
        vm.prank(ALICE);
        transmuter.transmute(false, _native(10_000e18), ALICE);
        assertEq(transmuter.cumulativePairedSwappedIn(), _native(10_000e18));
        assertEq(transmuter.currentUtilizationFeeWad(), 5e14, "half utilization");
        vm.prank(OWNER);
        transmuter.setSwapAllowlisted(ALICE, false);
        _assertPaidSwap(_native(4_000e18), false);
        skip(7 days);
        transmuter.updateVolumeWindow();
        _assertPaidSwap(_native(4_000e18), false);
        uint256 remaining = transmuter.cumulativePairedDeposited() - transmuter.cumulativePairedSwappedIn();
        vm.prank(OWNER);
        transmuter.setSwapAllowlisted(ALICE, true);
        vm.prank(ALICE);
        transmuter.transmute(false, remaining, ALICE);
        assertEq(transmuter.cumulativePairedSwappedIn(), transmuter.cumulativePairedDeposited());
        assertEq(transmuter.currentUtilizationFeeWad(), 5e14, "full utilization");
    }
    function test_AllowlistDoesNotUnlockWalletCdtDirection() public {
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.CdtToPairedRestricted.selector);
        transmuter.transmute(true, 1e18, ALICE);
        vm.prank(OWNER);
        transmuter.setSwapAllowlisted(ALICE, true);
        vm.prank(ALICE);
        vm.expectRevert(Transmuter.CdtToPairedRestricted.selector);
        transmuter.transmute(true, 1e18, ALICE);
    }
    function test_AllowlistedPairedSwapIsFeeFree() public {
        vm.prank(OWNER);
        transmuter.setSwapAllowlisted(ALICE, true);
        uint256 beforePaired = usdc.balanceOf(ALICE);
        uint256 beforeCdt = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        (uint256 received, uint256 fee) = transmuter.transmute(false, _native(100e18), address(0));
        assertEq(fee, 0);
        assertEq(received, 100e18);
        assertEq(beforePaired - usdc.balanceOf(ALICE), _native(100e18));
        assertEq(cdt.balanceOf(ALICE) - beforeCdt, 100e18);
        assertEq(transmuter.pendingPairedRevenue(), 0);
    }
    /// @notice Exercise the existing self exemption at the caller boundary. The
    ///         actual real-CDP reverse production path remains covered by Seam4.
    function test_ContractSelfRemainsFeeExempt() public {
        uint256 beforeCdt = cdt.balanceOf(BOB);
        uint256 beforePaired = usdc.balanceOf(address(transmuter));
        vm.startPrank(address(transmuter));
        usdc.approve(address(transmuter), _native(100e18));
        (uint256 received, uint256 fee) = transmuter.transmute(false, _native(100e18), BOB);
        vm.stopPrank();
        assertEq(received, 100e18);
        assertEq(fee, 0);
        assertEq(cdt.balanceOf(BOB) - beforeCdt, 100e18);
        assertEq(usdc.balanceOf(address(transmuter)), beforePaired, "self transfer preserves inventory");
        assertEq(transmuter.pendingPairedRevenue(), 0);
    }
    function test_LegacyFeeValidationRemainsCapped() public {
        vm.prank(OWNER);
        vm.expectRevert(Transmuter.UsageFeeAboveCap.selector);
        transmuter.updateOperationalConfig(5e16 + 1, 1e16, false, 1e17, 2e17, 14 days, 2 days);
        assertEq(transmuter.currentUtilizationFeeWad(), 5e14);
    }
    function test_LpFloorRevertsBeforePullWithExactNetRequest() public {
        vm.prank(OWNER);
        transmuter.setSwapAllowlisted(ALICE, true);
        uint256 deposited = transmuter.cumulativePairedDeposited();
        vm.prank(ALICE);
        transmuter.transmute(false, deposited, ALICE);
        vm.startPrank(ALICE);
        usdc.approve(address(transmuter), 0);
        vm.stopPrank();
        vm.prank(OWNER);
        transmuter.setSwapAllowlisted(ALICE, false);
        uint256 amount = _native(4_000e18);
        uint256 balance = usdc.balanceOf(ALICE);
        uint256 history = transmuter.transmuteHistoryLength();
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExceedsUsdcLpFloor.selector, deposited + amount - amount / 2000, deposited));
        transmuter.transmute(false, amount, BOB);
        assertEq(usdc.balanceOf(ALICE), balance);
        assertEq(transmuter.transmuteHistoryLength(), history);
        assertEq(transmuter.cumulativePairedSwappedIn(), deposited);
        assertEq(transmuter.pendingPairedRevenue(), 0);
    }
    function test_NativeFeeQuantum() public {
        _assertPaidSwap(1999, false);
        _assertPaidSwap(2000, false);
        _assertPaidSwap(2001, false);
    }
}

contract TransmuterFlatPublicFeeZeroDecimalTest is TransmuterFlatPublicFeeFixture {
    function _precision() internal pure override returns (uint8) { return 0; }
}
contract TransmuterFlatPublicFeeSixDecimalTest is TransmuterFlatPublicFeeFixture {
    function _precision() internal pure override returns (uint8) { return 6; }
    function test_SixDecimalHundredReceipt() public { _assertPaidSwap(100e6, false); }
}
contract TransmuterFlatPublicFeeEighteenDecimalTest is TransmuterFlatPublicFeeFixture {
    function _precision() internal pure override returns (uint8) { return 18; }
}
contract TransmuterFlatPublicFeeTwentyFourDecimalTest is TransmuterFlatPublicFeeFixture {
    function _precision() internal pure override returns (uint8) { return 24; }
    function test_SubCanonicalBoundaryRetainsDustAndDoesNotChargeZeroOutput() public {
        _assertPaidSwap(1_000_499, false);
        _assertPaidSwap(1_000_500, false);
        _assertPaidSwap(1_000_501, false);
    }
}
