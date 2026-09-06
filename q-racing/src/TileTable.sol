// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title TileTable — the DEFAULT tile-class table (L2 rules-as-data, step 1)
/// @notice The engine's own rule representation of a tile byte, as DATA rows
///         rather than scattered identity checks (research/l2-rules-as-data.md
///         "The four tables", ruling 2: the BASE GAME is built on the mod
///         layer — this is its row zero). Each function is one AFFORDANCE /
///         FLAG / SPEED row of that table, keyed on the tile byte. Kept as
///         `internal pure` (a "constant function" table, per the migration
///         plan) rather than a per-cell memory struct: the compiler inlines it,
///         so there is ZERO storage read, ZERO memory allocation, and the
///         bytecode is equivalent to the old inline checks — the byte-exact,
///         flat-gas bar the step-1 pass is held to. A memory/fixed-array table
///         was rejected for exactly that reason (it would add per-race
///         allocation + indexing gas and via_ir stack pressure).
///
///         The default rows ship the engine's own shipped classes:
///           - speed tiles (0x10..0x2F etc.): movement-passable
///           - WALL (F_WALL bit set): movement-blocking
///           - CRATE 0xF0 + NOVA_CRATE 0xF1: FIRE class — fireable,
///             non-blocking-BY-AFFORDANCE (the X-AFF lesson: movementBlocking
///             DERIVES from the affordance bits, so a fireable can never be a
///             movement wall by construction — no per-site flag-nibble
///             exclusion, see research/l2-rules-as-data.md X-AFF MEASURED)
///           - HURDLE 0xE0: JUMP class — traversable (jump-crossable), and
///             movement-blocking-unless-jumped.
///         Reserved for later steps (kept out here deliberately): timerClass,
///         emitsEvent, per-class contactTransition, creator-registered rows.
library TileTable {
    // --- flag row: the tile byte's low-nibble flags (TrackManager encoding) ---
    uint8 internal constant F_WALL = 1; // bit0 blocks_movement
    uint8 internal constant F_STICKY = 2; // bit1 skip_next_turn
    uint8 internal constant F_FINISH = 4; // bit2 is_finish
    uint8 internal constant F_START = 8; // bit3 is_start
    uint8 internal constant DEFAULT_BOOST_SPEED = 3;

    // --- default class bytes (the shipped classes) ---
    uint8 internal constant CRATE = 0xF0; // FIRE class
    uint8 internal constant NOVA_CRATE = 0xF1; // FIRE class (X-AFF 2nd fireable)
    uint8 internal constant HURDLE = 0xE0; // JUMP class

    // ================= AFFORDANCE ROWS =================

    /// FIRE affordance: a byte is fireable iff it is a crate class. This is the
    /// single test the fire/sense/smash/overlay path keys off; identity beyond
    /// it is never read downstream (the affordance claim proven in X-AFF).
    function fireable(uint8 b) internal pure returns (bool) {
        return b == CRATE || b == NOVA_CRATE;
    }

    /// JUMP affordance: a byte is traversable iff a JUMP may cross it — the
    /// hurdle class. (Walls stay absolute; only a hurdle is a jump-crossable
    /// intermediate.)
    function traversable(uint8 b) internal pure returns (bool) {
        return b == HURDLE;
    }

    /// MOVEMENT-BLOCKING affordance — DERIVED from the affordance bits, never
    /// read straight off the flag nibble. A tile blocks stepping iff it carries
    /// the wall flag AND is not fireable, OR it is a (jump-only) traversable
    /// barrier. This is the row that makes "a fireable can never be a movement
    /// wall" true BY CONSTRUCTION: 0xF1 carries the F_WALL bit, but fireable(b)
    /// excludes it here, so no call site needs its own `!isFireable` exclusion
    /// (the six such exclusions X-AFF had to hand-place are now this one row).
    /// Byte-exact for existing content: 0xF0 already has F_WALL clear, 0xF1 is
    /// authored nowhere, and hurdle bytes are unchanged.
    function movementBlocking(uint8 b) internal pure returns (bool) {
        return (b & F_WALL != 0 && !fireable(b)) || traversable(b);
    }

    // ================= FLAG / SPEED ROWS =================

    function isWall(uint8 b) internal pure returns (bool) {
        return b & F_WALL != 0;
    }

    function isSticky(uint8 b) internal pure returns (bool) {
        return b & F_STICKY != 0;
    }

    function isFinish(uint8 b) internal pure returns (bool) {
        return b & F_FINISH != 0;
    }

    function isStart(uint8 b) internal pure returns (bool) {
        return b & F_START != 0;
    }

    /// SPEED row: the movement speed a tile grants (high nibble, 0 treated as
    /// 1 = road). Speed 0 with a clear high nibble is the D12 "paint" look —
    /// physics-identical to road.
    function speed(uint8 b) internal pure returns (uint8 s) {
        s = b >> 4;
        if (s == 0) s = 1;
    }

    /// PAINT row (D12): a ZERO raw speed nibble marks the visible-only paint
    /// look — road physics (speed() treats 0 as 1), distinct observation flag
    /// 6. Only meaningful after the flag rows above are ruled out, exactly as
    /// the stateHash flag ladder orders its checks.
    function isPaint(uint8 b) internal pure returns (bool) {
        return b >> 4 == 0;
    }
}
