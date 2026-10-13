// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {R40Collateral} from "./R40ZombieSenior.t.sol";

/// @notice Gas probe for the R40 fix: `enterVault`, `exitVault` and the
///         tranche move, measured the same way on the broken and the fixed
///         contract (raw selectors, so this file compiles against both).
///         Populated tranches (the steady-state path). Logs only; asserts
///         nothing about gas, so it never gates CI.
contract R40GasProbe is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant CDP = address(0xCDD);
    address internal constant A = address(0x1111);
    address internal constant B = address(0x2222);
    bytes32 internal constant ETH = bytes32("eth");
    bytes32 internal constant BTC = bytes32("btc");

    bytes4 internal constant LEGACY_UPDATE =
        bytes4(keccak256("requestTrancheUpdate(address,bytes32[],bool[],uint256[],bytes32[],bool[],uint256[])"));
    bytes4 internal constant NEW_UPDATE = bytes4(keccak256("requestTrancheUpdate(bytes32,bool,bytes32,bool,uint256)"));

    function setUp() public {
        vm.warp(10 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        MembraneToken paired = new MembraneToken("USDC", "USDC", OWNER);
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(new R40Collateral()),
            acquisition_contract: address(0),
            revenue_distributor: address(0xDDD),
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
        tr = new Transmuter(OWNER, address(0xB0B), cfg, IERC20(address(cdt)), IERC20(address(paired)));
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(A, 1e30);
        cdt.mint(B, 1e30);
        vm.stopPrank();
        vm.prank(A);
        cdt.approve(address(tr), type(uint256).max);
        vm.prank(B);
        cdt.approve(address(tr), type(uint256).max);
        // Populate both tranches so every measured call is steady-state.
        _enter(B, true, 1_000e18);
        _enter(B, false, 1_000e18);
        _enter(A, true, 1_000e18);
        _enter(A, false, 1_000e18);
    }

    function _one(bool j, uint256 v) internal pure returns (bytes32[] memory a, bool[] memory js, uint256[] memory vs) {
        a = new bytes32[](1);
        js = new bool[](1);
        vs = new uint256[](1);
        a[0] = ETH;
        js[0] = j;
        vs[0] = v;
    }

    function _enter(address u, bool j, uint256 amt) internal returns (uint256 g) {
        (bytes32[] memory a, bool[] memory js, uint256[] memory vs) = _one(j, amt);
        vm.prank(u);
        g = gasleft();
        tr.enterVault(u, amt, 0, a, js, vs, bytes32(0));
        g -= gasleft();
    }

    function test_gas_enterExitMove() public {
        uint256 gEnter = _enter(A, false, 500e18);

        (bytes32[] memory a, bool[] memory js, uint256[] memory vs) = _one(false, 100e18);
        vm.prank(A);
        uint256 g = gasleft();
        tr.exitVault(A, A, a, js, vs, Transmuter.WithdrawAs.CDT);
        uint256 gExit = g - gasleft();

        // Both moves: ETH senior -> EMPTY BTC junior (the only shape the
        // legacy by-count move accepted; a populated target tripped its rate
        // check). Legacy instant move (broken contract only).
        (bytes32[] memory aa, bool[] memory aj, uint256[] memory av) = _one(true, 10e18);
        aa[0] = BTC;
        (bytes32[] memory ra, bool[] memory rj, uint256[] memory rv) = _one(false, 10e18);
        vm.prank(A);
        g = gasleft();
        (bool legacyOk,) = address(tr).call(abi.encodeWithSelector(LEGACY_UPDATE, A, aa, aj, av, ra, rj, rv));
        uint256 gLegacy = g - gasleft();

        // New delayed move (fixed contract only): request + execute.
        vm.prank(A);
        g = gasleft();
        (bool reqOk, bytes memory ret) =
            address(tr).call(abi.encodeWithSelector(NEW_UPDATE, ETH, false, BTC, true, uint256(10e18)));
        uint256 gRequest = g - gasleft();
        uint256 gExecute;
        if (reqOk) {
            uint256 id = abi.decode(ret, (uint256));
            vm.warp(block.timestamp + 7 days);
            vm.prank(A);
            g = gasleft();
            tr.executeSwitch(id);
            gExecute = g - gasleft();
        }

        emit log_named_uint("gas enterVault (senior, populated)", gEnter);
        emit log_named_uint("gas exitVault (senior, populated)", gExit);
        emit log_named_uint("gas legacy requestTrancheUpdate (instant; 0 if absent)", legacyOk ? gLegacy : 0);
        emit log_named_uint("gas requestTrancheUpdate (file intent; 0 if absent)", reqOk ? gRequest : 0);
        emit log_named_uint("gas executeSwitch(TrancheMove) (apply; 0 if absent)", gExecute);
    }
}
