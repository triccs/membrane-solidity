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
    /// L2 step 2b (research/l2-rules-as-data.md, research/coop-farming.md): the
    /// CONTACT class — the harvest PLOT, byte 0xD0. Same encoding family as the
    /// other class bytes (all four flag bits clear so no flag-driven path fires
    /// on it; high nibble 0xD is a speed value no authored track uses). It is the
    /// first tile class with a STATE MACHINE + TIMER (untended -CONTACT-> tended
    /// -TIMER(ripenTicks)-> ripe -CONTACT-> harvested): the states[]/transitions
    /// column the step-1 memo reserved. Unlike a crate a plot is NON-BLOCKING
    /// (drive onto it — the CONTACT verb tends/harvests it) and NOT fireable /
    /// NOT traversable; movementBlocking(0xD0) is already false by construction
    /// (F_WALL clear, not traversable). Authored nowhere in existing tracks, so
    /// every legacy replay is byte-exact. The state overlay + timer live in the
    /// engine (race-local, Sim.plotState) exactly as the crate overlay does.
    uint8 internal constant PLOT = 0xD0; // CONTACT class (harvest)

    /// L2 step 4 (research/l2-rules-as-data.md "OWNER RULINGS 2026-09-06"):
    /// the RESERVED tile classes, all launch-ENABLED for creator registration
    /// even though their engine BEHAVIOR rows are not built yet. They occupy the
    /// free high-nibble gap between the road/boost speeds (1..DEFAULT_BOOST_SPEED
    /// = 0x10..0x30, the only speeds any authored track uses) and the shipped
    /// class bytes (PLOT/HURDLE/CRATE at 0xD/0xE/0xF) — i.e. high nibbles 0x5..0xC,
    /// LOW NIBBLE ZERO so every flag bit (F_WALL/F_STICKY/F_FINISH/F_START) is
    /// clear, exactly like the shipped class bytes. Authored nowhere today, so
    /// every legacy replay is byte-exact. Until its behavior ships, a reserved
    /// byte DEGRADES SAFELY to inert plain road: movementBlocking is already false
    /// (F_WALL clear, not traversable), and speed() below road-clamps it to 1 so
    /// its high nibble never reads as a boost pad — it observes as NORMAL road
    /// (flag 4) to every pet. "Registerable but inert" is the design contract:
    /// a class a creator may declare and place today plays as road until its
    /// engine row lands, never as a wall that bricks a track by construction.
    uint8 internal constant BOULDER = 0x50;
    uint8 internal constant CONDUCTIVE = 0x60;
    uint8 internal constant BURNING = 0x70;
    uint8 internal constant FLAMMABLE = 0x80;
    uint8 internal constant PICKUP_ITEM = 0x90;
    uint8 internal constant BELT = 0xA0;
    uint8 internal constant DIGGABLE = 0xB0;
    uint8 internal constant HAZARD = 0xC0;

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

    /// CONTACT affordance (L2 step 2b): a byte is a PLOT iff it is the harvest
    /// class. This is the single test the plot state-machine / sense / overlay
    /// path keys off; identity beyond it is never read downstream (the same
    /// affordance discipline crates hold via fireable). A plot is non-blocking
    /// road (movementBlocking derives false), so no call site needs its own
    /// exclusion.
    function isPlot(uint8 b) internal pure returns (bool) {
        return b == PLOT;
    }

    /// CARRY affordances (verb-frontier CARRY v1, research/verb-frontier.md): the
    /// item PICKUP tile (0x90) and the DEPOSIT belt tile (0xA0, the memo's
    /// "DEPOSIT-ON-ROUTE" belt). Both already sit in the reserved-class gap, so
    /// speed()/movementBlocking/registerableClass are ALREADY correct for them
    /// (non-blocking road, registerable) and stay byte-exact — these two rows only
    /// give the engine's carry contact machinery its single identity test, exactly
    /// the fireable/isPlot affordance discipline. They are read ONLY when a race
    /// arms carryEnabled; a carry tile on a non-carry race degrades to inert road
    /// via reservedClass, as it did before this row existed.
    function isPickupItem(uint8 b) internal pure returns (bool) {
        return b == PICKUP_ITEM;
    }

    function isDeposit(uint8 b) internal pure returns (bool) {
        return b == BELT;
    }

    /// RESERVED-CLASS row (L2 step 4): a byte is a reserved (launch-enabled but
    /// not-yet-built) tile class iff it sits in the reserved high-nibble gap
    /// (0x5..0xC) with every flag bit clear (low nibble 0). A single range test —
    /// no per-class comparison — so folding it into speed() below stays cheap.
    /// {0x50,0x60,..,0xC0} are exactly the eight reserved classes above.
    function reservedClass(uint8 b) internal pure returns (bool) {
        return (b & 0x0F) == 0 && b >= BOULDER && b <= HAZARD;
    }

    /// REGISTERABLE-CLASS whitelist (L2 step 4, the law-of-verbs gate surface):
    /// a tile CLASS a creator may declare in a world's ModeSpec iff it has a real
    /// affordance binding today (fireable/traversable/plot — a shipped engine
    /// verb reads it) OR it is a reserved launch-enabled class (inert road until
    /// its engine row ships). A declared class byte outside this set is
    /// unplayable-by-construction and WorldRegistry rejects it at registration.
    function registerableClass(uint8 b) internal pure returns (bool) {
        return fireable(b) || traversable(b) || isPlot(b) || reservedClass(b);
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
        if (isPlot(b)) return 1; // L2 step 2b: a PLOT is non-blocking road-speed
                                 // (its 0xD high nibble must never read as a boost
                                 // pad); the CONTACT verb, not speed, is its point.
        if (reservedClass(b)) return 1; // L2 step 4: a reserved-but-unbuilt class
                                 // degrades to inert road (its 0x5..0xC high nibble
                                 // must never read as a boost pad) until its engine
                                 // behavior row ships. Byte-exact for existing
                                 // content (0x50..0xC0 authored nowhere).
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
