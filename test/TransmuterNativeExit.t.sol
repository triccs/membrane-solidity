// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {ICollateral} from "../contracts/interfaces/IPhaseD.sol";

contract NativeExitToken is MembraneToken {
    uint8 internal immutable tokenDecimals;

    constructor(string memory name_, string memory symbol_, address admin, uint8 decimals_)
        MembraneToken(name_, symbol_, admin)
    {
        tokenDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return tokenDecimals;
    }
}

contract NativeExitCollateral is ICollateral {
    function requireWithdrawAllowed(bytes32) external pure {}
    function requireBorrowAllowed(bytes32, uint256, uint256, uint256) external pure {}

    function currentMaxLTV(bytes32) external pure returns (uint256) {
        return 0;
    }

    function isAssetInOnboarding(bytes32) external pure returns (bool) {
        return false;
    }

    function isValidCollateral(bytes32) external pure returns (bool) {
        return true;
    }
}

contract TransmuterNativeExitTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant REVDIST = address(0xDDD);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    bytes32 internal constant ASSET = bytes32("eth");

    MembraneToken internal cdt;
    NativeExitToken internal paired;
    NativeExitCollateral internal collateral;
    Transmuter internal tr;

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new NativeExitToken("USDC", "USDC", OWNER, 6);
        collateral = new NativeExitCollateral();
        tr = _deploy(IERC20(address(paired)));

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(tr));
        paired.grantRole(paired.MINTER_ROLE(), OWNER);
        paired.grantRole(paired.BURNER_ROLE(), OWNER);
        cdt.mint(ALICE, 1_000_000e18);
        cdt.mint(BOB, 1_000_000e18);
        cdt.mint(REVDIST, 1_000_000e18);
        paired.mint(ALICE, 1_000_000 * _onePaired());
        paired.mint(BOB, 1_000_000 * _onePaired());
        vm.stopPrank();
    }

    function _config() internal view returns (Transmuter.TConfig memory) {
        return Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(collateral),
            acquisition_contract: address(0),
            revenue_distributor: REVDIST,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 0,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }

    function _deploy(IERC20 paired_) internal returns (Transmuter) {
        return new Transmuter(OWNER, GOV, _config(), IERC20(address(cdt)), paired_);
    }

    function _scale() internal view returns (uint256) {
        return 10 ** (18 - paired.decimals());
    }

    function _onePaired() internal view returns (uint256) {
        return 10 ** paired.decimals();
    }

    function _enter(address user, uint256 cdtAmount, uint256 pairedNative, uint256 stake) internal {
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory junior = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = ASSET;
        amounts[0] = stake;

        vm.startPrank(user);
        cdt.approve(address(tr), cdtAmount);
        paired.approve(address(tr), pairedNative);
        tr.enterVault(user, cdtAmount, pairedNative, assets, junior, amounts, bytes32(0));
        vm.stopPrank();
    }

    function _exit(address user, uint256 shares, Transmuter.WithdrawAs mode)
        internal
        returns (uint256 cdtOut, uint256 pairedOutNative)
    {
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory junior = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = ASSET;
        amounts[0] = shares;
        uint256 cdtBefore = cdt.balanceOf(user);
        uint256 pairedBefore = paired.balanceOf(user);
        vm.prank(user);
        tr.exitVault(user, user, assets, junior, amounts, mode);
        cdtOut = cdt.balanceOf(user) - cdtBefore;
        pairedOutNative = paired.balanceOf(user) - pairedBefore;
    }

    function test_R31PairedRoundTripExpandsPublicSwapBudgetAndReducesFee() public {
        uint256 originalDeposit = 1000 * _onePaired();
        _enter(ALICE, 5000e18, originalDeposit, 6000e18);
        assertFalse(tr.swapAllowlist(BOB));

        vm.startPrank(BOB);
        paired.approve(address(tr), type(uint256).max);
        (uint256 firstReceived, uint256 firstFee) = tr.transmute(false, 400 * _onePaired(), BOB);
        vm.stopPrank();
        assertEq(firstFee, 4 * _onePaired());
        assertEq(firstReceived, 396e18);
        uint256 swappedBefore = tr.cumulativePairedSwappedIn();
        assertEq(swappedBefore, 396 * _onePaired());
        assertEq(tr.cumulativePairedDeposited(), originalDeposit);

        uint256 laterOffer = 800 * _onePaired();
        uint256 baselineFee = laterOffer * tr.currentUtilizationFeeWad() / 1e18;
        uint256 baselineNet = laterOffer - baselineFee;
        assertGt(swappedBefore + baselineNet, originalDeposit);
        vm.expectRevert(
            abi.encodeWithSelector(Transmuter.ExceedsUsdcLpFloor.selector, swappedBefore + baselineNet, originalDeposit)
        );
        vm.prank(BOB);
        tr.transmute(false, laterOffer, BOB);
        assertEq(tr.cumulativePairedSwappedIn(), swappedBefore);

        uint256 userPairedBefore = paired.balanceOf(BOB);
        uint256 poolPairedBefore = paired.balanceOf(address(tr));
        uint256 pairedSideBefore = tr.pairedSideTotal();
        _enter(BOB, 0, originalDeposit, 1000e18);
        uint256 shares = tr.userTranches(BOB, ASSET, false);
        assertEq(shares, 1000e18);
        assertEq(tr.cumulativePairedDeposited(), 2 * originalDeposit);
        (uint256 cdtOut, uint256 pairedOut) = _exit(BOB, shares, Transmuter.WithdrawAs.PAIRED);
        assertEq(cdtOut, 0);
        assertEq(pairedOut, originalDeposit);
        assertEq(tr.userTranches(BOB, ASSET, false), 0);
        assertEq(paired.balanceOf(BOB), userPairedBefore);
        assertEq(paired.balanceOf(address(tr)), poolPairedBefore);
        // Side totals retire proportionally, even for a paired-only payout;
        // physical paired balances above establish the funding round trip.
        assertEq(tr.pairedSideTotal(), pairedSideBefore + uint256(1000e18) * 5000e18 / 7000e18);
        assertEq(tr.cumulativePairedSwappedIn(), swappedBefore);
        assertEq(tr.cumulativePairedDeposited(), 2 * originalDeposit);

        uint256 reducedFee = laterOffer * tr.currentUtilizationFeeWad() / 1e18;
        assertLt(reducedFee, baselineFee);
        uint256 userCdtBefore = cdt.balanceOf(BOB);
        vm.startPrank(BOB);
        paired.approve(address(tr), laterOffer);
        (uint256 received, uint256 fee) = tr.transmute(false, laterOffer, BOB);
        vm.stopPrank();
        assertEq(fee, reducedFee);
        assertEq(received, (laterOffer - fee) * _scale());
        assertEq(cdt.balanceOf(BOB) - userCdtBefore, received);
        assertEq(paired.balanceOf(BOB), userPairedBefore - laterOffer);
        uint256 swappedAfter = tr.cumulativePairedSwappedIn();
        assertEq(swappedAfter, swappedBefore + laterOffer - fee);
        assertGt(swappedAfter, originalDeposit);
        assertLe(swappedAfter, tr.cumulativePairedDeposited());
    }

    function test_constructorUsesConfiguredScaleAndEnterNormalizesNativeFunds() public {
        assertEq(tr.pairedAssetDecimals(), 6);
        assertEq(tr.pairedScale(), _scale());

        _enter(ALICE, 7e18, 3 * _onePaired(), 10e18);

        (uint256 supply, uint256 staked) = tr.trancheStates(ASSET, false);
        assertEq(supply, 10e18);
        assertEq(staked, 10e18);
        assertEq(tr.pairedSideTotal(), 3e18);
        assertEq(paired.balanceOf(address(tr)), 3 * _onePaired());
    }

    function test_constructorAcceptsNineteenDecimalsWithDownscaleDirection() public {
        NativeExitToken paired19 = new NativeExitToken("PAIR19", "PAIR19", OWNER, 19);
        Transmuter local = _deploy(IERC20(address(paired19)));
        assertEq(local.pairedAssetDecimals(), 19);
        assertEq(local.pairedScale(), 10);
    }

    function test_constructorAndExactPairedExitAcrossRepresentativeDecimals() public {
        uint8[6] memory decimalCases = [uint8(0), 6, 8, 12, 17, 18];

        for (uint256 i = 0; i < decimalCases.length; i++) {
            uint8 decimals_ = decimalCases[i];
            uint256 scale = 10 ** (18 - decimals_);
            uint256 pairedDepositNative = 2 * (10 ** decimals_);
            NativeExitToken token = new NativeExitToken("PAIR", "PAIR", OWNER, decimals_);
            Transmuter local = _deploy(IERC20(address(token)));

            vm.startPrank(OWNER);
            token.grantRole(token.MINTER_ROLE(), OWNER);
            token.mint(ALICE, pairedDepositNative);
            vm.stopPrank();

            bytes32[] memory assets = new bytes32[](1);
            bool[] memory junior = new bool[](1);
            uint256[] memory amounts = new uint256[](1);
            assets[0] = ASSET;
            amounts[0] = 2e18 + 7;
            vm.startPrank(ALICE);
            cdt.approve(address(local), 7);
            token.approve(address(local), pairedDepositNative);
            local.enterVault(ALICE, 7, pairedDepositNative, assets, junior, amounts, bytes32(0));

            amounts[0] = 1e18 + 7;
            uint256 cdtBefore = cdt.balanceOf(ALICE);
            uint256 pairedBefore = token.balanceOf(ALICE);
            local.exitVault(ALICE, ALICE, assets, junior, amounts, Transmuter.WithdrawAs.PAIRED);
            vm.stopPrank();

            uint256 cdtOut = cdt.balanceOf(ALICE) - cdtBefore;
            uint256 pairedOutNative = token.balanceOf(ALICE) - pairedBefore;
            assertEq(local.pairedAssetDecimals(), decimals_);
            assertEq(local.pairedScale(), scale);
            assertEq(pairedOutNative, (1e18 + 7) / scale);
            assertEq(cdtOut + pairedOutNative * scale, 1e18 + 7);
        }
    }

    function test_exitProportionalClampsRoundedTargetToExactFeasibleInterval() public {
        uint256 scale = _scale();
        _enter(ALICE, 2 * scale - 1, 1, 3 * scale - 1);

        (uint256 cdtOut, uint256 pairedOut) = _exit(ALICE, 2 * scale, Transmuter.WithdrawAs.PROPORTIONAL);

        // The raw ratio floors to zero native paired units, but zero would
        // require one more wei of CDT than the pool has. Clamp to one native
        // unit and pay the exact canonical remainder in CDT.
        assertEq(pairedOut, 1);
        assertEq(cdtOut, scale);
        assertEq(cdtOut + pairedOut * scale, 2 * scale);
    }

    function test_exitPairedPrefersMaximumNativePairedAndUsesCdtForDust() public {
        _enter(ALICE, 1e18 + 7, 2 * _onePaired(), 3e18 + 7);

        (uint256 cdtOut, uint256 pairedOut) = _exit(ALICE, 1e18 + 7, Transmuter.WithdrawAs.PAIRED);

        assertEq(pairedOut, _onePaired());
        assertEq(cdtOut, 7);
        assertEq(cdtOut + pairedOut * _scale(), 1e18 + 7);
    }

    function test_exitCdtFallsBackToPairedWhenNoCdtIsAvailable() public {
        _enter(ALICE, 0, 2 * _onePaired(), 2e18);

        (uint256 cdtOut, uint256 pairedOut) = _exit(ALICE, 1e18, Transmuter.WithdrawAs.CDT);

        assertEq(cdtOut, 0);
        assertEq(pairedOut, _onePaired());
        assertEq(cdtOut + pairedOut * _scale(), 1e18);
    }

    function test_exitCdtPrefersCdtWhenBothDenominationsCanCover() public {
        _enter(ALICE, 2e18, 2 * _onePaired(), 4e18);

        (uint256 cdtOut, uint256 pairedOut) = _exit(ALICE, 1e18 + 7, Transmuter.WithdrawAs.CDT);

        assertEq(cdtOut, 1e18 + 7);
        assertEq(pairedOut, 0);
    }

    function test_exitCdtCombinesAtExactNativeBoundary() public {
        _enter(ALICE, 4e17, 2 * _onePaired(), 24e17);

        (uint256 cdtOut, uint256 pairedOut) = _exit(ALICE, 1e18, Transmuter.WithdrawAs.CDT);

        assertEq(cdtOut, 4e17);
        assertEq(pairedOut, 6e17 / _scale());
        assertEq(cdtOut + pairedOut * _scale(), 1e18);
    }

    function test_exitNativePayoutNeverTouchesSeniorRefillEscrow() public {
        _enter(ALICE, 10e18, 10 * _onePaired(), 20e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 120e18);

        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 100e18);
        tr.refillSeniorClaim(ASSET, 100e18);
        vm.stopPrank();
        uint256 escrowBefore = tr.seniorRefillEscrow();

        _enter(BOB, 5e18, 95 * _onePaired(), 100e18);
        uint256 bobShares = tr.userTranches(BOB, ASSET, false);
        (uint256 supply, uint256 staked) = tr.trancheStates(ASSET, false);
        uint256 stake = (bobShares * staked) / supply;
        (uint256 cdtOut, uint256 pairedOut) = _exit(BOB, bobShares, Transmuter.WithdrawAs.PROPORTIONAL);

        assertEq(cdtOut + pairedOut * _scale(), stake);
        assertEq(tr.seniorRefillEscrow(), escrowBefore);
        assertGe(cdt.balanceOf(address(tr)), escrowBefore);

        uint256 aliceBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        tr.claimRefill(ASSET);
        assertEq(cdt.balanceOf(ALICE) - aliceBefore, escrowBefore);
    }

    function test_exitRevertsWhenStakeCannotBeRepresentedExactly() public {
        uint256 scale = _scale();
        _enter(ALICE, 0, 1, scale);
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, scale - 1);
        assertGt(paired.balanceOf(address(tr)) * scale, 1, "nominal value covers the stake");

        uint256 shares = tr.userTranches(ALICE, ASSET, false);
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory junior = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = ASSET;
        amounts[0] = shares;

        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(Transmuter.ExitPayoutNotRepresentable.selector, uint256(1), uint256(0), scale)
        );
        tr.exitVault(ALICE, ALICE, assets, junior, amounts, Transmuter.WithdrawAs.PAIRED);

        assertEq(tr.userTranches(ALICE, ASSET, false), shares);
        assertEq(paired.balanceOf(address(tr)), 1);
    }

    function test_exitEighteenDecimalPairedRegression() public {
        MembraneToken paired18 = new MembraneToken("PAIR18", "PAIR18", OWNER);
        Transmuter tr18 = _deploy(IERC20(address(paired18)));
        vm.startPrank(OWNER);
        paired18.grantRole(paired18.MINTER_ROLE(), OWNER);
        paired18.mint(ALICE, 2e18);
        vm.stopPrank();

        bytes32[] memory assets = new bytes32[](1);
        bool[] memory junior = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = ASSET;
        amounts[0] = 2e18;
        vm.startPrank(ALICE);
        paired18.approve(address(tr18), 2e18);
        tr18.enterVault(ALICE, 0, 2e18, assets, junior, amounts, bytes32(0));
        amounts[0] = 1e18;
        tr18.exitVault(ALICE, ALICE, assets, junior, amounts, Transmuter.WithdrawAs.PAIRED);
        vm.stopPrank();

        assertEq(tr18.pairedScale(), 1);
        assertEq(paired18.balanceOf(ALICE), 1e18);
    }

    function test_exitZeroPairedRegressionFallsBackToCdt() public {
        Transmuter trZero = _deploy(IERC20(address(0)));
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory junior = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = ASSET;
        amounts[0] = 1e18;
        uint256 before = cdt.balanceOf(ALICE);

        vm.startPrank(ALICE);
        cdt.approve(address(trZero), 1e18);
        trZero.enterVault(ALICE, 1e18, 0, assets, junior, amounts, bytes32(0));
        trZero.exitVault(ALICE, ALICE, assets, junior, amounts, Transmuter.WithdrawAs.PAIRED);
        vm.stopPrank();

        assertEq(trZero.pairedScale(), 1);
        assertEq(cdt.balanceOf(ALICE), before);
    }

    function test_exitVaultCdtExcludesUnallocatedPairedRevenue() public {
        _assertExitExcludesUnallocatedPairedRevenue(Transmuter.WithdrawAs.CDT);
    }

    function test_exitVaultPairedExcludesUnallocatedPairedRevenue() public {
        _assertExitExcludesUnallocatedPairedRevenue(Transmuter.WithdrawAs.PAIRED);
    }

    function test_exitVaultProportionalExcludesUnallocatedPairedRevenue() public {
        _assertExitExcludesUnallocatedPairedRevenue(Transmuter.WithdrawAs.PROPORTIONAL);
    }

    /// @dev The reserve is larger than the user's entire stake. If exit
    ///      selection treated it as free liquidity, PAIRED would consume the
    ///      reserve and PROPORTIONAL would skew toward it. All modes must
    ///      instead settle exclusively from the user's one-CDT/one-paired
    ///      backing and leave the native-unit reserve untouched.
    function _assertExitExcludesUnallocatedPairedRevenue(Transmuter.WithdrawAs mode) internal {
        uint256 pairedUnit = _onePaired();
        uint256 reserve = 3 * pairedUnit;
        _enter(ALICE, 1e18, pairedUnit, 2e18);

        vm.prank(OWNER);
        paired.mint(REVDIST, reserve);
        vm.startPrank(REVDIST);
        paired.approve(address(tr), reserve);
        tr.acceptPairedRevenue(reserve);
        vm.stopPrank();

        (uint256 cdtOut, uint256 pairedOut) = _exit(ALICE, 2e18, mode);

        assertEq(cdtOut, 1e18, "exit used a non-free denomination balance");
        assertEq(pairedOut, pairedUnit, "exit consumed reserved paired revenue");
        assertEq(tr.unallocatedPairedRevenue(), reserve, "reserve accounting changed");
        assertEq(paired.balanceOf(address(tr)), reserve, "reserved paired tokens left custody");
        assertEq(tr.userTranches(ALICE, ASSET, false), 0, "full exit did not burn all shares");
    }
}
