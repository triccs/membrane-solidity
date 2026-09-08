// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice CANDIDATE tracks from the line-spread research (test/LineSpreadSim.t.sol,
/// research/line-spread-tracks.md). Not wired into any tier — promotion into
/// TrackData.sol is a game-design decision.
///
/// Design rule these encode (measured 2026-08-29): every alternate racing line
/// must be texture-distinct (goo stripes here) so it owns its <=625-state
/// local-observation Q-rows, and near-equal in BFS length so progress shaping
/// doesn't suppress it. Symmetric untextured alternates are unlearnable.
library TrackDataCandidates {
    /// 13x13, 1 start, par 19. Two lines: north 19 steps (goo-lined descent),
    /// south 21 steps (plain ascent). Measured: 10/10 brains converged (0 duds),
    /// 7/3 line split, faster line wins 76% of gap>=1 duels at eps 4.
    function VENTURI() internal pure returns (uint8 w, uint8 h, bytes memory tiles) {
        return (13, 13, hex"11111111111111111111111111111010101010101010101010111110121111111111111112101111101211111111111111121011111012111111111111111210111118121111111111111112101111101211111111111111111411111012111111111111111110111110121111111111111111101111101211111111111111111011111012111111111111111110111110101010101010101010101111111111111111111111111111");
    }

    /// 13x13, 2 equidistant starts (rows 3 and 9), par 13, disjoint corridors
    /// merging at the finish. Measured: with training as-is (always starts[0])
    /// the second corridor is a per-race lottery (faster brain wins only 54%);
    /// with rotation training on single-start variants it becomes a real skill
    /// axis (70%). Deploy only together with rotation training.
    function TWINSTART() internal pure returns (uint8 w, uint8 h, bytes memory tiles) {
        return (13, 13, hex"11111111111111111111111111111111111111111111111111111111111111111111111111111111181010101010101010101011111111111111111111111210111111111111111111111112101111111111111111111111111411111111111111111111111110111111111111111111111111101111181010101010101010101011111111111111111111111111111111111111111111111111111111111111111111111111111111");
    }
}
