// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TrackManager} from "../src/TrackManager.sol";
import {QRaceEngine} from "../src/QRaceEngine.sol";
import {QRaceRunner} from "../src/QRaceRunner.sol";
import {BrainLearner} from "../src/BrainLearner.sol";
import {QRulesV1} from "../src/QRulesV1.sol";
import {QRulesV1Duel} from "../src/QRulesV1Duel.sol";
import {QRaceCkpt} from "../src/QRaceCkpt.sol";
import {PocketGP} from "../src/PocketGP.sol";
import {Bytes} from "../src/Bytes.sol";
import {PetNFT} from "../src/PetNFT.sol";
import {Treasury} from "../src/Treasury.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {Standings} from "../src/Standings.sol";
import {DailyMaze} from "../src/DailyMaze.sol";
import {WorldDailyMaze} from "../src/WorldDailyMaze.sol";
import {Workshop, IPocketGP} from "../src/Workshop.sol";
import {Wagers, IGame} from "../src/Wagers.sol";
import {GhostPack} from "../src/GhostPack.sol";
import {Tournament, IWagers, ITierSource} from "../src/Tournament.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {Breeding} from "../src/Breeding.sol";
import {Genesis} from "../src/Genesis.sol";
import {MirrorChapter} from "../src/MirrorChapter.sol";
import {WorldLoops, IWorldCampaignView as IWorldLoopsCampaignView, ITreasuryRecorder} from "../src/WorldLoops.sol";
import {WorldRegistry, IFamilyDraws} from "../src/WorldRegistry.sol";
import {ICurriculumArm} from "../src/CurriculumGate.sol";
import {FamilyTracks} from "../src/FamilyTracks.sol";
import {WagerEscrow, IWorkshopPublisher, IWorldRegistryView} from "../src/WagerEscrow.sol";
import {FieldGate, IFieldGate, IFGHealth, IFGOwner, IFGBuds} from "../src/FieldGate.sol";
import {
    CommunityCampaign,
    IWorldRegistryRead,
    ICCPetNFT,
    ICampaignBuds,
    IInvertedGhostHook,
    ICommunityLoopsHook
} from "../src/CommunityCampaign.sol";
import {InvertedGhost, IIGRegistry, IIGPublisher, IIGTracks, IIGPetNFT, IIGBuds} from "../src/InvertedGhost.sol";
import {CommunityLoops} from "../src/CommunityLoops.sol";
import {TrackData} from "./TrackData.sol";

