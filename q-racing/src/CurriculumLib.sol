// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "./TrackManager.sol";
import {TileTable} from "./TileTable.sol";

/// @title CurriculumLib — registration-time helpers of the probe-gated curriculum
/// @notice EXTERNAL library (deployed once, linked into WorldCampaign) so the
///         optimal-time BFS and the tile hashing — registration-only code — do
///         not spend WorldCampaign's EIP-170 budget. Owner ruling 2026-09-30
///         (research/campaign-trials.md §4): a rung graduates on a PROBE of fresh
///         draws from its track family, each race scored against a multiple of
///         that draw's own optimal time; the Trial is a pool of family draws
///         scored the same way. Both need each pool track's time-optimal finish
///         (CampaignLib.optimalTicks), computed here once, on-chain, at
///         registration — never supplied by the registrar.
///
///         Pool entries are packed uint256: trackId << 16 | optimalTicks.
///
///         THE TILE GUARD (owner ruling 2026-09-30 #3): the old "trial is never a
///         rung" check compared track IDS, and W2's registered Trial was a
///         byte-identical re-draw of two of its rungs (research/campaign-
///         trials.md §2.1). Certification is transfer only if the evaluated
///         track's TILES differ from every trained track's tiles — so every
///         probe-pool and Trial-pool track (and a legacy single trialTrack) is
///         compared by keccak256(w, h, tiles) against every rung.
library CurriculumLib {
    error DuplicateTiles(uint256 trackId);
    error UnsolvableTrack(uint256 trackId);

    function tileHash(TrackManager tm, uint256 trackId) public view returns (bytes32) {
        (uint8 w, uint8 h,, bytes memory tiles,,) = tm.getTrack(trackId);
        return keccak256(abi.encodePacked(w, h, tiles));
    }

    function tileHashes(TrackManager tm, uint256[] memory ids) public view returns (bytes32[] memory hs) {
        hs = new bytes32[](ids.length);
        for (uint256 i; i < ids.length; i++) hs[i] = tileHash(tm, ids[i]);
    }

    /// Revert unless `trackId`'s tiles differ from every hash in `trained`.
    function requireUnseen(TrackManager tm, uint256 trackId, bytes32[] memory trained) public view {
        bytes32 hsh = tileHash(tm, trackId);
        for (uint256 i; i < trained.length; i++) {
            if (trained[i] == hsh) revert DuplicateTiles(trackId);
        }
    }

    /// Pack a pool: each track is tile-checked against the trained rungs and
    /// given its time-optimal finish (the per-race bar is a multiple of it).
    /// `eventCount` pools (W5/W6: scored on events against a world-level
    /// minimum, research/campaign-trials.md §11) are tile-checked only and
    /// packed with 0.
    function packPool(TrackManager tm, uint256[] memory ids, bytes32[] memory trained, bool eventCount)
        public
        view
        returns (uint256[] memory packed)
    {
        packed = new uint256[](ids.length);
        for (uint256 i; i < ids.length; i++) {
            (uint8 w, uint8 h,, bytes memory tiles,, bytes memory starts) = tm.getTrack(ids[i]);
            bytes32 hsh = keccak256(abi.encodePacked(w, h, tiles));
            for (uint256 k; k < trained.length; k++) {
                if (trained[k] == hsh) revert DuplicateTiles(ids[i]);
            }
            uint16 opt;
            if (!eventCount) {
                opt = optimalTicks(w, h, tiles, starts);
                if (opt == type(uint16).max || opt == 0) revert UnsolvableTrack(ids[i]);
            }
            packed[i] = (ids[i] << 16) | opt;
        }
    }

    /// packPool written straight into `dst` (WorldCampaign's pool storage: the
    /// copy loop lives here, off WorldCampaign's EIP-170 budget).
    function storePool(uint256[] storage dst, TrackManager tm, uint256[] memory ids, bytes32[] memory trained, bool eventCount)
        public
    {
        uint256[] memory p = packPool(tm, ids, trained, eventCount);
        for (uint256 i; i < p.length; i++) dst.push(p[i]);
    }

    // ------------------------------------------------ time-optimal finish
    /// CampaignLib.optimalTicks (the slowest start's time-optimal finish over
    /// the engine's deterministic movement) PLUS the JUMP verb: from any free
    /// cell, a hurdle one cell away with a passable cell beyond is crossed in
    /// ONE tick (QRulesV1's 2-cell hop). The heading precondition is ignored,
    /// so on hurdle tracks this is a LOWER bound (a best case), like crates
    /// counted as road. On verb-free tracks it is exactly CampaignLib's value
    /// (test/RegisterWorlds.t.sol pins the equality on every W1/W2 pool draw).
    function optimalTicks(uint8 w, uint8 h, bytes memory tiles, bytes memory starts) public pure returns (uint16 best) {
        for (uint256 s; s + 1 < starts.length; s += 2) {
            uint16 t = _bfsFrom(w, h, tiles, uint256(uint8(starts[s + 1])) * w + uint8(starts[s]));
            if (t > best) best = t;
        }
    }

    function _bfsFrom(uint8 w, uint8 h, bytes memory tiles, uint256 s0) private pure returns (uint16) {
        uint256 n = uint256(w) * h;
        uint16[] memory dist = new uint16[](2 * n);
        uint256[] memory q = new uint256[](2 * n);
        for (uint256 i; i < 2 * n; i++) dist[i] = type(uint16).max;
        dist[s0] = 0;
        q[0] = s0;
        uint256 qh;
        uint256 qt = 1;
        while (qh < qt) {
            uint256 c = q[qh++];
            uint16 nd = dist[c] + 1;
            if (c >= n) {
                if (dist[c - n] == type(uint16).max) {
                    dist[c - n] = nd;
                    q[qt++] = c - n;
                }
                continue;
            }
            uint8 b = uint8(tiles[c]);
            uint256 sp = TileTable.fireable(b) ? 1 : TileTable.speed(b);
            for (uint256 a; a < 8; a++) {
                uint256 d;
                if (a < 4) {
                    d = _dest(w, h, tiles, c, a, sp);
                } else {
                    bool ok;
                    (d, ok) = _jump(w, h, tiles, c, a - 4);
                    if (!ok) continue;
                }
                uint8 db = uint8(tiles[d]);
                if (TileTable.isFinish(db)) return nd;
                if (TileTable.isSticky(db)) d += n;
                if (dist[d] == type(uint16).max) {
                    dist[d] = nd;
                    q[qt++] = d;
                }
            }
        }
        return type(uint16).max;
    }

    function _dest(uint8 w, uint8 h, bytes memory tiles, uint256 c, uint256 a, uint256 sp) private pure returns (uint256) {
        int256 x = int256(c % w);
        int256 y = int256(c / w);
        if (a == 0) y -= int256(sp);
        else if (a == 1) y += int256(sp);
        else if (a == 2) x -= int256(sp);
        else x += int256(sp);
        if (x < 0) x = 0;
        if (y < 0) y = 0;
        if (x >= int256(uint256(w))) x = int256(uint256(w)) - 1;
        if (y >= int256(uint256(h))) y = int256(uint256(h)) - 1;
        uint256 d = uint256(y) * w + uint256(x);
        return TileTable.movementBlocking(uint8(tiles[d])) ? c : d;
    }

    /// The 2-cell hop over a hurdle in direction a (QRulesV1 act 8).
    function _jump(uint8 w, uint8 h, bytes memory tiles, uint256 c, uint256 a) private pure returns (uint256, bool) {
        int256 dx = a == 2 ? int256(-1) : a == 3 ? int256(1) : int256(0);
        int256 dy = a == 0 ? int256(-1) : a == 1 ? int256(1) : int256(0);
        int256 x = int256(c % w);
        int256 y = int256(c / w);
        int256 jx = x + 2 * dx;
        int256 jy = y + 2 * dy;
        if (jx < 0 || jy < 0 || jx >= int256(uint256(w)) || jy >= int256(uint256(h))) return (c, false);
        uint256 mid = uint256(y + dy) * w + uint256(x + dx);
        if (!TileTable.traversable(uint8(tiles[mid]))) return (c, false);
        uint256 d = uint256(jy) * w + uint256(jx);
        if (TileTable.movementBlocking(uint8(tiles[d]))) return (c, false);
        return (d, true);
    }
}
