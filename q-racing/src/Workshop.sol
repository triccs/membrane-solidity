// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TrackManager} from "./TrackManager.sol";
import {QRaceEngine} from "./QRaceEngine.sol";
import {Learnability} from "./MazeGen.sol";
import {TileTable} from "./TileTable.sol";
import {Bytes} from "./Bytes.sol";
import {IPetLens} from "./PetLens.sol";

interface IPocketGP {
    function GHOST_ID() external view returns (uint256);
    /// 4 == RETIRED (bred at least once). Retired pets keep Workshop access as a
    /// fun exhibition but race with a FROZEN brain (no-learn).
    function healthOfToken(uint256 id) external view returns (uint8);
}

/// @title Workshop — player-built tracks, published free and curated by data.
/// @notice Anyone may publish a track. There is NO fee and no curator. What
///         stops the list filling with junk is:
///
///           1. the same on-chain admissibility bar the daily maze holds itself
///              to — `TrackManager.addTrack` proves the maze is structurally
///              solvable, and `Learnability.aliasPct` rejects mazes a
///              4-neighbour learner provably cannot represent a policy for
///              (measured: aliasing <=24% -> 87% of brains converge, >=64% ->
///              ~2%), so an unplayable track cannot be published at all;
///
///           2. usage statistics. Every attempt is recorded, so the client can
///              rank and filter by attempts, finishers, finish rate and best
///              time. A track nobody finishes simply never surfaces. Curation
///              is the sort order, not a gatekeeper.
contract Workshop {
    /// Base (unpainted) alias cap; painted submissions get Learnability's looser
    /// PAINTED_MAX_ALIAS. Kept as the public base for the UI/tooling.
    uint256 public constant MAX_ALIAS_PCT = 25;
    /// Tier-A par window (research/track-authoring-rules.md H6): shorter than 8
    /// leaves no room to race, longer than 24 never converged in the corpus.
    uint16 public constant MIN_PAR = 8;
    uint16 public constant MAX_PAR = 24;
    /// Not a fee — a bloat guard. Publishing costs gas already; this just keeps
    /// one address from flooding the registry in a single block.
    uint16 public constant MAX_PUBLISH_PER_DAY = 5;

    // ---- TRACK ROYALTIES -------------------------------------------------
    // Racing a community track pays a small royalty to its author. The racer
    // burns RACE_FEE and the author is minted AUTHOR_SHARE, so net supply falls
    // by (RACE_FEE - AUTHOR_SHARE) = 1 per race. Community racing therefore
    // stays a BYTES SINK, not a faucet — authors are rewarded for building
    // popular tracks without turning the workshop into a mint. Authors racing
    // their own track still pay the fee (they just receive their own share
    // back, netting -1), so self-racing cannot free-inflate attempt counts.
    uint256 public constant RACE_FEE = 2;
    uint256 public constant AUTHOR_SHARE = 1;

    struct Entry {
        address author;
        uint256 trackId;
        uint64 createdAt;
        uint32 attempts;
        uint32 finishes;
        uint16 bestSteps;
        address bestBy;
        uint8 aliasPct;
        uint16 par;
        uint8 w;
        uint8 h;
        bytes32 name;
        uint256 earned;   // cumulative AUTHOR_SHARE royalties paid to the author
    }

    TrackManager public immutable tracks;
    QRaceEngine public immutable engine;
    IPocketGP public immutable game;
    Bytes public immutable token;
    /// tokenId-native reads (owner + race eps) — the game's address-keyed
    /// surface is gone, so the racer's pet arrives as an explicit tokenId.
    IPetLens public immutable lens;

    Entry[] internal entries;
    mapping(address => mapping(uint32 => uint16)) public publishedOnDay;
    /// unique-racer counting, so "attempts" cannot be inflated by one address
    mapping(uint256 => mapping(address => bool)) internal hasRaced;
    mapping(uint256 => uint32) public uniqueRacers;

    event Published(uint256 indexed idx, address indexed author, uint256 trackId, uint8 aliasPct, uint16 par);
    event Raced(uint256 indexed idx, address indexed who, bool finished, uint16 steps);

    error TooAliased(uint256 got, uint256 max);
    error TrackTooLarge(uint256 cells, uint256 max);  // exceeds TrackManager.MAX_TRACK_CELLS
    error DailyPublishLimit();
    error NoSuchTrack();
    error NotOwner();                       // racer must own the pet it runs
    error BadPar(uint256 par);              // H6: par outside [MIN_PAR, MAX_PAR]
    error BadStartCount(uint256 n);         // H2: start count not in {1,2,4}
    error BadFinishCount(uint256 n);        // H4: exactly one finish tile
    error StartsNotEquidistant();           // H2: 4-start fields must be par-equal

    constructor(TrackManager tm, QRaceEngine e, IPocketGP g, Bytes t, IPetLens l) { tracks = tm; engine = e; game = g; token = t; lens = l; }

    function today() public view returns (uint32) { return uint32(block.timestamp / 1 days); }
    function count() external view returns (uint256) { return entries.length; }

    /// Publish a hand-built track. Free. Reverts if it is unsolvable
    /// (addTrack) or too aliased to be learnable (aliasPct).
    function publish(uint8 w, uint8 h, bytes calldata tiles, bytes32 name) external returns (uint256 idx) {
        uint32 d = today();
        if (publishedOnDay[msg.sender][d] >= MAX_PUBLISH_PER_DAY) revert DailyPublishLimit();
        publishedOnDay[msg.sender][d]++;

        // Size ceiling (mirrors TrackManager.MAX_TRACK_CELLS, the single source of
        // truth): reject BEFORE the O(cells) alias scan and the addTrack BFS so an
        // oversized submission cannot burn gas or exceed the 24M budget. addTrack
        // enforces the same bound, so this is a cheap, explicit early-out.
        uint256 cells = uint256(w) * uint256(h);
        uint256 maxCells = tracks.MAX_TRACK_CELLS();
        if (cells > maxCells) revert TrackTooLarge(cells, maxCells);

        uint256 a = Learnability.aliasPct(tiles, w, h);
        uint256 cap = Learnability.aliasCap(tiles);   // 40 if painted, else 25
        if (a > cap) revert TooAliased(a, cap);

        uint256 trackId = tracks.addTrack(w, h, tiles);   // reverts unless solvable
        (,, uint16 par,,, bytes memory starts) = tracks.getTrack(trackId);

        // Tier-A structural gates (research/track-authoring-rules.md): cheap
        // pure-function admissibility the sim-grade convergence check can't run
        // on-chain. Ordered after addTrack so par/starts are already computed.
        if (par < MIN_PAR || par > MAX_PAR) revert BadPar(par);
        uint256 startCount = starts.length / 2;                       // 2 bytes/start
        if (startCount != 1 && startCount != 2 && startCount != 4) revert BadStartCount(startCount);
        uint256 finishCount = _countFinish(tiles);
        if (finishCount != 1) revert BadFinishCount(finishCount);     // H4: one finish on the line
        // H2: 4-car fields need every start exactly par, or D13 won't rotation-
        // train the extra corridors and they become per-race lotteries.
        if (startCount >= 4 && !tracks.equidistantStarts(trackId)) revert StartsNotEquidistant();

        idx = entries.length;
        entries.push(Entry({
            author: msg.sender, trackId: trackId, createdAt: uint64(block.timestamp),
            attempts: 0, finishes: 0, bestSteps: 0, bestBy: address(0),
            aliasPct: uint8(a), par: par, w: w, h: h, name: name, earned: 0
        }));
        emit Published(idx, msg.sender, trackId, uint8(a), par);
    }

    /// Publish a REALM track: a canonical track plus a 2-byte-per-cell
    /// extension plane feeding NN world-channel senses (data-only worlds —
    /// physics stays engine-owned; see TrackManager.addRealmTrack). Same
    /// daily limit, size ceiling and structural gates as publish(); the alias
    /// gate uses the painted cap since world channels are texture-like signal
    /// that de-aliases geometry the same way paint does. Realm tracks never
    /// enter money venues (TrackManager.isRealm is the venue-config check).
    function publishRealm(uint8 w, uint8 h, bytes calldata tiles, bytes calldata extPlane, bytes32 name)
        external
        returns (uint256 idx)
    {
        uint32 d = today();
        if (publishedOnDay[msg.sender][d] >= MAX_PUBLISH_PER_DAY) revert DailyPublishLimit();
        publishedOnDay[msg.sender][d]++;

        uint256 cells = uint256(w) * uint256(h);
        uint256 maxCells = tracks.MAX_TRACK_CELLS();
        if (cells > maxCells) revert TrackTooLarge(cells, maxCells);

        uint256 a = Learnability.aliasPct(tiles, w, h);
        if (a > 40) revert TooAliased(a, 40); // painted-tier cap

        uint256 trackId = tracks.addRealmTrack(w, h, tiles, extPlane);
        (,, uint16 par,,, bytes memory starts) = tracks.getTrack(trackId);
        if (par < MIN_PAR || par > MAX_PAR) revert BadPar(par);
        uint256 startCount = starts.length / 2;
        if (startCount != 1 && startCount != 2 && startCount != 4) revert BadStartCount(startCount);
        if (_countFinish(tiles) != 1) revert BadFinishCount(_countFinish(tiles));
        if (startCount >= 4 && !tracks.equidistantStarts(trackId)) revert StartsNotEquidistant();

        idx = entries.length;
        entries.push(Entry({
            author: msg.sender, trackId: trackId, createdAt: uint64(block.timestamp),
            attempts: 0, finishes: 0, bestSteps: 0, bestBy: address(0),
            aliasPct: uint8(a), par: par, w: w, h: h, name: name, earned: 0
        }));
        emit Published(idx, msg.sender, trackId, uint8(a), par);
    }

    /// Race a community track head-to-head against the Ghost, running the
    /// caller's pet `petId` (any pet the wallet owns — gameplay is token-keyed,
    /// no active-pet switch). Records the statistics the curation chart sorts
    /// on. No snapshot field needed: unlike wagers/tournament/ghost, a workshop
    /// race commits AND settles in this single transaction — there is no future
    /// block, no open bets, and no swap window, so passing the tokenId at entry
    /// IS the snapshot.
    function race(uint256 idx, uint256 petId, uint32 seed) external returns (bool finished, uint16 steps) {
        if (idx >= entries.length) revert NoSuchTrack();
        if (lens.ownerOfToken(petId) != msg.sender) revert NotOwner();
        Entry storage e = entries[idx];

        // Royalty: racer burns RACE_FEE, author is minted AUTHOR_SHARE. Net -1
        // supply keeps this a sink. Authors pay on their own track too.
        token.burn(msg.sender, RACE_FEE);
        token.mint(e.author, AUTHOR_SHARE);
        e.earned += AUTHOR_SHARE;

        uint256[] memory ids = new uint256[](2);
        ids[0] = petId;
        ids[1] = game.GHOST_ID();
        uint8[] memory eps = new uint8[](2);
        eps[0] = lens.raceEpsOfToken(petId);
        eps[1] = 3;

        QRaceEngine.RaceCfg memory cfg;
        cfg.training = false;
        cfg.raceEps = eps;
        cfg.seed = seed == 0 ? uint32(uint256(keccak256(abi.encodePacked(msg.sender, idx, block.timestamp)))) : seed;
        cfg.tierTag = 201; // workshop marker for the UI
        cfg.duelGame = 1; // D17 Lane Blotto: first to 3 lanes, draws re-throw
        // Retired pets keep Workshop access (author still earns their share) but
        // race with a FROZEN brain: training==false already pins the movement Q,
        // and bit 0 (the racer, ids[0]) freezes the duel (Blotto) brain too.
        if (game.healthOfToken(petId) == 4) cfg.noLearnMask = 1;
        (, bool fin, uint16 st) = engine.runRace(msg.sender, ids, e.trackId, cfg);

        e.attempts++;
        if (!hasRaced[idx][msg.sender]) { hasRaced[idx][msg.sender] = true; uniqueRacers[idx]++; }
        if (fin) {
            e.finishes++;
            if (e.bestSteps == 0 || st < e.bestSteps) { e.bestSteps = st; e.bestBy = msg.sender; }
        }
        emit Raced(idx, msg.sender, fin, st);
        return (fin, st);
    }

    function get(uint256 idx) external view returns (Entry memory e, uint32 racers) {
        if (idx >= entries.length) revert NoSuchTrack();
        return (entries[idx], uniqueRacers[idx]);
    }

    /// Bulk read for the curation chart — the client filters and sorts locally
    /// so any combination of thresholds is possible without new contract code.
    function page(uint256 from, uint256 n)
        external view
        returns (
            address[] memory author, uint256[] memory trackId, bytes32[] memory name,
            uint32[] memory attempts, uint32[] memory finishes, uint32[] memory racers,
            uint16[] memory bestSteps, uint16[] memory par, uint8[] memory aliasPct,
            uint64[] memory createdAt, uint256[] memory earned
        )
    {
        uint256 end = from + n;
        if (end > entries.length) end = entries.length;
        uint256 m = end > from ? end - from : 0;
        author = new address[](m); trackId = new uint256[](m); name = new bytes32[](m);
        attempts = new uint32[](m); finishes = new uint32[](m); racers = new uint32[](m);
        bestSteps = new uint16[](m); par = new uint16[](m); aliasPct = new uint8[](m);
        createdAt = new uint64[](m); earned = new uint256[](m);
        for (uint256 i; i < m; i++) {
            Entry storage e = entries[from + i];
            author[i] = e.author; trackId[i] = e.trackId; name[i] = e.name;
            attempts[i] = e.attempts; finishes[i] = e.finishes; racers[i] = uniqueRacers[from + i];
            bestSteps[i] = e.bestSteps; par[i] = e.par; aliasPct[i] = e.aliasPct;
            createdAt[i] = e.createdAt; earned[i] = e.earned;
        }
    }

    /// Cheap pre-flight so the builder UI can show a verdict before a player
    /// spends gas: is this layout solvable, and is it learnable? `admissible`
    /// reflects the paint-aware alias cap (40 painted / 25 unpainted). Note it
    /// does NOT re-run the structural par/start/finish gates — those need the
    /// addTrack BFS; the UI can mirror them client-side.
    function check(uint8 w, uint8 h, bytes calldata tiles)
        external pure returns (uint256 aliasPct, bool admissible)
    {
        aliasPct = Learnability.aliasPct(tiles, w, h);
        admissible = aliasPct <= Learnability.aliasCap(tiles);
    }

    /// Provenance reader for the permissionless WorldRegistry integrity gate
    /// (src/WorldRegistry.sol): given a canonical trackId, return the address
    /// that published it through this Workshop, when it was published, and
    /// whether such a record exists.
    ///
    /// LEAST-INVASIVE by design. Publisher provenance is ALREADY recorded —
    /// `Entry.author` is set on every publish()/publishRealm(); what was missing
    /// was only a trackId->author *reader*. This is a pure additive VIEW: it
    /// mutates no state, adds no storage, and does not touch the hot publish
    /// path (no new SSTORE per publish, no migration). trackIds are unique per
    /// TrackManager.addTrack (trackCount is monotonic and never deduped), so the
    /// first matching entry is authoritative. Cost is O(entries) SLOADs, which
    /// is acceptable for the registry's flat-fee-gated, infrequent registration
    /// call. If the registry ever registers at high frequency, the v2
    /// optimization is a `mapping(uint256 trackId => uint256 entryIdxPlus1)`
    /// populated in publish for O(1) lookup — deferred here precisely because it
    /// would add an SSTORE to every publish (the storage surgery this view
    /// avoids). `createdAt` doubles as the trial-freshness signal the registry
    /// exposes (WorldRegistry.creatorAdvantageWarning).
    function publisherOf(uint256 trackId)
        external
        view
        returns (address author, uint64 publishedAt, bool found)
    {
        for (uint256 i; i < entries.length; i++) {
            Entry storage e = entries[i];
            if (e.trackId == trackId) return (e.author, e.createdAt, true);
        }
        return (address(0), 0, false);
    }

    function _countFinish(bytes calldata tiles) internal pure returns (uint256 c) {
        // L2 step 1 (research/l2-rules-as-data.md): the finish flag is a ROW of
        // the default tile-class table, not an inline `& 4` — route through it so
        // the publish gate cannot drift from the engine's finish semantics.
        for (uint256 i; i < tiles.length; i++) if (TileTable.isFinish(uint8(tiles[i]))) c++;
    }
}
