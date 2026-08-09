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

/// @dev Stand-in transmuter: holds CDT and reports a settable reserved escrow.
contract MockTransmuter {
    uint256 public seniorRefillEscrow;

    function setEscrow(uint256 v) external {
        seniorRefillEscrow = v;
    }
}

contract TranchePotAdapterTest is Test {
    TU internal cdt;
    MockTransmuter internal tr;
    address internal TRANSMUTER;
    TranchePotAdapter internal adapter;

    function setUp() public {
        cdt = new TU();
        tr = new MockTransmuter();
        TRANSMUTER = address(tr);
        adapter = new TranchePotAdapter(address(cdt), TRANSMUTER);
    }

    function test_usableCdt_reportsFreeBalance() public {
        assertEq(adapter.usableCdt(), 0);
        cdt.mint(TRANSMUTER, 500e18);
        assertEq(adapter.usableCdt(), 500e18, "free pot CDT (registry applies the 80% haircut)");
        // A swap-drained pot deflates the reported depth (never a phantom fill).
        vm.prank(TRANSMUTER);
        cdt.transfer(address(0xdead), 200e18);
        assertEq(adapter.usableCdt(), 300e18);
    }

    /// @dev REGRESSION (C6, `invariant_escrow_is_backed`): `seniorRefillEscrow`
    ///      is CDT already promised to senior-refill claimants but sitting in the
    ///      same ERC20 balance. Reporting the RAW balance let the registry's 80%
    ///      haircut still exceed `balance - escrow`, so a virtual fill could draw
    ///      straight through the escrow and leave a later `claimRefill` unbacked.
    function test_usableCdt_excludesReservedEscrow() public {
        cdt.mint(TRANSMUTER, 1_000e18);
        tr.setEscrow(900e18);
        // Raw would be 1000 (and 80% of it = 800 > the 100 actually free).
        assertEq(adapter.usableCdt(), 100e18, "free = balance - reserved escrow");
    }

    function test_usableCdt_zeroFloorsWhenEscrowExceedsBalance() public {
        cdt.mint(TRANSMUTER, 100e18);
        tr.setEscrow(400e18);
        assertEq(adapter.usableCdt(), 0, "never underflows; understatement is the safe direction");
    }

    function test_constructor_rejectsZero() public {
        vm.expectRevert(TranchePotAdapter.ZeroAddress.selector);
        new TranchePotAdapter(address(0), TRANSMUTER);
        vm.expectRevert(TranchePotAdapter.ZeroAddress.selector);
        new TranchePotAdapter(address(cdt), address(0));
    }
}
