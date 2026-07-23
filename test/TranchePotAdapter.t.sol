// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TranchePotAdapter} from "../contracts/TranchePotAdapter.sol";

contract TU is ERC20 {
    constructor() ERC20("CDT", "CDT") {}

    function mint(address to, uint256 v) external {
        _mint(to, v);
    }
}

contract TranchePotAdapterTest is Test {
    TU internal cdt;
    address internal constant TRANSMUTER = address(0x7A2);
    TranchePotAdapter internal adapter;

    function setUp() public {
        cdt = new TU();
        adapter = new TranchePotAdapter(address(cdt), TRANSMUTER);
    }

    function test_usableCdt_reportsTransmuterBalance() public {
        assertEq(adapter.usableCdt(), 0);
        cdt.mint(TRANSMUTER, 500e18);
        assertEq(adapter.usableCdt(), 500e18, "raw pot CDT (registry applies the 80% haircut)");
        // A swap-drained pot deflates the reported depth (never a phantom fill).
        vm.prank(TRANSMUTER);
        cdt.transfer(address(0xdead), 200e18);
        assertEq(adapter.usableCdt(), 300e18);
    }

    function test_constructor_rejectsZero() public {
        vm.expectRevert(TranchePotAdapter.ZeroAddress.selector);
        new TranchePotAdapter(address(0), TRANSMUTER);
        vm.expectRevert(TranchePotAdapter.ZeroAddress.selector);
        new TranchePotAdapter(address(cdt), address(0));
    }
}
