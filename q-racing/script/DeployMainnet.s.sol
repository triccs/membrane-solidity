// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/*//////////////////////////////////////////////////////////////////////////
    MAINNET DEPLOY PATH — Pocket GP / Q-Racing full stack (chain-id 1)

    This is the production counterpart to script/Deploy.s.sol. It deploys the
    IDENTICAL contract stack and wires the IDENTICAL caller / minter / author /
    writer / scheduler / trainer permissions, registers the SAME tracks, and
    writes ui/deployment.mainnet.json (same schema as ui/deployment.json).

    It differs from Deploy.s.sol in exactly three ways:
      1. It does NOT deploy MockCDT — the real 18-decimal CDT address is passed
         via the `CDT` env var and used verbatim.
      2. It does NOT fund/mint to any TEST_USER (no `cdt.mint(...)`).
      3. It is fully env-parameterized (CDT / REV_DISTRIBUTOR / OWNER) with
         guard rails, and it does NOT train rivals (see the note near the end —
         rival training is ~8,000 on-chain races, far too large for one
         broadcast; it runs post-deploy via scripts/train-rivals.sh).

    OWNERSHIP NOTE (read docs/MAINNET_DEPLOY_RUNBOOK.md §Post-deploy): the stack
    contracts do NOT use OpenZeppelin Ownable / Ownable2Step. Each owned
    contract (TrackManager, QRaceEngine, PocketGP, GhostPack, Tournament,
    Standings, Wagers, ...) sets `owner = msg.sender` in its constructor and exposes
    NO transferOwnership / setOwner function — ownership is fixed at deploy time
    and cannot be moved afterward. (Exception: WagerEscrow DOES expose a
    single-step transferOwnership, but it is still deployed from — and asserted
    owned by — OWNER here like the rest of the stack.) Therefore the ONLY way for `OWNER` to own the
    stack is for the broadcasting deployer key to BE `OWNER`. This script
    enforces that (msg.sender == OWNER) up front and re-verifies owner() == OWNER
    on every owned contract at the end. Broadcast this script from the OWNER key
    (e.g. the multisig, via its forge-compatible signing flow).

    RUN AS SIMULATION ONLY unless you truly intend to deploy: this file is meant
    to be exercised with `forge script ... --rpc-url <rpc>` WITHOUT `--broadcast`
    first. Only add `--broadcast` for the real mainnet deploy.

    Full procedure, cost math, and verification checklist:
        docs/MAINNET_DEPLOY_RUNBOOK.md
//////////////////////////////////////////////////////////////////////////*/

import {Script} from "forge-std/Script.sol";
import {console} from "forge-std/console.sol";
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

/// Minimal decimals() probe — OZ IERC20 does not declare decimals(), so we use
/// a dedicated interface and try/catch it (CDT is a plain 18-dec ERC20, but we
/// verify rather than assume, and tolerate tokens that omit decimals()).
interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

