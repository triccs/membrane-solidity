// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {ProdLikeCollateral} from "./R40Review.t.sol";

/// @notice I3 for the NEW mechanism: the TrancheMove wait binds an ADDRESS,
///         not the shares. The request-time balance check (R25 hygiene) is
///         defeated by moving the shares out after filing, and fresh shares
///         are moved through a ripe intent minutes after they were minted.
contract R40ReviewLaunderTest is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant CDP = address(0xCDD);
    address internal constant A = address(0x1111); // holds the ripe intent
    address internal constant A2 = address(0x1112); // attacker's parking address
    address internal constant FRESH = address(0x5555); // fresh junior depositor

    bytes32 internal constant ETH = bytes32("eth");
    uint64 internal constant PERIOD = 7 days;

    function setUp() public {
        vm.warp(10 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        MembraneToken paired = new MembraneToken("USDC", "USDC", OWNER);
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(new ProdLikeCollateral()),
            acquisition_contract: address(0),
            revenue_distributor: address(0xDDD),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: PERIOD,
            switching_execution_window: 2 days
        });
        tr = new Transmuter(OWNER, address(0xB0B), cfg, IERC20(address(cdt)), IERC20(address(paired)));
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(A, 1e30);
        cdt.mint(FRESH, 1e30);
        vm.stopPrank();
    }

    function _enter(address u, bool j, uint256 amt) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory js = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ETH;
        js[0] = j;
        v[0] = amt;
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        tr.enterVault(u, amt, 0, a, js, v, bytes32(0));
        vm.stopPrank();
    }

    function test_F3b_freshSharesMoveThroughARipeIntentAfterOneHour() public {
        _enter(A, true, 1_000e18);
        uint256 vt = tr.userTranches(A, ETH, true);
        vm.prank(A);
        uint256 id = tr.requestTrancheUpdate(ETH, true, ETH, false, vt);
        // Hygiene defeated: the filed shares leave A right after filing.
        vm.prank(A);
        tr.transferDepositOwnership(A, A2, ETH, true, vt);
        assertEq(tr.userTranches(A, ETH, true), 0);

        // One hour before the window opens, a FRESH junior position appears.
        vm.warp(vm.getBlockTimestamp() + PERIOD - 1 hours);
        _enter(FRESH, true, 1_000e18);
        uint256 mintedAt = vm.getBlockTimestamp();
        uint256 fvt = tr.userTranches(FRESH, ETH, true);
        vm.prank(FRESH);
        tr.transferDepositOwnership(FRESH, A, ETH, true, fvt);

        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.prank(A);
        tr.executeSwitch(id);
        emit log_named_uint("seconds the moved shares waited", vm.getBlockTimestamp() - mintedAt);
        assertEq(vm.getBlockTimestamp() - mintedAt, 1 hours, "fresh shares waited 1 hour, not 7 days");
        assertEq(tr.userTranches(A, ETH, true), 0, "fresh junior shares left junior");
        assertGt(tr.userTranches(A, ETH, false), 0, "and arrived in senior");
        assertEq(tr.userTranches(A2, ETH, true), vt, "the original filed shares never moved");
    }
}
