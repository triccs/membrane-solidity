// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;
import {Test, console2} from "forge-std/Test.sol";

/// Does widening the Q-value type cost extra storage on the EVM?
/// int8[4]=4B, int32[4]=16B, int64[4]=32B — all <= one 32-byte slot.
contract Slots {
    mapping(uint256 => mapping(uint32 => int8[4]))  q8;
    mapping(uint256 => mapping(uint32 => int32[4])) q32;
    mapping(uint256 => mapping(uint32 => int64[4])) q64;
    function w8(uint32 h)  external { q8[1][h]  = [int8(1), 2, 3, 4]; }
    function w32(uint32 h) external { q32[1][h] = [int32(1), 2, 3, 4]; }
    function w64(uint32 h) external { q64[1][h] = [int64(1), 2, 3, 4]; }
}

contract SlotTest is Test {
    function test_widening_is_free() public {
        Slots s = new Slots();
        uint256 g;
        g = gasleft(); s.w8(1);  console2.log("cold int8[4] ", g - gasleft());
        g = gasleft(); s.w32(2); console2.log("cold int32[4]", g - gasleft());
        g = gasleft(); s.w64(3); console2.log("cold int64[4]", g - gasleft());
        // warm (update) costs
        g = gasleft(); s.w8(1);  console2.log("warm int8[4] ", g - gasleft());
        g = gasleft(); s.w64(3); console2.log("warm int64[4]", g - gasleft());
    }
}