contract DeployMainnet is Script {
    /// Guard-rail failures — fail fast and loud before any deployment.
    error CDTUnset();
    error RevDistributorUnset();
    error OwnerUnset();
    error DeployerIsNotOwner(address deployer, address owner);
    error CDTDecimalsNot18(uint8 got);
    error CDTNoDecimals();
    error OwnershipMismatch(string contractName, address got, address expected);
    error LibraryNotLinked(string libraryName, address at);

    function run() external {
        // ---- Guard rails: required env vars must be set to non-zero -----------
        address cdtAddr = vm.envOr("CDT", address(0));
        address revDistributor = vm.envOr("REV_DISTRIBUTOR", address(0));
        address owner = vm.envOr("OWNER", address(0));
        if (cdtAddr == address(0)) revert CDTUnset();
        if (revDistributor == address(0)) revert RevDistributorUnset();
        if (owner == address(0)) revert OwnerUnset();

        // Ownership is immutable in these contracts (no transferOwnership exists);
        // the deployer becomes the permanent owner. So the broadcasting key MUST
        // be OWNER, else the stack would be owned by the wrong account forever.
        if (msg.sender != owner) revert DeployerIsNotOwner(msg.sender, owner);

        // CDT must be a real 18-decimal ERC20. try/catch defensively.
        try IERC20Decimals(cdtAddr).decimals() returns (uint8 dec) {
            if (dec != 18) revert CDTDecimalsNot18(dec);
        } catch {
            revert CDTNoDecimals();
        }

        console.log("== DeployMainnet: pre-flight ==");
        console.log("  CDT            ", cdtAddr);
        console.log("  REV_DISTRIBUTOR", revDistributor);
        console.log("  OWNER (deployer)", owner);

        vm.startBroadcast();

        // ---- Full stack, identical wiring to script/Deploy.s.sol -------------
        TrackManager tm = new TrackManager();
        console.log("trackManager   ", address(tm));
        QRaceEngine engine = new QRaceEngine(tm);
        console.log("engine         ", address(engine));
        // EIP-170 split + rules modules (research/rules-modules.md): the race
        // path runs in five externally-LINKED libraries (runtime 24,576-byte
        // cap) that forge auto-deploys from the broadcasting key and links into
        // the engine/library bytecode; the engine creates its permanent
        // BrainStore and registers QRulesV1 as rules version 1. Assert all of it
        // so a mis-linked engine can never ship.
        _assertLinked("QRaceRunner", address(QRaceRunner));
        _assertLinked("BrainLearner", address(BrainLearner));
        _assertLinked("QRulesV1", address(QRulesV1));
        _assertLinked("QRulesV1Duel", address(QRulesV1Duel));
        _assertLinked("QRaceCkpt", address(QRaceCkpt));
        _assertLinked("BrainStore", address(engine.brainStore()));
        if (engine.rulesModule(1) != address(QRulesV1)) revert LibraryNotLinked("rules v1", engine.rulesModule(1));
        console.log("  brainStore     ", address(engine.brainStore()));
        console.log("  lib QRaceRunner", address(QRaceRunner));
        console.log("  lib BrainLearner", address(BrainLearner));
        console.log("  lib QRulesV1   ", address(QRulesV1));
        console.log("  lib QRulesV1Duel", address(QRulesV1Duel));
        console.log("  lib QRaceCkpt  ", address(QRaceCkpt));
        // NOTE: no MockCDT here — the real CDT address is used directly.
        PocketGP game = new PocketGP(engine, tm, IERC20(cdtAddr));
        console.log("game           ", address(game));
        engine.setGame(address(game));
        tm.setGame(address(game));            // lets the permissionless daily maze register
        Bytes token = new Bytes(address(game));
        console.log("token          ", address(token));
        game.setToken(token);
        // Pets are ERC-721s minted by the game on createPet; brains key by tokenId.
        PetNFT petNFT = new PetNFT(address(game));
        console.log("petNFT         ", address(petNFT));
        game.setPetNFT(petNFT);
        // The evolution tree (stake, bud, raise, Trial) — worlds registered
        // later via worldCampaign.registerWorld(...), not here.
        // Every budding costs 1 CDT routed to the real RevenueDistributor
        // (owner ruling 2026-09-05).
        WorldCampaign worldCampaign =
            new WorldCampaign(engine, IPetNFTView(address(petNFT)), IERC20(cdtAddr), revDistributor);
        console.log("worldCampaign  ", address(worldCampaign));
        engine.setCaller(address(worldCampaign), true);
        // MirrorChapter: the M5 "signs & mirrors" chapter trainer — it raises
        // the SAME WorldCampaign bud via flash-card alternating mirrors, so it
        // needs engine-caller rights exactly like worldCampaign.
        MirrorChapter mirrorChapter = new MirrorChapter(engine, worldCampaign);
        console.log("mirrorChapter  ", address(mirrorChapter));
        engine.setCaller(address(mirrorChapter), true);
        // GhostChallenge: the inverted-Ghost endgame (post a boss Ghost, players
        // build the curriculum). Reads WorldCampaign buds (IWorldCampaignView),
        // PetNFT ownership, and TrackManager.trackCount; buds cost 1 CDT routed
        // to the real RevenueDistributor exactly like WorldCampaign/Genesis/Breeding.
        GhostChallenge ghostChallenge = new GhostChallenge(
            engine,
            IPetNFTView(address(petNFT)),
            IWorldCampaignView(address(worldCampaign)),
            ITrackCount(address(tm)),
            IERC20(cdtAddr),
            revDistributor
        );
        console.log("ghostChallenge ", address(ghostChallenge));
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
        console.log("worldLoops     ", address(worldLoops));
        engine.setCaller(address(worldLoops), true);
        game.setTokenMinter(address(worldLoops), true);   // mints daily/ghost payouts, burns ghost wagers
        // tokenId-native read helpers split out of PocketGP for EIP-170 headroom.
        PetLens lens = new PetLens(game, petNFT);
        console.log("petLens        ", address(lens));
        // The CDT hatch fee (spam deterrent) joins protocol revenue — point it at
        // the real RevenueDistributor (mainnet), never the deployer.
        game.setRevDistributor(revDistributor);
        Standings standings = new Standings();
        console.log("standings      ", address(standings));
        standings.setWriter(address(game), true);
        game.setStandings(standings);
        DailyMaze dailyMaze = new DailyMaze(tm);
        console.log("dailyMaze      ", address(dailyMaze));
        tm.setAuthor(address(dailyMaze), true);
        game.setDaily(dailyMaze);
        Workshop workshop = new Workshop(tm, engine, IPocketGP(address(game)), token, IPetLens(address(lens)));
        console.log("workshop       ", address(workshop));
        tm.setAuthor(address(workshop), true);   // may register player-built tracks
        engine.setCaller(address(workshop), true);
        game.setTokenMinter(address(workshop), true);   // burns race fee, mints author royalty
        // WorldRegistry: permissionless community worlds built from the
        // registrant's own Workshop-published tracks. Registry only — it never
        // touches the engine, so no engine.setCaller is needed. No owner() either
        // (it has no owner-gated functions), so no ownership assertion below.
        WorldRegistry worldRegistry = new WorldRegistry(workshop, IERC20(cdtAddr), revDistributor);
        console.log("worldRegistry  ", address(worldRegistry));
        // WagerEscrow: the P2P wager ESCROW — the creator-revenue spine (owner
        // rulings 2026-09-06, research/l2-rules-as-data.md). Mirrors
        // Deploy.s.sol exactly: deployed after WorldRegistry, needs the engine's
        // caller rights (runRace + setBrainKind/breedBrains for the commit-scoped
        // frozen clone) and a BYTES minter grant (burn stakes, mint payouts/
        // refunds/rake). The creatorless rake share is minted in BYTES to the
        // real RevenueDistributor — see the BYTES-vs-CDT LAUNCH GATE in
        // research/campaign-launch-runbook.md §Wager-escrow follow-ons.
        // Owned (owner = msg.sender; controls only the capped rakeBps and
        // revDistributor) — asserted below with the rest of the stack.
        WagerEscrow wagerEscrow = new WagerEscrow(
            engine, token,
            IWorkshopPublisher(address(workshop)),
            IWorldRegistryView(address(worldRegistry)),
            revDistributor
        );
        console.log("wagerEscrow    ", address(wagerEscrow));
        engine.setCaller(address(wagerEscrow), true);
        game.setTokenMinter(address(wagerEscrow), true);
        Wagers wagers = new Wagers(engine, token, IGame(address(game)), IPetLens(address(lens)));
        console.log("wagers         ", address(wagers));
        engine.setCaller(address(wagers), true);
        game.setTokenMinter(address(wagers), true);
        // The evolving-boss pack: absorbs community training, molts permissionlessly.
        GhostPack pack = new GhostPack(engine);
        console.log("ghostPack      ", address(pack));
        engine.setCaller(address(pack), true);
        pack.setTrainer(address(game), true);
        game.setGhostPack(pack);
        Tournament cup = new Tournament(token, IWagers(address(wagers)), ITierSource(address(game)), IPetLens(address(lens)));
        console.log("tournament     ", address(cup));
        wagers.setScheduler(address(cup), true);   // may schedule bettable bracket matches
        game.setTokenMinter(address(cup), true);   // mints the prize from the burned entry pool
        // Stage 3: stud market + retire-to-breed lineage (docs/BREEDING-DESIGN.md).
        // Breeding's protocol cut also goes to the real RevenueDistributor.
        Breeding breeding = new Breeding(petNFT, game, engine, token, IERC20(cdtAddr), revDistributor);
        console.log("breeding       ", address(breeding));
        game.setBreeding(address(breeding));             // initBredPet hook + retirement reads
        engine.setCaller(address(breeding), true);       // may run breedBrains
        game.setTokenMinter(address(breeding), true);    // moves the BYTES stud fee (burn+mint)

        // Genesis: the starter ceremony. Players mint a starter for 3 CDT
        // (routed to the real RevenueDistributor), receiving a mutated bud of a
        // certified line. Starter lines are registered post-deploy via
        // genesis.setStarterLine(slot, certifiedCarId) from the OWNER key.
        Genesis genesis = new Genesis(engine, petNFT, IERC20(cdtAddr), revDistributor);
        console.log("genesis        ", address(genesis));
        engine.setCaller(address(genesis), true);        // may run setBrainKind + breedBrains
        game.setPetMinter(address(genesis), true);       // may mint starter PetNFTs

        // ---- Track lineup — IDENTICAL to Deploy.s.sol (data from TrackData) ---
        // Tier lineup (2026-08-30, owner-blessed): all four racing tiers run
        // 4-equidistant-start tracks; tiers 3/4 use QMGOO / QMFORK15. ELITE/LEGEND
        // stay registered for back-compat; TWINFORK is the live 2-car wager track.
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
            // D14 merit-priority contention: contested tile goes to the car closer
            // to the finish; seeded RPS resolves only exact dead heats.
            t.contentionMode = 1;
            game.setTier(i, t);
        }
        // Route 2-car PvP wagers to the purpose-built twin track (TWINFORK).
        game.setDuelTrack(twinfork);

        // ---- Rival training is deliberately NOT done here ---------------------
        // It is ~8,000 on-chain training races. Folding it into this script would
        // make one enormous simulation+broadcast that gets killed part-way and
        // leaves deployment.mainnet.json pointing at addresses with no code
        // (vm.writeJson runs during simulation). Run it POST-deploy, in small
        // resumable txs, via scripts/train-rivals.sh (point RPC/SENDER/GAME at
        // mainnet). See docs/MAINNET_DEPLOY_RUNBOOK.md §"Rival training cost".
        // NOTE (vs Deploy.s.sol): no `cdt.mint(msg.sender, ...)` — no test funding.

        vm.stopBroadcast();

        // ---- Ownership verification (immutable owner; no transfer exists) -----
        // Since owner is fixed at deploy to msg.sender, and we required
        // msg.sender == OWNER above, every owned contract must now report OWNER.
        // We assert it explicitly — the faithful analog of "transfer + verify"
        // for contracts that have no transferOwnership.
        _assertOwner("trackManager", tm.owner(), owner);
        _assertOwner("engine", engine.owner(), owner);
        _assertOwner("game", game.owner(), owner);
        _assertOwner("ghostPack", pack.owner(), owner);
        _assertOwner("worldCampaign", worldCampaign.owner(), owner);
        _assertOwner("mirrorChapter", mirrorChapter.owner(), owner);
        _assertOwner("ghostChallenge", ghostChallenge.owner(), owner);
        _assertOwner("worldLoops", worldLoops.owner(), owner);
        _assertOwner("genesis", genesis.owner(), owner);
        _assertOwner("tournament", cup.owner(), owner);
        _assertOwner("standings", standings.owner(), owner);
        _assertOwner("wagers", wagers.owner(), owner);
        _assertOwner("wagerEscrow", wagerEscrow.owner(), owner);
        console.log("== ownership verified: all owned contracts owned by OWNER ==");

        // ---- Address manifest — same schema as ui/deployment.json -------------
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
        vm.serializeAddress(json, "worldCampaign", address(worldCampaign));
        vm.serializeAddress(json, "mirrorChapter", address(mirrorChapter));
        vm.serializeAddress(json, "ghostChallenge", address(ghostChallenge));
        vm.serializeAddress(json, "worldLoops", address(worldLoops));
        vm.serializeAddress(json, "worldRegistry", address(worldRegistry));
        vm.serializeAddress(json, "wagerEscrow", address(wagerEscrow));
        vm.serializeAddress(json, "breeding", address(breeding));
        vm.serializeAddress(json, "genesis", address(genesis));
        vm.serializeAddress(json, "workshop", address(workshop));
        vm.serializeAddress(json, "cdt", cdtAddr);
        vm.serializeAddress(json, "wagers", address(wagers));
        vm.serializeAddress(json, "standings", address(standings));
        vm.serializeAddress(json, "dailyMaze", address(dailyMaze));
        vm.serializeAddress(json, "tournament", address(cup));
        vm.serializeAddress(json, "ghostPack", address(pack));
        string memory out = vm.serializeAddress(json, "game", address(game));
        vm.writeJson(out, "./ui/deployment.mainnet.json");
        console.log("== wrote ui/deployment.mainnet.json ==");
    }

    function _assertOwner(string memory name, address got, address expected) internal pure {
        if (got != expected) revert OwnershipMismatch(name, got, expected);
    }

    function _assertLinked(string memory name, address lib) internal view {
        if (lib.code.length == 0) revert LibraryNotLinked(name, lib);
    }
}