/// @title DeployStack — the ONE deploy + wiring routine shared by Deploy.s.sol
///        (local anvil) and DeployMainnet.s.sol (chain 1)
/// @notice Both scripts must deploy the IDENTICAL stack with the IDENTICAL
///         caller / minter / author / writer / scheduler / trainer / hook
///         wiring and track lineup; they differ only in where USDC / CDT come
///         from, the guard rails and the test funding. Keeping the routine in
///         one place is what guarantees that (the 2026-09-27 lanes broke the old
///         copy-pasted scripts, which drifted from the constructors).
///
///         Deployed contracts are held in this script contract's STORAGE (a
///         local write, never broadcast) so the long wiring sequence does not
///         run out of stack under via_ir.
///
///         DEPLOY ORDER (dependencies first; see docs/MAINNET_DEPLOY_RUNBOOK.md):
///           TrackManager -> QRaceEngine (+5 linked libraries, creates the
///           permanent BrainStore, registers QRulesV1 as rules v1) -> Treasury
///           (USDC) -> PocketGP (usdc) -> Bytes -> PetNFT -> WorldCampaign
///           (usdc, treasury) -> MirrorChapter -> WorldLoops (+ Treasury recorder hook) -> PetLens ->
///           Standings -> DailyMaze -> Workshop -> WorldRegistry
///           -> Wagers -> GhostPack -> Tournament ->
///           Breeding (usdc, treasury) -> Genesis (usdc, treasury; hatches
///           through PocketGP) -> CommunityCampaign -> FieldGate (PocketGP,
///           PetLens, WorldCampaign, CommunityCampaign) -> WagerEscrow (gate) ->
///           InvertedGhost -> CommunityLoops (+ both CommunityCampaign hooks) ->
///           WorldDailyMaze -> FamilyTracks -> tracks + tiers.
///
///         NOT SET here (by design): treasury.setSink — the Membrane Transmuter
///         is not live; once it is, deploy TransmuterSenioritySink(transmuter,
///         usdc, treasury) — untranched GLOBAL SENIOR, no asset list — and call
///         treasury.setSink(adapter) (SET-ONCE, owner). Until then USDC fees
///         simply accrue in the Treasury (crank/harvest are no-ops).
abstract contract DeployStack is Script {
    error LibraryNotLinked(string libraryName, address at);

    TrackManager internal tm;
    QRaceEngine internal engine;
    Treasury internal treasury;
    PocketGP internal game;
    Bytes internal token;
    PetNFT internal petNFT;
    WorldCampaign internal worldCampaign;
    MirrorChapter internal mirrorChapter;
    WorldLoops internal worldLoops;
    PetLens internal lens;
    Standings internal standings;
    DailyMaze internal dailyMaze;
    Workshop internal workshop;
    WorldRegistry internal worldRegistry;
    WagerEscrow internal wagerEscrow;
    FieldGate internal fieldGate;
    Wagers internal wagers;
    GhostPack internal pack;
    Tournament internal cup;
    Breeding internal breeding;
    Genesis internal genesis;
    CommunityCampaign internal communityCampaign;
    InvertedGhost internal invertedGhost;
    CommunityLoops internal communityLoops;
    WorldDailyMaze internal worldDailyMaze;
    FamilyTracks internal familyTracks;
    address internal usdcAddr;
    address internal cdtAddr;

    /// Deploy + wire the whole stack. Must run INSIDE vm.startBroadcast().
    /// `revDistributor` only feeds WorldRegistry's retained immutable, which no
    /// contract reads or pays any more (WagerEscrow's rake is creators-only);
    /// 0 defaults it to the q-racing Treasury.
    function _deployStack(address usdc_, address cdt_, address revDistributor) internal {
        usdcAddr = usdc_;
        cdtAddr = cdt_;
        IERC20 usdc = IERC20(usdc_);

        // ---- core: tracks + engine (EIP-170 split, research/rules-modules.md) --
        tm = new TrackManager();
        engine = new QRaceEngine(tm);
        _assertEngine();

        // ---- USDC Treasury: every fee (hatch 3, Genesis 3, bud 1, breed 2 USDC)
        treasury = new Treasury(usdc);

        // ---- the game + its tokens ---------------------------------------------
        game = new PocketGP(engine, tm, usdc);
        engine.setGame(address(game));
        tm.setGame(address(game));                 // lets the permissionless daily maze register
        game.setTreasury(address(treasury));       // hatch fee (USDC) -> Treasury
        token = new Bytes(address(game));
        game.setToken(token);
        petNFT = new PetNFT(address(game));        // pets are ERC-721s; brains key by tokenId
        game.setPetNFT(petNFT);

        // ---- the evolution tree (worlds registered later: RegisterWorlds) ------
        worldCampaign = new WorldCampaign(engine, IPetNFTView(address(petNFT)), usdc, address(treasury));
        engine.setCaller(address(worldCampaign), true);        // bud / train / trial + bindRules
        mirrorChapter = new MirrorChapter(engine, worldCampaign); // M5 chapter trainer (same buds)
        engine.setCaller(address(mirrorChapter), true);
        // (GhostChallenge is RETIRED — superseded by InvertedGhost, owner ruling 2026-09-28.)
        // WorldLoops: per-world DAILY + wagerable GHOST (reads WorldCampaign
        // buds, races them, mints/burns BYTES) + the Treasury's Monday-pot hook
        // (both links SET-ONCE, owner).
        worldLoops = new WorldLoops(engine, IWorldLoopsCampaignView(address(worldCampaign)), token);
        engine.setCaller(address(worldLoops), true);
        game.setTokenMinter(address(worldLoops), true);
        treasury.setRecorder(address(worldLoops));
        worldLoops.setTreasury(ITreasuryRecorder(address(treasury)));

        // ---- read helpers, standings, daily maze, workshop ---------------------
        lens = new PetLens(game, petNFT);          // tokenId read helpers (EIP-170 headroom)
        standings = new Standings();
        standings.setWriter(address(game), true);
        game.setStandings(standings);
        dailyMaze = new DailyMaze(tm);
        tm.setAuthor(address(dailyMaze), true);
        game.setDaily(dailyMaze);
        workshop = new Workshop(tm, engine, IPocketGP(address(game)), token, IPetLens(address(lens)));
        tm.setAuthor(address(workshop), true);     // may register player-built tracks
        engine.setCaller(address(workshop), true);
        game.setTokenMinter(address(workshop), true); // burns race fee, mints author royalty

        // ---- permissionless community worlds ----------------------------------
        if (revDistributor == address(0)) revDistributor = address(treasury);
        worldRegistry = new WorldRegistry(workshop, IERC20(cdt_), revDistributor);
        // (WagerEscrow is deployed after CommunityCampaign: its FieldGate reads
        // both campaigns' buds.)

        // ---- PvP, the evolving boss, cups ---------------------------------------
        wagers = new Wagers(engine, token, IGame(address(game)), IPetLens(address(lens)));
        engine.setCaller(address(wagers), true);
        game.setTokenMinter(address(wagers), true);
        pack = new GhostPack(engine);
        engine.setCaller(address(pack), true);
        pack.setTrainer(address(game), true);
        game.setGhostPack(pack);
        cup = new Tournament(token, IWagers(address(wagers)), ITierSource(address(game)), IPetLens(address(lens)));
        wagers.setScheduler(address(cup), true);   // may schedule bettable bracket matches
        game.setTokenMinter(address(cup), true);   // mints the prize from the burned entry pool

        // ---- breeding + genesis (USDC fees -> Treasury) -------------------------
        breeding = new Breeding(petNFT, game, engine, token, usdc, address(treasury));
        game.setBreeding(address(breeding));        // initBredPet hook + retirement reads
        engine.setCaller(address(breeding), true);  // may run breedBrains
        game.setTokenMinter(address(breeding), true); // moves the BYTES stud fee (burn+mint)
        // Genesis hatches THROUGH PocketGP.initBredPet (it is PocketGP's
        // `genesis`), so NO PetNFT minter grant (the old setPetMinter path left
        // starters without a Pet record — test/GenesisWiring.t.sol).
        genesis = new Genesis(engine, game, usdc, address(treasury));
        engine.setCaller(address(genesis), true);   // setBrainKind + breedBrains
        game.setGenesis(address(genesis));

        // ---- community campaign + Inverted Ghost + community dailies -----------
        communityCampaign = new CommunityCampaign(
            engine,
            IWorldRegistryRead(address(worldRegistry)),
            ICCPetNFT(address(petNFT)),
            ICampaignBuds(address(worldCampaign))
        );

        // ---- the wager escrow + its fielding gate --------------------------------
        // FieldGate (audit fix 2026-10-03): a player fields only their OWN
        // healthy pet or their OWN campaign / community bud (no owner, no
        // setters). WagerEscrow: creators-only rake, venue presets, 1v1 wagers
        // and single-elimination bracket tournaments (1v1 matches, cranker
        // tips). Needs engine caller rights (runRace[Rules], bindRules + the
        // frozen clone ops) and a BYTES minter grant.
        fieldGate = new FieldGate(
            IFGHealth(address(game)),
            IFGOwner(address(lens)),
            IFGBuds(address(worldCampaign)),
            IFGBuds(address(communityCampaign))
        );
        wagerEscrow = new WagerEscrow(
            engine,
            token,
            IWorkshopPublisher(address(workshop)),
            IWorldRegistryView(address(worldRegistry)),
            IFieldGate(address(fieldGate))
        );
        engine.setCaller(address(wagerEscrow), true);
        game.setTokenMinter(address(wagerEscrow), true);
        invertedGhost = new InvertedGhost(
            engine,
            IIGRegistry(address(worldRegistry)),
            IIGPublisher(address(workshop)),
            IIGTracks(address(tm)),
            IIGPetNFT(address(petNFT)),
            IIGBuds(address(communityCampaign)),
            IIGBuds(address(worldCampaign)),
            IERC20(cdt_),
            IERC20(address(token)),
            true // BRAIN ghost kind ON (owner ruling 2026-09-27; kill-switch)
        );
        communityLoops = new CommunityLoops(
            engine,
            IWorldRegistryRead(address(worldRegistry)),
            ICampaignBuds(address(communityCampaign)),
            IERC20(cdt_),
            IERC20(address(token))
        );
        communityCampaign.setInvertedGhost(IInvertedGhostHook(address(invertedGhost))); // SET-ONCE, deployer
        communityCampaign.setLoops(ICommunityLoopsHook(address(communityLoops)));       // SET-ONCE, deployer
        // the curriculum-gate arming hook, called inside every gated world's
        // registration tx (owner ruling 2026-10-04; SET-ONCE, deployer)
        worldRegistry.setCurriculumArm(ICurriculumArm(address(communityCampaign)));
        // engine callers: CommunityCampaign (bud / train / trial / bindRules),
        // InvertedGhost (BRAIN clones + registerScriptedCar for SCRIPTED ghosts),
        // CommunityLoops (the daily race).
        engine.setCaller(address(communityCampaign), true);
        engine.setCaller(address(invertedGhost), true);
        engine.setCaller(address(communityLoops), true);

        // Dailies v2 (2026-09-28): ONE shared roller of every world's daily maze
        // (campaign + community), a TrackManager author; both loops SET-ONCE.
        // Campaign mazes/ghosts are then registered per world post-deploy
        // (WorldLoops.registerDailyMaze / registerDailyGhost, script/DailySpecs.sol).
        worldDailyMaze = new WorldDailyMaze(tm);
        tm.setAuthor(address(worldDailyMaze), true);
        worldDailyMaze.setRoller(address(worldLoops), true);
        worldDailyMaze.setRoller(address(communityLoops), true);
        worldLoops.setDailyMaze(worldDailyMaze);
        communityLoops.setDailyMaze(worldDailyMaze);

        // Family rungs + probe pools for community / IG-entry worlds (owner
        // ruling 2026-10-03 B): the built-in track families as public draws, a
        // TrackManager author; the registry accepts its draws as rungs
        // (SET-ONCE). Pools are built lazily (FamilyTracks.buildPool) so no
        // track id below shifts.
        familyTracks = new FamilyTracks(tm);
        tm.setAuthor(address(familyTracks), true);
        worldRegistry.setFamilyTracks(IFamilyDraws(address(familyTracks)));

        _tracksAndTiers();
    }

    /// Tier lineup (2026-08-30, owner-blessed): all four racing tiers run
    /// 4-equidistant-start tracks (tier 3 -> QMGOO, tier 4 -> QMFORK15; single-
    /// start ELITE/LEGEND make the weak car win 40.5% as 4-car tier tracks —
    /// track-authoring-rules.md H2). ELITE/LEGEND/TWINSTART stay registered for
    /// back-compat; the 2-car wager venue races TWINFORK (setDuelTrack).
    function _tracksAndTiers() internal {
        uint256[5] memory tracks;
        { (uint8 w, uint8 h, bytes memory t) = TrackData.ROOKIE(); tracks[0] = tm.addTrack(w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = TrackData.QUADSTARTM(); tracks[1] = tm.addTrack(w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = TrackData.QUADSTART(); tracks[2] = tm.addTrack(w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = TrackData.QMGOO(); tracks[3] = tm.addTrack(w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = TrackData.QMFORK15(); tracks[4] = tm.addTrack(w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = TrackData.STREET(); tm.addTrack(w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = TrackData.PRO(); tm.addTrack(w, h, t); }
        { (uint8 w, uint8 h, bytes memory t) = TrackData.ELITE(); tm.addTrack(w, h, t); }   // back-compat
        { (uint8 w, uint8 h, bytes memory t) = TrackData.LEGEND(); tm.addTrack(w, h, t); }  // back-compat
        { (uint8 w, uint8 h, bytes memory t) = TrackData.TWINSTART(); tm.addTrack(w, h, t); } // legacy 2-car
        uint256 twinfork;
        { (uint8 w, uint8 h, bytes memory t) = TrackData.TWINFORK(); twinfork = tm.addTrack(w, h, t); }

        uint32[4][5] memory purses = [
            [uint32(25), 12, 5, 2],
            [uint32(60), 28, 10, 4],
            [uint32(150), 70, 25, 8],
            [uint32(400), 180, 60, 20],
            [uint32(1000), 450, 150, 40]
        ];
        uint32[5] memory entries = [uint32(0), 10, 25, 60, 150];
        // measured sloppiness per tier — the difficulty dial (see README)
        uint8[5] memory rivalEps = [uint8(24), 6, 3, 3, 2];
        // rival training budgets live in scripts/train-rivals.sh (post-deploy)
        for (uint8 i; i < 5; i++) {
            PocketGP.Tier memory t;
            t.trackId = tracks[i];
            t.par = 0; // filled by setTier from the track
            t.entry = entries[i];
            t.purse = purses[i];
            t.rivalEpsPct = rivalEps[i];
            t.rivalIds = [
                uint256(0xA000) + uint256(i) * 16,
                uint256(0xA001) + uint256(i) * 16,
                uint256(0xA002) + uint256(i) * 16
            ];
            // D14 merit-priority contention (test/ContentionSim.t.sol)
            t.contentionMode = 1;
            game.setTier(i, t);
        }
        // 2-car PvP wagers race the purpose-built twin track (TWINFORK).
        game.setDuelTrack(twinfork);
    }

    /// The race path runs in five externally LINKED libraries that forge
    /// auto-deploys from the broadcasting key; the engine creates the permanent
    /// BrainStore (owner = deployer, writer = engine) and registers QRulesV1 as
    /// rules version 1. A mis-linked engine must never ship.
    function _assertEngine() internal view {
        _assertLinked("QRaceRunner", address(QRaceRunner));
        _assertLinked("BrainLearner", address(BrainLearner));
        _assertLinked("QRulesV1", address(QRulesV1));
        _assertLinked("QRulesV1Duel", address(QRulesV1Duel));
        _assertLinked("QRaceCkpt", address(QRaceCkpt));
        _assertLinked("BrainStore", address(engine.brainStore()));
        if (engine.rulesModule(1) != address(QRulesV1)) revert LibraryNotLinked("rules v1", engine.rulesModule(1));
        if (!engine.brainStore().writers(address(engine))) revert LibraryNotLinked("brainStore writer", address(engine));
    }

    error NotWired(string what);

    /// Post-deploy wiring check (both scripts): every hook, SET-ONCE link and
    /// engine caller grant the stack depends on. Reverts NotWired(what).
    function _assertWired() internal view {
        if (treasury.recorder() != address(worldLoops)) revert NotWired("treasury.recorder");
        if (address(worldLoops.treasury()) != address(treasury)) revert NotWired("worldLoops.treasury");
        if (address(treasury.sink()) != address(0)) revert NotWired("treasury.sink must stay unset");
        if (address(treasury.usdc()) != usdcAddr) revert NotWired("treasury.usdc");
        if (game.treasury() != address(treasury)) revert NotWired("game.treasury");
        if (game.genesis() != address(genesis)) revert NotWired("game.genesis");
        if (address(communityCampaign.invertedGhost()) != address(invertedGhost)) revert NotWired("cc.invertedGhost");
        if (address(communityCampaign.loops()) != address(communityLoops)) revert NotWired("cc.loops");
        if (address(worldRegistry.curriculumArm()) != address(communityCampaign)) revert NotWired("registry.curriculumArm");
        address[12] memory callers = [
            address(game), address(worldCampaign), address(mirrorChapter),
            address(worldLoops), address(workshop), address(wagerEscrow), address(wagers), address(pack),
            address(breeding), address(genesis), address(communityCampaign), address(invertedGhost)
        ];
        for (uint256 i; i < callers.length; i++) {
            if (!engine.callers(callers[i])) revert NotWired("engine caller");
        }
        if (!engine.callers(address(communityLoops))) revert NotWired("engine caller: communityLoops");
        if (address(worldLoops.dailyMaze()) != address(worldDailyMaze)) revert NotWired("worldLoops.dailyMaze");
        if (address(communityLoops.dailyMaze()) != address(worldDailyMaze)) revert NotWired("communityLoops.dailyMaze");
        if (!worldDailyMaze.rollers(address(worldLoops)) || !worldDailyMaze.rollers(address(communityLoops))) {
            revert NotWired("worldDailyMaze rollers");
        }
        if (!tm.authors(address(worldDailyMaze))) revert NotWired("tm author: worldDailyMaze");
        // the escrow's fielding gate reads THIS stack's pets and buds
        if (address(wagerEscrow.gate()) != address(fieldGate)) revert NotWired("wagerEscrow.gate");
        if (
            address(fieldGate.game()) != address(game) || address(fieldGate.lens()) != address(lens)
                || address(fieldGate.campaign()) != address(worldCampaign)
                || address(fieldGate.community()) != address(communityCampaign)
        ) revert NotWired("fieldGate sources");
        if (!token.minters(address(wagerEscrow))) revert NotWired("bytes minter: wagerEscrow");
    }

    function _assertLinked(string memory name, address lib) internal view {
        if (lib.code.length == 0) revert LibraryNotLinked(name, lib);
    }

    /// Address manifest (ui/deployment.json schema; new keys are additive).
    function _writeManifest(string memory path) internal {
        string memory json = "dep";
        vm.serializeAddress(json, "trackManager", address(tm));
        vm.serializeAddress(json, "engine", address(engine));
        vm.serializeAddress(json, "brainStore", address(engine.brainStore()));
        vm.serializeAddress(json, "qRaceRunner", address(QRaceRunner));
        vm.serializeAddress(json, "brainLearner", address(BrainLearner));
        vm.serializeAddress(json, "qRulesV1", address(QRulesV1));
        vm.serializeAddress(json, "qRulesV1Duel", address(QRulesV1Duel));
        vm.serializeAddress(json, "qRaceCkpt", address(QRaceCkpt));
        vm.serializeAddress(json, "token", address(token));
        vm.serializeAddress(json, "petNFT", address(petNFT));
        vm.serializeAddress(json, "petLens", address(lens));
        vm.serializeAddress(json, "treasury", address(treasury));
        vm.serializeAddress(json, "usdc", usdcAddr);
        vm.serializeAddress(json, "worldCampaign", address(worldCampaign));
        vm.serializeAddress(json, "mirrorChapter", address(mirrorChapter));
        vm.serializeAddress(json, "worldLoops", address(worldLoops));
        vm.serializeAddress(json, "worldRegistry", address(worldRegistry));
        vm.serializeAddress(json, "wagerEscrow", address(wagerEscrow));
        vm.serializeAddress(json, "fieldGate", address(fieldGate));
        vm.serializeAddress(json, "communityCampaign", address(communityCampaign));
        vm.serializeAddress(json, "invertedGhost", address(invertedGhost));
        vm.serializeAddress(json, "communityLoops", address(communityLoops));
        vm.serializeAddress(json, "breeding", address(breeding));
        vm.serializeAddress(json, "genesis", address(genesis));
        vm.serializeAddress(json, "workshop", address(workshop));
        vm.serializeAddress(json, "cdt", cdtAddr);
        vm.serializeAddress(json, "wagers", address(wagers));
        vm.serializeAddress(json, "standings", address(standings));
        vm.serializeAddress(json, "dailyMaze", address(dailyMaze));
        vm.serializeAddress(json, "worldDailyMaze", address(worldDailyMaze));
        vm.serializeAddress(json, "familyTracks", address(familyTracks));
        vm.serializeAddress(json, "tournament", address(cup));
        vm.serializeAddress(json, "ghostPack", address(pack));
        string memory out = vm.serializeAddress(json, "game", address(game));
        vm.writeJson(out, path);
    }
}
