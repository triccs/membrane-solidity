// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

contract Multiline {
    function probe(bool stop) external pure returns (uint256 result) {
        if (stop) {
            result = 7;
            return result;
        }
        return 9;
    }
}
