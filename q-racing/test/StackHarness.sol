// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {DeployStack} from "../script/DeployStack.sol";
import {StarterImport} from "../script/StarterImport.sol";
import {WorldBuilder} from "../script/WorldBuilder.sol";
import {ContentBuilder} from "../script/ContentBuilder.sol";
import {DailiesSetup} from "../script/DailiesSetup.sol";
import {MockCDT} from "../src/MockCDT.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {PetLens} from "../src/PetLens.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {WorldCampaign} from "../src/WorldCampaign.sol";
import {WorldLoops} from "../src/WorldLoops.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {CommunityCampaign} from "../src/CommunityCampaign.sol";
import {Workshop} from "../src/Workshop.sol";
import {WagerEscrow} from "../src/WagerEscrow.sol";
import {Breeding} from "../src/Breeding.sol";
import {Genesis} from "../src/Genesis.sol";
import {GhostPack} from "../src/GhostPack.sol";

/// The REAL production stack for integration tests: script/DeployStack.sol's
/// one deploy routine (the same code Deploy.s.sol / DeployMainnet.s.sol run),
/// owned by this harness (the "deploy key"), plus the Genesis ceremony
/// (script/StarterImport.sol over script/data/genesis-stars.json — the three
/// certified NN founder lines at 0x57A00001..3, exactly RegisterStarters).
/// Tests act as players by pranking and calling the exposed contracts.
contract StackHarness is DeployStack {
    uint256 public constant STARTER_CAR_BASE = 0x57A00000;

    function deploy() external {
        _deployStack(address(new MockUSDC()), address(new MockCDT()), address(0));
        _assertEngine();
        _assertWired();
    }

    /// RegisterStarters' chain ops, broadcaster = this harness (engine owner).
    function importStarters(string memory json) external {
        engine.setCaller(address(this), true);
        string[3] memory names = ["ladder", "ring", "balanced"];
        for (uint8 slot; slot < 3; slot++) {
            StarterImport.Line memory line = parseLine(vm, json, names[slot]);
            if (!line.present) continue;
            uint32 seed = uint32(uint256(keccak256(abi.encodePacked("Genesis.star", slot))));
            StarterImport.importLine(engine, genesis, slot, STARTER_CAR_BASE + slot + 1, line, seed);
        }
    }

    /// RegisterStarters._parseLine (the script's parser, verbatim).
    function parseLine(Vm vm_, string memory json, string memory name)
        public
        view
        returns (StarterImport.Line memory line)
    {
        string memory root = string.concat(".", name);
        if (!vm_.keyExistsJson(json, root)) return line;
        line.present = true;
        line.kind = uint8(vm_.parseJsonUint(json, string.concat(root, ".kind")));
        string[] memory raw = vm_.parseJsonStringArray(json, string.concat(root, ".words"));
        line.words = new uint256[](raw.length);
        for (uint256 i; i < raw.length; i++) line.words[i] = vm_.parseUint(raw[i]);
    }

    /// A small ROOTABLE campaign world: rung = tier-0 ROOKIE, trial = tier-1
    /// QUADSTARTM (never a rung). Ungated (a plain registerWorld).
    function registerPlainWorld() external returns (uint32 worldId) {
        (uint256 rung,,,,) = game.getTier(0);
        (uint256 trial,,,,) = game.getTier(1);
        uint256[] memory rungs = new uint256[](1);
        rungs[0] = rung;
        worldId = worldCampaign.registerWorld(rungs, trial, true);
    }

    /// RegisterWorlds' content (WorldBuilder.build: W1-W5 gated; the 8-pet
    /// venues + their escrow presets; the W6 farm) — the script's calls, minus
    /// its optional DailySpecs step (RegisterDailies registers the mazes).
    function registerWorlds() external returns (uint32[6] memory ids) {
        WorldBuilder.BuildResult memory r = WorldBuilder.build(tm, worldCampaign);
        ContentBuilder.buildVenues(tm, wagerEscrow);
        ContentBuilder.FarmResult memory f = ContentBuilder.buildFarm(tm, worldCampaign, ContentBuilder.FARM_TRIAL_BAR_X10);
        ids = [r.world1Id, r.world2Id, r.world3Id, r.world4Id, r.world5Id, f.worldId];
    }

    /// RegisterDailies' chain ops (script/DailiesSetup.sol), broadcaster = this
    /// harness: the engine-caller self-grant, then the shared core.
    function registerDailies(uint32[6] memory worlds, string memory ghostsJson)
        external
        returns (DailiesSetup.Result memory)
    {
        engine.setCaller(address(this), true);
        return DailiesSetup.register(vm, engine, worldLoops, ghostsJson, DailiesSetup.defaultPlan(worlds));
    }

    /// Owner op passthroughs a test needs (the harness is the owner).
    function grantBytesMinter(address m) external {
        game.setTokenMinter(m, true);
    }

    function grantEngineCaller(address c) external {
        engine.setCaller(c, true);
    }

    // ---- views ----------------------------------------------------------------
    function c_engine() external view returns (QRaceEngine) { return engine; }
    function c_game() external view returns (PocketGP) { return game; }
    function c_token() external view returns (Bytes) { return token; }
    function c_petNFT() external view returns (PetNFT) { return petNFT; }
    function c_lens() external view returns (PetLens) { return lens; }
    function c_tm() external view returns (TrackManager) { return tm; }
    function c_wc() external view returns (WorldCampaign) { return worldCampaign; }
    function c_wl() external view returns (WorldLoops) { return worldLoops; }
    function c_reg() external view returns (WorldRegistry) { return worldRegistry; }
    function c_cc() external view returns (CommunityCampaign) { return communityCampaign; }
    function c_shop() external view returns (Workshop) { return workshop; }
    function c_escrow() external view returns (WagerEscrow) { return wagerEscrow; }
    function c_breeding() external view returns (Breeding) { return breeding; }
    function c_genesis() external view returns (Genesis) { return genesis; }
    function c_pack() external view returns (GhostPack) { return pack; }
    function c_usdc() external view returns (MockUSDC) { return MockUSDC(usdcAddr); }
}
