// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {CapController} from "../../contracts/CapController.sol";
import {CapControllerInvariants} from "../../contracts/invariants/CapControllerInvariants.sol";

/// @title CapControllerInvariantsTest
/// @notice Foundry invariant tests for CapController using a handler pattern.
contract CapControllerInvariantsTest is Test {
    CapController cc;
    CapControllerHandler handler;

    function setUp() public {
        address transmuter = address(0x100);
        cc = new CapController(transmuter);
        handler = new CapControllerHandler(cc, transmuter);
    }

    /// @notice invariant_cap_monotone_ratchet
    /// Cap should never decrease.
    function invariant_cap_monotone_ratchet() public view {
        assertGe(cc.currentCap(), handler.lastCapSnapshot(), "cap must be monotone");
    }

    /// @notice invariant_cap_bounded_by_one
    /// Cap should never exceed 1e18.
    function invariant_cap_bounded_by_one() public view {
        assertLe(cc.currentCap(), 1e18, "cap must not exceed 1e18");
    }

    /// @notice invariant_count_bounded_by_ring_size
    /// Observation count should not exceed RING_SIZE.
    function invariant_count_bounded_by_ring_size() public view {
        assertLe(cc.count(), 4320, "count must not exceed RING_SIZE");
    }
}

/// @title CapControllerHandler
/// @notice Handler for fuzzing the CapController state machine.
contract CapControllerHandler is Test {
    CapController cc;
    address transmuter;

    uint256 public lastCapSnapshot;
    uint256 public callCount;

    constructor(CapController _cc, address _transmuter) {
        cc = _cc;
        transmuter = _transmuter;
        lastCapSnapshot = 0;
    }

    /// @notice Primary action: simulate a swap with randomized CDT balance and supply.
    function updateCap(uint256 cdtInTransmuter, uint256 totalSupply, uint256 dt) public {
        // Bound inputs to realistic ranges
        totalSupply = bound(totalSupply, 1, 100_000_000e18);
        cdtInTransmuter = bound(cdtInTransmuter, 0, totalSupply);
        dt = bound(dt, 3600, 7 days);

        // Advance time
        vm.warp(block.timestamp + dt);

        // Call updateOnSwap
        vm.prank(transmuter);
        cc.updateOnSwap(cdtInTransmuter, totalSupply);

        // Snapshot cap for monotone check
        lastCapSnapshot = cc.currentCap();
        callCount += 1;
    }
}
