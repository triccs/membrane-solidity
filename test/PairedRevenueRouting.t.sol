// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

contract PairedRevenueToken is MembraneToken {
    uint8 private immutable _decimals;

    constructor(uint8 decimals_, address admin) MembraneToken("Paired", "PAIR", admin) {
        _decimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }
}

contract PairedRevenueRoutingTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant FOUNDER = address(0xF0);
    address internal constant UNAUTHORIZED = address(0xBAD);
    bytes32 internal constant ASSET = bytes32("eth");

    function _split() internal pure returns (RevenueDistributor.RevenueSplit memory) {
        return RevenueDistributor.RevenueSplit({
            disco_ratio: 16e16, junior_ratio: 50e16, senior_ratio: 30e16, reserve_ratio: 4e16
        });
    }

    function _config(address rd) internal pure returns (Transmuter.TConfig memory) {
        return Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(0),
            acquisition_contract: address(0),
            revenue_distributor: rd,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("PAIR"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: true,
            revenue_distributor_fee_percentage: 5e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }

    function _deploy(uint8 decimals_)
        internal
        returns (MembraneToken cdt, PairedRevenueToken paired, RevenueDistributor rd, Transmuter tr)
    {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new PairedRevenueToken(decimals_, OWNER);
        rd = new RevenueDistributor(
            OWNER, GOV, IERC20(address(cdt)), _split(), FOUNDER, uint64(block.timestamp + 30 days)
        );
        tr = new Transmuter(OWNER, GOV, _config(address(rd)), IERC20(address(cdt)), IERC20(address(paired)));

        vm.startPrank(OWNER);
        rd.initialize(CDP, address(0), address(tr));
        rd.setTransmuterOnlyRevenueSource(address(this), true);
        paired.grantRole(paired.MINTER_ROLE(), OWNER);
        vm.stopPrank();
    }

    function test_recordPairedRevenueRoutesExactNativeUnitsAcrossDecimalsWithoutSplitOrFee() public {
        uint8[5] memory decimalCases = [uint8(0), 6, 8, 17, 18];

        for (uint256 i = 0; i < decimalCases.length; i++) {
            (MembraneToken cdt, PairedRevenueToken paired, RevenueDistributor rd, Transmuter tr) =
                _deploy(decimalCases[i]);
            uint256 amount = 7 * (10 ** decimalCases[i]) + 1;

            vm.prank(OWNER);
            paired.mint(address(this), amount);
            paired.approve(address(rd), amount);

            uint256 sourceBefore = paired.balanceOf(address(this));
            uint256 founderBefore = paired.balanceOf(FOUNDER);
            rd.recordPairedRevenue(amount);

            assertEq(sourceBefore - paired.balanceOf(address(this)), amount);
            assertEq(paired.balanceOf(address(rd)), 0);
            assertEq(paired.allowance(address(rd), address(tr)), 0);
            assertEq(paired.balanceOf(address(tr)), amount);
            assertEq(tr.unallocatedPairedRevenue(), amount);
            assertEq(tr.pendingPairedRevenue(), 0);
            assertEq(tr.undistributedFees(), 0);
            assertEq(tr.cumulativeVolume(), 0);
            assertEq(paired.balanceOf(FOUNDER), founderBefore);
            assertEq(cdt.balanceOf(FOUNDER), 0);
            assertEq(rd.epochRevenueAccumulation(ASSET), 0);
            assertEq(rd.perAssetRevenueAttribution(ASSET), 0);
            assertEq(rd.reserveAccumulation(), 0);
        }
    }

    function test_recordPairedRevenueAuthorizationAndToggleAreAtomic() public {
        (, PairedRevenueToken paired, RevenueDistributor rd, Transmuter tr) = _deploy(6);
        uint256 amount = 3e6;
        vm.prank(OWNER);
        paired.mint(UNAUTHORIZED, amount);
        vm.startPrank(UNAUTHORIZED);
        paired.approve(address(rd), amount);
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, UNAUTHORIZED));
        rd.recordPairedRevenue(amount);
        vm.stopPrank();

        assertEq(paired.balanceOf(UNAUTHORIZED), amount);
        assertEq(paired.balanceOf(address(rd)), 0);
        assertEq(paired.balanceOf(address(tr)), 0);
        assertEq(tr.unallocatedPairedRevenue(), 0);

        vm.prank(OWNER);
        rd.setTransmuterOnlyRevenueSource(address(this), false);
        vm.expectRevert(abi.encodeWithSelector(RevenueDistributor.NotAuthorized.selector, address(this)));
        rd.recordPairedRevenue(1);
    }

    function test_acceptPairedRevenueRejectsDirectCallerAndZeroAmount() public {
        (, PairedRevenueToken paired, RevenueDistributor rd, Transmuter tr) = _deploy(0);

        vm.expectRevert(Transmuter.NotRevenueDistributor.selector);
        tr.acceptPairedRevenue(1);

        vm.expectRevert(RevenueDistributor.ZeroAmount.selector);
        rd.recordPairedRevenue(0);
        assertEq(paired.balanceOf(address(tr)), 0);
    }

    function test_pairedPathDoesNotChangeExistingCdtRecordRevenueAccounting() public {
        (MembraneToken cdt, PairedRevenueToken paired, RevenueDistributor rd, Transmuter tr) = _deploy(6);
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(address(rd), 11e18);
        rd.setRevenueSource(address(this), true);
        paired.mint(address(this), 2e6);
        vm.stopPrank();

        rd.recordRevenue(ASSET, 11e18);
        paired.approve(address(rd), 2e6);
        rd.recordPairedRevenue(2e6);

        assertEq(rd.epochRevenueAccumulation(ASSET), 11e18);
        assertEq(rd.perAssetRevenueAttribution(ASSET), 11e18);
        assertEq(cdt.balanceOf(address(rd)), 11e18);
        assertEq(paired.balanceOf(address(rd)), 0);
        assertEq(paired.balanceOf(address(tr)), 2e6);
        assertEq(tr.unallocatedPairedRevenue(), 2e6);
        assertEq(tr.pendingPairedRevenue(), 0);
    }

    function test_recordPairedRevenueRejectsTransmuterWithoutPairedAssetBeforePull() public {
        vm.warp(1 days);
        MembraneToken cdt = new MembraneToken("CDT", "CDT", OWNER);
        RevenueDistributor rd = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), _split(), address(0), 0);
        Transmuter tr = new Transmuter(OWNER, GOV, _config(address(rd)), IERC20(address(cdt)), IERC20(address(0)));
        vm.startPrank(OWNER);
        rd.initialize(CDP, address(0), address(tr));
        rd.setTransmuterOnlyRevenueSource(address(this), true);
        vm.stopPrank();

        vm.expectRevert(RevenueDistributor.PairedAssetUnavailable.selector);
        rd.recordPairedRevenue(1);
    }

    function test_unallocatedPairedRevenueIsSeparateAndCannotFundCdtToPairedOutflow() public {
        (MembraneToken cdt, PairedRevenueToken paired, RevenueDistributor rd, Transmuter tr) = _deploy(6);
        uint256 reserve = 2e6;

        vm.prank(OWNER);
        paired.mint(address(this), reserve);
        paired.approve(address(rd), reserve);
        rd.recordPairedRevenue(reserve);

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(CDP, 1e18);
        vm.stopPrank();
        vm.startPrank(CDP);
        cdt.approve(address(tr), 1e18);
        vm.expectRevert(Transmuter.InsufficientPairedBalance.selector);
        tr.transmute(true, 1e18, CDP);
        vm.stopPrank();

        vm.prank(OWNER);
        paired.mint(address(tr), 1e6);
        vm.prank(CDP);
        tr.transmute(true, 1e18, CDP);

        assertEq(paired.balanceOf(CDP), 1e6);
        assertEq(paired.balanceOf(address(tr)), reserve);
        assertEq(tr.unallocatedPairedRevenue(), reserve);
        assertEq(tr.pendingPairedRevenue(), 0);

        (, uint256 usablePaired) = tr.vaultInfoForAcquisition();
        assertEq(usablePaired, 0);
    }
}
