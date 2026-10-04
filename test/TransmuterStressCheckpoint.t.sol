// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TransmuterTest} from "./Transmuter.t.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {LiquidityStressController} from "../contracts/LiquidityStressController.sol";

/// @dev Records the Transmuter's free paired balance at every checkpoint, so
///      a test can prove one call lands BEFORE the state change and one AFTER.
contract RecordingStressIndex {
    Transmuter public tr;
    bool public down;
    uint256[] public seenPaired;

    constructor(Transmuter tr_) {
        tr = tr_;
    }

    function setDown(bool d) external {
        down = d;
    }

    function calls() external view returns (uint256) {
        return seenPaired.length;
    }

    function checkpoint() external returns (uint256) {
        require(!down, "index down");
        (, uint256 p) = tr.vaultInfoForAcquisition();
        seenPaired.push(p);
        return 0;
    }

    function cumulativeNow() external pure returns (uint256) {
        return 0;
    }
}

contract StressMockEngine {
    uint64 public lastShortfallAt;

    function stamp() external {
        lastShortfallAt = uint64(block.timestamp);
    }
}

/// @notice R16: Transmuter liquidity entrypoints checkpoint the stress gate
///         before and after, so the gate opens in the same tx whichever of
///         util / shortfall arrives second; a broken controller never bricks.
contract TransmuterStressCheckpointTest is TransmuterTest {
    function _wire(address c) internal {
        vm.prank(OWNER);
        tr.setStressController(c);
    }

    function test_transmute_checkpointsBeforeAndAfter() public {
        RecordingStressIndex idx = new RecordingStressIndex(tr);
        _wire(address(idx));
        _seedCdt(1000e18);
        vm.startPrank(ALICE);
        paired.approve(address(tr), 100e18);
        tr.transmute(false, 100e18, ALICE);
        vm.stopPrank();
        assertEq(idx.calls(), 2, "one checkpoint each side");
        assertLt(idx.seenPaired(0), idx.seenPaired(1), "pre sees old state, post sees new");
    }

    function test_enterAndExit_checkpoint() public {
        RecordingStressIndex idx = new RecordingStressIndex(tr);
        _wire(address(idx));
        _enter(ALICE, ASSET, false, 1000e18);
        assertEq(idx.calls(), 2);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        v[0] = 500e18;
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL);
        assertEq(idx.calls(), 4);
    }

    function test_revertingController_neverBricks() public {
        RecordingStressIndex idx = new RecordingStressIndex(tr);
        _wire(address(idx));
        idx.setDown(true);
        _enter(ALICE, ASSET, false, 1000e18);
        assertEq(_seniorShares(ALICE, ASSET), 1000e18);
    }

    /// The owner's question: the shortfall already happened, util crosses
    /// second (here: a deposit with no paired inventory pushes util to 100%).
    /// The post-call checkpoint opens the gate in that same transaction.
    function test_utilArrivesSecond_gateOpensInSameTx() public {
        StressMockEngine eng = new StressMockEngine();
        LiquidityStressController c = new LiquidityStressController(address(tr), address(eng));
        _wire(address(c));
        eng.stamp();
        assertFalse(c.stressed(), "no util yet");
        _enter(ALICE, ASSET, false, 1000e18);
        assertEq(c.gateOpenedAt(), block.timestamp, "opened by the deposit's own checkpoint");
    }

    function test_setStressController_ownerOnly_setOnce_mustBeContract() public {
        RecordingStressIndex idx = new RecordingStressIndex(tr);
        vm.expectRevert();
        tr.setStressController(address(idx));
        vm.prank(OWNER);
        vm.expectRevert(Transmuter.StressControllerNotContract.selector);
        tr.setStressController(address(0xE0A));
        _wire(address(idx));
        vm.prank(OWNER);
        vm.expectRevert();
        tr.setStressController(address(idx));
    }
}
