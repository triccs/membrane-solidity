// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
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
import {MockCDT} from "../src/MockCDT.sol";
import {WorldCampaign, IPetNFTView} from "../src/WorldCampaign.sol";
import {Standings} from "../src/Standings.sol";
import {DailyMaze} from "../src/DailyMaze.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Workshop, IPocketGP} from "../src/Workshop.sol";
import {Wagers, IGame} from "../src/Wagers.sol";
import {GhostPack} from "../src/GhostPack.sol";
import {Tournament, IWagers, ITierSource} from "../src/Tournament.sol";
import {PetLens, IPetLens} from "../src/PetLens.sol";
import {Breeding} from "../src/Breeding.sol";
import {Genesis} from "../src/Genesis.sol";
import {MirrorChapter} from "../src/MirrorChapter.sol";
import {GhostChallenge, IWorldCampaignView, ITrackCount} from "../src/GhostChallenge.sol";
import {WorldLoops, IWorldCampaignView as IWorldLoopsCampaignView} from "../src/WorldLoops.sol";
import {WorldRegistry} from "../src/WorldRegistry.sol";
import {WagerEscrow, IWorkshopPublisher, IWorldRegistryView} from "../src/WagerEscrow.sol";
import {TrackData} from "./TrackData.sol";

/// Deploys the full Pocket GP stack to anvil, adds the 5 searched tier tracks,
/// configures tiers, and trains every rival brain fully ON-CHAIN (batched txs)
/// so rival play runs through the exact same engine path as the player.
contract Deploy is Script {
    uint16 constant BATCH = 10;

    function run() external {
        vm.startBroadcast();
        TrackManager tm = new TrackManager();
        QRaceEngine engine = new QRaceEngine(tm);
        MockCDT cdt = new MockCDT();
        PocketGP game = new PocketGP(engine, tm, IERC20(address(cdt)));
        engine.setGame(address(game));
        tm.setGame(address(game));            // lets the permissionless daily maze register
        Bytes token = new Bytes(address(game));
        game.setToken(token);
        // Pets are ERC-721s minted by the game on createPet; brains key by tokenId.
        PetNFT petNFT = new PetNFT(address(game));
        game.setPetNFT(petNFT);
        // The evolution tree (stake, bud, raise, Trial) — worlds registered
        // later via worldCampaign.registerWorld(...), not here. Every budding
        // costs 1 CDT routed to the RevenueDistributor (owner ruling 2026-09-05).
        WorldCampaign worldCampaign = new WorldCampaign(
            engine, IPetNFTView(address(petNFT)), IERC20(address(cdt)), vm.envOr("REV_DISTRIBUTOR", msg.sender)
        );
        engine.setCaller(address(worldCampaign), true);
        // MirrorChapter: the M5 "signs & mirrors" chapter trainer — it raises
        // the SAME WorldCampaign bud via flash-card alternating mirrors, so it
        // needs engine-caller rights exactly like worldCampaign.
        MirrorChapter mirrorChapter = new MirrorChapter(engine, worldCampaign);
        engine.setCaller(address(mirrorChapter), true);
        // GhostChallenge: the inverted-Ghost endgame (post a boss Ghost, players
        // build the curriculum). Reads WorldCampaign buds (IWorldCampaignView),
        // PetNFT ownership, and TrackManager.trackCount; buds cost 1 CDT routed
        // to the RevenueDistributor exactly like WorldCampaign/Genesis/Breeding.
        GhostChallenge ghostChallenge = new GhostChallenge(
            engine,
            IPetNFTView(address(petNFT)),
            IWorldCampaignView(address(worldCampaign)),
            ITrackCount(address(tm)),
            IERC20(address(cdt)),
            vm.envOr("REV_DISTRIBUTOR", msg.sender)
        );
        engine.setCaller(address(ghostChallenge), true);
        // WorldLoops: the per-world DAILY + wagerable GHOST unification layer
        // (owner ruling 2026-09-05, "ONE GAME — UNIFICATION RULING"). It holds
        // no bud state — it reads buds via WorldCampaign.budInfo/worldInfo and
        // races them on the engine — so it needs both WorldCampaign (already
        // deployed above) and the engine's caller rights (setBrainKind /
        // breedBrains / runRace, WorldLoops.sol's commit-freeze path). BYTES
        // minting/burning (daily reward, ghost wager burn+payout) is gated by
        // PocketGP as the token's root `game` authority, exactly like
        // Workshop/Wagers/Tournament/Breeding above.
        WorldLoops worldLoops = new WorldLoops(engine, IWorldLoopsCampaignView(address(worldCampaign)), token);
        engine.setCaller(address(worldLoops), true);
        game.setTokenMinter(address(worldLoops), true);   // mints daily/ghost payouts, burns ghost wagers
        // tokenId-native read helpers split out of PocketGP for EIP-170 headroom.
        PetLens lens = new PetLens(game, petNFT);
        // The CDT hatch fee (spam deterrent) joins protocol revenue. On a
        // local anvil there is no RevenueDistributor, so it defaults to the
        // deployer; point REV_DISTRIBUTOR at the real one for a live deploy.
        game.setRevDistributor(vm.envOr("REV_DISTRIBUTOR", msg.sender));
        Standings standings = new Standings();
        standings.setWriter(address(game), true);
        game.setStandings(standings);
        DailyMaze dailyMaze = new DailyMaze(tm);
        tm.setAuthor(address(dailyMaze), true);
        game.setDaily(dailyMaze);
        Workshop workshop = new Workshop(tm, engine, IPocketGP(address(game)), token, IPetLens(address(lens)));
        tm.setAuthor(address(workshop), true);   // may register player-built tracks
        engine.setCaller(address(workshop), true);
        game.setTokenMinter(address(workshop), true);   // burns race fee, mints author royalty
        // WorldRegistry: permissionless community worlds built from the
        // registrant's own Workshop-published tracks. Registry only — it never
        // touches the engine, so no engine.setCaller is needed.
        WorldRegistry worldRegistry =
            new WorldRegistry(workshop, IERC20(address(cdt)), vm.envOr("REV_DISTRIBUTOR", msg.sender));
        // WagerEscrow: the P2P wager ESCROW — the creator-revenue spine now that
        // world-registration fees are dead (owner rulings 2026-09-06,
        // research/l2-rules-as-data.md). Any two agreed parties (or an N-entrant
        // field) run a wagered match on ANY content/mode; a ~3% rake off the pot
        // splits evenly between the world creator (WorldRegistry.worldSpec) and
        // the race/track creator (Workshop.publisherOf), each creatorless half
        // routed to the RevenueDistributor. Escrows + races + clones BYTES-native
        // brains, so it needs BOTH the engine's caller rights (runRace +
        // setBrainKind/breedBrains for the commit-scoped frozen clone) and a BYTES
        // minter grant (burn stakes, mint payouts/refunds/rake) — the same wiring
        // WorldLoops/Wagers/Tournament get above.
        WagerEscrow wagerEscrow = new WagerEscrow(
            engine, token,
            IWorkshopPublisher(address(workshop)),
            IWorldRegistryView(address(worldRegistry)),
            vm.envOr("REV_DISTRIBUTOR", msg.sender)
        );
        engine.setCaller(address(wagerEscrow), true);
        game.setTokenMinter(address(wagerEscrow), true);
        Wagers wagers = new Wagers(engine, token, IGame(address(game)), IPetLens(address(lens)));
        engine.setCaller(address(wagers), true);
        game.setTokenMinter(address(wagers), true);
        // The evolving-boss pack: absorbs community training, molts
        // permissionlessly (cull worst, breed from the two best, probation).
        GhostPack pack = new GhostPack(engine);
        engine.setCaller(address(pack), true);
        pack.setTrainer(address(game), true);
        game.setGhostPack(pack);
        Tournament cup = new Tournament(token, IWagers(address(wagers)), ITierSource(address(game)), IPetLens(address(lens)));
        wagers.setScheduler(address(cup), true);   // may schedule bettable bracket matches
        game.setTokenMinter(address(cup), true);   // mints the prize from the burned entry pool
        // Stage 3: stud market + retire-to-breed lineage (docs/BREEDING-DESIGN.md).
        Breeding breeding = new Breeding(petNFT, game, engine, token, IERC20(address(cdt)),
            vm.envOr("REV_DISTRIBUTOR", msg.sender));
        game.setBreeding(address(breeding));             // initBredPet hook + retirement reads
        engine.setCaller(address(breeding), true);       // may run breedBrains
        game.setTokenMinter(address(breeding), true);    // moves the BYTES stud fee (burn+mint)

        // Genesis: the starter ceremony (owner mints 3 Pokemon-style lines;
        // players mint a starter for 3 CDT, receiving a mutated bud of a
        // certified line). Needs engine-caller rights (setBrainKind/breedBrains)
        // and PetNFT-minter rights (mints the starter token). Starter lines are
        // registered post-deploy via genesis.setStarterLine(slot, certifiedCarId).
        Genesis genesis = new Genesis(engine, petNFT, IERC20(address(cdt)), vm.envOr("REV_DISTRIBUTOR", msg.sender));
        engine.setCaller(address(genesis), true);        // may run setBrainKind + breedBrains
        game.setPetMinter(address(genesis), true);       // may mint starter PetNFTs

        // Tier lineup (2026-08-30, owner-blessed): ALL FOUR racing tiers now run
        // 4-equidistant-start tracks — tier races are 4-car, and on single-start
        // tracks the start pile measurably INVERTS skill. Per track-authoring-
        // rules.md H2, single-start ELITE/LEGEND used as 4-car tier tracks make
        // the weak car WIN 40.5% (weakLast just 6.5%) — an anti-skill lottery
        // (test/TrackForge.t.sol SINGLE4 control). So tier 3 -> QMGOO (6/6
        // converge, slot-fair 47/52/50/51, weakLast 46.5%) and tier 4 ->
        // QMFORK15 (5/6 at budget 560, slot-fair 48/54/50/48, weakLast 43%).
        // ELITE/LEGEND stay registered for other venues/back-compat. The 2-car
        // wager venue races TWINFORK (65.9% faster-brain wins vs TWINSTART's
        // 59.7%), wired below via setDuelTrack.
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
        // TWINFORK is the live 2-car wager track (see setDuelTrack below).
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
        // rival training budgets (races) per slot; player budgets by search:
        // rookie 160, street 240, pro 320, elite 400, legend 560
        // rival budgets (peer strength: 0.6x / 1.0x / 1.4x the player's budget)
        // live in scripts/train-rivals.sh — see the note below.

        for (uint8 i; i < 5; i++) {
            PocketGP.Tier memory t;
            t.trackId = tracks[i];
            t.par = 0;   // filled by setTier from the track
            t.entry = entries[i];
            t.purse = purses[i];
            t.rivalEpsPct = rivalEps[i];
            t.rivalIds = [
                uint256(0xA000) + uint256(i) * 16,
                uint256(0xA001) + uint256(i) * 16,
                uint256(0xA002) + uint256(i) * 16
            ];
            // D14 merit-priority contention: a contested tile goes to the car
            // closer to the finish; seeded RPS resolves only exact dead heats.
            // Measured on QUADSTART-M (test/ContentionSim.t.sol): terminal
            // decisiveness 44%->100%, equal-field win spread 34-63 -> 49-51.
            // All tiers — 4-car tier races are where dice voided earned leads.
            t.contentionMode = 1;
            game.setTier(i, t);
        }
        // Route 2-car PvP wagers to the purpose-built twin track (TWINFORK)
        // instead of the 4-car tier track. TWINSTART was registered but never
        // selected by any venue (Wagers/Tournament both read tierTrack); this is
        // the wiring it was missing. +6.2pp skill-tracking at equal convergence.
        game.setDuelTrack(twinfork);
        // Rival training is deliberately NOT done here. It is ~8,000 on-chain
        // training races; folding it into one forge script means a single
        // enormous simulation+broadcast that gets killed part-way and leaves
        // deployment.json pointing at addresses with no code (vm.writeJson runs
        // during simulation, so the file appears even when nothing landed).
        // scripts/train-rivals.sh does it in small independent txs instead.
        // local convenience: give the deploying account CDT so the UI can hatch
        cdt.mint(msg.sender, 1000 ether);

        vm.stopBroadcast();

        string memory json = "dep";
        vm.serializeAddress(json, "trackManager", address(tm));
        vm.serializeAddress(json, "engine", address(engine));
        // EIP-170 split + rules modules (research/rules-modules.md): the engine
        // creates its permanent BrainStore; the race path lives in five LINKED
        // libraries (QRaceRunner, BrainLearner, QRulesV1, QRulesV1Duel,
        // QRaceCkpt) that forge deploys ahead of the stack (QRulesV1 is rules
        // version 1, registered by the engine constructor).
        vm.serializeAddress(json, "brainStore", address(engine.brainStore()));
        vm.serializeAddress(json, "qRaceRunner", address(QRaceRunner));
        vm.serializeAddress(json, "brainLearner", address(BrainLearner));
        vm.serializeAddress(json, "qRulesV1", address(QRulesV1));
        vm.serializeAddress(json, "qRulesV1Duel", address(QRulesV1Duel));
        vm.serializeAddress(json, "qRaceCkpt", address(QRaceCkpt));
        vm.serializeAddress(json, "token", address(token));
        vm.serializeAddress(json, "petNFT", address(petNFT));
        vm.serializeAddress(json, "petLens", address(lens));
        vm.serializeAddress(json, "worldCampaign", address(worldCampaign));
        vm.serializeAddress(json, "mirrorChapter", address(mirrorChapter));
        vm.serializeAddress(json, "ghostChallenge", address(ghostChallenge));
        vm.serializeAddress(json, "worldLoops", address(worldLoops));
        vm.serializeAddress(json, "worldRegistry", address(worldRegistry));
        vm.serializeAddress(json, "wagerEscrow", address(wagerEscrow));
        vm.serializeAddress(json, "breeding", address(breeding));
        vm.serializeAddress(json, "genesis", address(genesis));
        vm.serializeAddress(json, "workshop", address(workshop));
        vm.serializeAddress(json, "cdt", address(cdt));
        vm.serializeAddress(json, "wagers", address(wagers));
        vm.serializeAddress(json, "standings", address(standings));
        vm.serializeAddress(json, "dailyMaze", address(dailyMaze));
        vm.serializeAddress(json, "tournament", address(cup));
        vm.serializeAddress(json, "ghostPack", address(pack));
        string memory out = vm.serializeAddress(json, "game", address(game));
        vm.writeJson(out, "./ui/deployment.json");
    }
}
