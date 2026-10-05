// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// The community curriculum's PROBE GATE settings (same fields and semantics as
/// WorldCampaign.Gate; research/inverted-ghost.md §12). Shared by WorldRegistry
/// (which takes them at registration) and CommunityCampaign (which arms and
/// enforces them), so neither imports the other.
struct CurriculumGate {
    uint8 probeRaces;     // current-rung probe races (0 == ungated world)
    uint8 reviewRaces;    // review races over the graduated rungs' pools
    uint8 probeEps;       // probe nerves (0 == greedy; SELF rungs >= SELF_PROBE_EPS)
    uint8 rehearseEvery;  // 1 training race in N rehearses a graduated rung (0 == off)
    uint16 probeMultBps;  // racing: per-race multiple of the draw's optimal time; EVENT_COUNT: per-race event minimum
    uint32 alphaAfterPpm; // NN alpha once a rung graduated (0 == unchanged; <= NN_ALPHA_PPM)
}

/// The arming hook WorldRegistry calls IN THE REGISTRATION TX (owner ruling
/// 2026-10-04): a world's curriculum gate is armed atomically with the world,
/// so no training race can ever precede it (CommunityCampaign implements it).
interface ICurriculumArm {
    function armAtRegistration(uint32 worldId, uint16[] calldata families, CurriculumGate calldata g) external;
}
