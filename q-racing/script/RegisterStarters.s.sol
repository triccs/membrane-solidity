// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/*//////////////////////////////////////////////////////////////////////////
    GENESIS CEREMONY — import the trained starter-star brains on-chain

    Deploy.s.sol / DeployMainnet.s.sol deploy Genesis with ZERO starter lines
    configured (Genesis.sol's header: "the contract trusts the owner's
    registration — it cannot, and does not, re-derive certification here").
    This script is that registration: it reads the certified founders'
    trained NN brains from script/data/genesis-stars.json, imports each into
    a reserved QRaceEngine carId, and points Genesis' starter slot at it.

    genesis-stars.json shape (owner ruling 2026-09-05):
        { "ladder":   { "kind": <uint8>, "words": ["<uint256 decimal>", ...] },
          "ring":     { "kind": <uint8>, "words": [...] },
          "balanced": { "kind": <uint8>, "words": [...] } }   // added later
    "words" entries are DECIMAL STRINGS, not JSON numbers — packed brain
    words can exceed 2^53 and JSON numbers lose precision above that, so the
    corpus quotes them and this script round-trips through vm.parseUint.
    Slots: ladder=0 (junction sprinter), ring=1 (flow racer),
    balanced=2 (the third major). THE THIRD LINE MAY BE ABSENT: this script
    handles 2-of-3 or 3-of-3 gracefully — it registers whatever lines are
    present and logs which slots it skipped, so it can be re-run once
    "balanced" is authored without disturbing ladder/ring.

    ------------------------------------------------------------------------
    AUTH PATH (verified against src/QRaceEngine.sol, 2026-09-05):

    QRaceEngine.setBrainKind / .setNNBrainWeights are CALLER-gated:
        if (!callers[msg.sender]) revert NotAuthorized();   (QRaceEngine.sol
        lines 1743-1744, 1772-1773)
    A script broadcasting as the engine's OWNER is NOT automatically a
    caller — `owner` and `callers[...]` are separate maps (QRaceEngine.sol
    line 176-177). setCaller itself IS owner-gated:
        function setCaller(address c, bool ok) external {
            if (msg.sender != owner) revert NotAuthorized(); callers[c] = ok;
        }                                                     (line 274)

    So the simplest self-contained path — the one this script takes — is:
      1. broadcast as the engine owner (same key that ran Deploy.s.sol /
         DeployMainnet.s.sol, exactly RegisterWorlds.s.sol's precondition);
      2. engine.setCaller(deployer, true) ONCE, granting that same EOA
         caller rights on itself (deployer == engine.owner(), read back via
         the view getter — no separate DEPLOYER env var needed);
      3. call engine.setBrainKind(...) + engine.setNNBrainWeights(...)
         directly from the now-authorized broadcaster;
      4. call genesis.setStarterLine(slot, carId) — Genesis.setStarterLine is
         separately owner-gated on GENESIS (Genesis.sol line 90-98), so the
         broadcaster must ALSO be the Genesis owner. Genesis' constructor
         sets `owner = msg.sender` at deploy time (Genesis.sol line 81), and
         Deploy.s.sol constructs Genesis from the same deploying key that
         owns the engine — so in practice one broadcaster key satisfies both
         gates. If a real deployment ever splits engine-owner and
         Genesis-owner across different keys, this script's single
         --private-key broadcast is not enough; run the Genesis half
         separately from the Genesis-owner key.

    This mirrors exactly what RegisterWorlds.s.sol / WorldBuilder.sol already
    do for TrackManager.addTrack + WorldCampaign.registerWorld (both
    owner-gated, both broadcast from the deploying key) — no new pattern.

    The chain-ops core (setBrainKind + setNNBrainWeights + setStarterLine)
    lives in script/StarterImport.sol as a library, exactly the
    WorldBuilder.sol split, so test/RegisterStarters.t.sol exercises the
    SAME path against an in-memory fixture with no file I/O.
    ------------------------------------------------------------------------

    CARID SPACE (must not collide with anything else in the GLOBAL engine
    carId space — PetNFT.mint hands out small SEQUENTIAL ids starting at 1;
    GhostPack's GHOST_BASE family occupies 0x6057 and (0x6057<<16)|1..3
    (GhostPack.sol:38,73-75); WorldCampaign buds use
    keccak256("WC.bud", player, worldId, slot) — essentially random over the
    full uint256 space (WorldCampaign.sol:190)). STARTER_CAR_BASE defaults to
    0x57A00000: clear of the small sequential PetNFT band, clear of 0x6057's
    family (which only ever sets the low 32 bits above a 16-bit shift), and
    astronomically unlikely to be hit by a WC.bud keccak digest. Line `slot`
    (0=ladder,1=ring,2=balanced) gets carId = base + slot + 1, i.e. by
    default 0x57A00001 / 0x57A00002 / 0x57A00003. Override via
    STARTER_CAR_BASE if this ever needs to move.

    RUN (anvil / local):
        ENGINE=<addr> GENESIS=<addr> \
        forge script script/RegisterStarters.s.sol:RegisterStarters \
            --rpc-url http://127.0.0.1:8545 --broadcast

    RUN (mainnet — simulate first, THEN add --broadcast):
        ENGINE=<addr> GENESIS=<addr> \
        forge script script/RegisterStarters.s.sol:RegisterStarters \
            --rpc-url <rpc> -vvvv
        (add --broadcast only once the simulation output looks right)

    PRECONDITION: same as RegisterWorlds.s.sol — must be broadcast from the
    SAME key that ran Deploy.s.sol (msg.sender) / DeployMainnet.s.sol
    (OWNER), i.e. the QRaceEngine + Genesis owner. Any other broadcaster
    reverts with QRaceEngine.NotAuthorized / Genesis.NotOwner.
//////////////////////////////////////////////////////////////////////////*/

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {Genesis} from "../src/Genesis.sol";
import {StarterImport} from "./StarterImport.sol";

contract RegisterStarters is Script {
    error EngineUnset();
    error GenesisUnset();

    uint256 internal constant STARTER_CAR_BASE_DEFAULT = 0x57A00000;
    uint8 internal constant LINES = 3;

    string internal constant DATA_PATH = "script/data/genesis-stars.json";

    function run() external {
        address engineAddr = vm.envOr("ENGINE", address(0));
        address genesisAddr = vm.envOr("GENESIS", address(0));
        if (engineAddr == address(0)) revert EngineUnset();
        if (genesisAddr == address(0)) revert GenesisUnset();
        uint256 base = vm.envOr("STARTER_CAR_BASE", STARTER_CAR_BASE_DEFAULT);

        QRaceEngine engine = QRaceEngine(engineAddr);
        Genesis genesis = Genesis(genesisAddr);

        string memory json = vm.readFile(DATA_PATH);
        StarterImport.Line[LINES] memory lines = _parseLines(json);

        console.log("== RegisterStarters: pre-flight ==");
        console.log("  ENGINE           ", engineAddr);
        console.log("  GENESIS          ", genesisAddr);
        console.log("  STARTER_CAR_BASE ", base);
        for (uint8 i; i < LINES; i++) {
            console.log("  slot", i, lines[i].present ? "present, kind" : "MISSING (skipped)", lines[i].kind);
        }

        vm.startBroadcast();
        // Grant the broadcaster (must already be engine.owner() — see the
        // header's AUTH PATH note) caller rights on itself, once, so the
        // direct setBrainKind/setNNBrainWeights calls below pass the
        // caller-gate.
        address deployer = engine.owner();
        engine.setCaller(deployer, true);

        for (uint8 slot; slot < LINES; slot++) {
            if (!lines[slot].present) {
                console.log("  [skip] slot", slot, "not present in", DATA_PATH);
                continue;
            }
            uint256 carId = base + slot + 1;
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked("Genesis.star", slot))));
            StarterImport.importLine(engine, genesis, slot, carId, lines[slot], seed);
            console.log("  [ok]   slot", slot, "carId", carId);
            console.log("         kind", lines[slot].kind, "words", lines[slot].words.length);
        }
        vm.stopBroadcast();

        console.log("== genesis ceremony: starter lines registered", genesis.linesSet(), "/ 3 ==");
    }

    /// Parse the three known line names out of `json`. Any of the three MAY
    /// be absent (Line.present stays false) — the caller skips those slots.
    function _parseLines(string memory json) internal view returns (StarterImport.Line[LINES] memory lines) {
        lines[0] = _parseLine(json, "ladder");
        lines[1] = _parseLine(json, "ring");
        lines[2] = _parseLine(json, "balanced");
    }

    function _parseLine(string memory json, string memory name) internal view returns (StarterImport.Line memory line) {
        string memory root = string.concat(".", name);
        if (!vm.keyExistsJson(json, root)) {
            return line; // present = false (default), kind/words empty
        }
        line.present = true;
        line.kind = uint8(vm.parseJsonUint(json, string.concat(root, ".kind")));
        string[] memory rawWords = vm.parseJsonStringArray(json, string.concat(root, ".words"));
        line.words = new uint256[](rawWords.length);
        for (uint256 i; i < rawWords.length; i++) {
            line.words[i] = vm.parseUint(rawWords[i]);
        }
    }
}
