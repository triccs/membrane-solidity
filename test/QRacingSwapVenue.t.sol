// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {
    MockERC20,
    WETH9,
    MinimalV2Factory,
    MinimalV2Pair,
    MinimalV2Router02
} from "../contracts/qracing/mocks/MinimalV2Dex.sol";

/// @title QRacingSwapVenueTest — proves the anvil DEX scaffolding quotes and
///        swaps CDT out for USDC/ETH exactly as the frontend fee path needs.
contract QRacingSwapVenueTest is Test {
    MockERC20 internal cdt; // 18dp stand-in for the CDT fee asset
    MockERC20 internal usdc; // 6dp
    WETH9 internal weth;
    MinimalV2Factory internal factory;
    MinimalV2Router02 internal router;

    address internal cdtUsdcPair;
    address internal cdtWethPair;

    address internal user = address(0x5151);

    function setUp() public {
        cdt = new MockERC20("Membrane CDT", "CDT", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new WETH9();
        factory = new MinimalV2Factory();
        router = new MinimalV2Router02(address(factory), address(weth));

        cdtUsdcPair = factory.createPair(address(cdt), address(usdc));
        cdt.mint(cdtUsdcPair, 1_000_000e18);
        usdc.mint(cdtUsdcPair, 1_000_000e6);
        MinimalV2Pair(cdtUsdcPair).mint(address(this));

        cdtWethPair = factory.createPair(address(cdt), address(weth));
        cdt.mint(cdtWethPair, 1_000_000e18);
        weth.deposit{value: 250 ether}();
        weth.transfer(cdtWethPair, 250 ether);
        MinimalV2Pair(cdtWethPair).mint(address(this));
    }

    function test_SwapUsdcForExactCdt() public {
        uint256 wantCdt = 25e18; // the mint fee
        address[] memory path = new address[](2);
        path[0] = address(usdc);
        path[1] = address(cdt);

        uint256[] memory amounts = router.getAmountsIn(wantCdt, path);
        // ~25 USDC + 0.30% fee at ~$1 parity; sanity-bound it.
        assertApproxEqAbs(amounts[0], 25e6, 1e6, "usdc-in near 25");

        usdc.mint(user, amounts[0]);
        vm.startPrank(user);
        usdc.approve(address(router), amounts[0]);
        router.swapTokensForExactTokens(wantCdt, amounts[0], path, user, block.timestamp + 1);
        vm.stopPrank();

        assertEq(cdt.balanceOf(user), wantCdt, "exact CDT out");
    }

    function test_SwapEthForExactCdt() public {
        uint256 wantCdt = 25e18;
        address[] memory path = new address[](2);
        path[0] = address(weth);
        path[1] = address(cdt);

        uint256[] memory amounts = router.getAmountsIn(wantCdt, path);
        vm.deal(user, 1 ether);

        uint256 ethBefore = user.balance;
        vm.prank(user);
        router.swapETHForExactTokens{value: amounts[0]}(wantCdt, path, user, block.timestamp + 1);

        assertEq(cdt.balanceOf(user), wantCdt, "exact CDT out");
        assertEq(user.balance, ethBefore - amounts[0], "spent exactly quoted ETH");
    }
}
