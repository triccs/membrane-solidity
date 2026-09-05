// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "../src/QRaceEngine.sol";
import {Genesis} from "../src/Genesis.sol";

/// @title StarterImport — shared genesis-star import core
/// @notice Turns one parsed genesis-star record (kind + packed NN weight
///         words) into a fully wired starter line: setBrainKind gives the
///         reserved carId that kind's fresh (throwaway) initial weights,
///         setNNBrainWeights overwrites them with the trained words, and
///         Genesis.setStarterLine points the line's slot at that carId. Used
///         by both script/RegisterStarters.s.sol (the deploy artifact, JSON
///         + broadcast) and test/RegisterStarters.t.sol (its regression
///         test, in-memory fixture) so the exact same chain-ops path runs in
///         both places — the same split RegisterWorlds.s.sol / WorldBuilder
///         already uses for world registration.
///
/// @dev This is a LIBRARY, not a contract: `importLine` is `internal`, so the
///      call is inlined into the caller's own bytecode rather than
///      dispatched via CALL/DELEGATECALL. `engine.setBrainKind` /
///      `engine.setNNBrainWeights` are caller-gated
///      (`if (!callers[msg.sender]) revert NotAuthorized()`) and
///      `genesis.setStarterLine` is owner-gated — both checks see the
///      CALLER's msg.sender preserved, whether the caller is
///      RegisterStarters.run() (broadcaster, once it has granted itself
///      engine-caller rights — see that script's header) or the test
///      contract itself (already an engine caller + Genesis owner in
///      setUp()). No ownership-transfer plumbing needed either way.
library StarterImport {
    /// One genesis-star line as parsed from script/data/genesis-stars.json
    /// (or built in-memory by a test). `present=false` means the line is
    /// absent from the source (e.g. "balanced" not yet authored) and must be
    /// skipped, not imported as a zero-kind/zero-weight brain.
    struct Line {
        bool present;
        uint8 kind;
        uint256[] words;
    }

    /// Import one line into the engine + register it with Genesis.
    /// `carId` is the reserved engine carId for this line's slot (see
    /// RegisterStarters.s.sol's STARTER_CAR_BASE derivation). `seed` seeds
    /// setBrainKind's throwaway initModel — irrelevant to the final brain,
    /// since setNNBrainWeights immediately overwrites every word, but it IS
    /// stored as nnSeed[carId] for QRaceEngine.resetBrain's deterministic
    /// re-init path, so callers should still pass a fixed, reproducible seed
    /// (not e.g. block.timestamp) even though it never gates correctness here.
    function importLine(QRaceEngine engine, Genesis genesis, uint8 slot, uint256 carId, Line memory line, uint32 seed)
        internal
    {
        engine.setBrainKind(carId, line.kind, seed);
        engine.setNNBrainWeights(carId, line.words);
        genesis.setStarterLine(slot, carId);
    }
}
