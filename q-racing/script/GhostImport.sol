// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {WorldLoops} from "../src/WorldLoops.sol";

/// @title GhostImport — shared core of the daily-ghost registration ceremony
/// @notice The StarterImport pattern (script/StarterImport.sol) for the
///         campaign worlds' DAILY GHOSTS (research/dailies-difficulty.md §3).
///         One ghost = one certified NN brain (kind + packed weight words, as
///         exported by engine.getNNBrain) imported into a reserved engine
///         carId and registered with WorldLoops.registerDailyGhost(world,
///         carId, true). Used by script/RegisterGhosts.s.sol (JSON + broadcast)
///         and test/RegisterGhosts.t.sol (the same path after a deploy), so the
///         deploy artifact and its regression test cannot drift.
///
///         DATA: script/data/daily-ghosts.json, one entry per campaign world
///         index "w1".."w6": { "kind": <uint8>, "words": ["<decimal>", ...],
///         "source": "<provenance tag>" }. Words are DECIMAL STRINGS (packed
///         words exceed 2^53). A missing entry is skipped (that world's daily
///         stays solo).
///
///         CARIDS: GHOST_CAR_BASE + worldIndex (1..6), default 0x6D6C0000
///         ("dl" = daily): clear of the sequential PetNFT band, GhostPack's
///         0x6057 family, the starter lines (0x57A00001..3) and every
///         keccak-derived bud / clone id.
///
///         AUTH: engine.setBrainKind / setNNBrainWeights are CALLER-gated and
///         registerDailyGhost is WorldLoops-OWNER-gated — the same single
///         deploy key as RegisterStarters (see its AUTH PATH note).
///
///         DUEL BRAIN: the import writes only the movement weights; a freshly
///         kinded car's Lane Blotto duel brain is blank (uniform play), the
///         same as every product bud whose parents never dueled. The daily is
///         contact-on, so duels are blank-vs-blank coins on both sides.
library GhostImport {
    uint256 internal constant GHOST_CAR_BASE_DEFAULT = 0x6D6C0000;
    string internal constant DATA_PATH = "script/data/daily-ghosts.json";

    struct Ghost {
        bool present;
        uint8 kind;
        uint256[] words;
    }

    function parse(Vm vm, string memory json, uint256 worldIdx) internal view returns (Ghost memory g) {
        string memory root = string.concat(".w", vm.toString(worldIdx));
        if (!vm.keyExistsJson(json, root)) return g;
        g.present = true;
        g.kind = uint8(vm.parseJsonUint(json, string.concat(root, ".kind")));
        string[] memory raw = vm.parseJsonStringArray(json, string.concat(root, ".words"));
        g.words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) g.words[i] = vm.parseUint(raw[i]);
    }

    function carIdOf(uint256 base, uint256 worldIdx) internal pure returns (uint256) {
        return base + worldIdx;
    }

    /// Import one ghost brain into `carId` and make it `worldId`'s daily ghost.
    function importGhost(QRaceEngine engine, WorldLoops wl, uint32 worldId, uint256 carId, Ghost memory g, uint32 seed)
        internal
    {
        engine.setBrainKind(carId, g.kind, seed);
        engine.setNNBrainWeights(carId, g.words);
        wl.registerDailyGhost(worldId, carId, true);
    }
}
