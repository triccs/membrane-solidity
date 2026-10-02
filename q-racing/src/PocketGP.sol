// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {TrackManager} from "./TrackManager.sol";
import {Bytes} from "./Bytes.sol";
import {PetNFT} from "./PetNFT.sol";
import {DailyMaze} from "./DailyMaze.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Standings} from "./Standings.sol";
import {GhostPack} from "./GhostPack.sol";

/// Breeding registry read surface (src/Breeding.sol). Retirement state lives
/// THERE — single source of truth; PocketGP only READS it at its two gates
/// (healthOfToken grade, league-race entry). No mirror bit, so the two can
/// never diverge.
interface IBreedingReg {
    function retired(uint256 tokenId) external view returns (bool);
}

/// @title PocketGP — the Tamagotchi shell, fully on-chain.
/// @notice The player never steers; races run hands-off inside QRaceEngine.
///         The care loop is hunger/mood only — there is NO energy meter and
///         nothing ever gates training (energy was cut as a gacha mechanic
///         with bad incentives). Feeding keeps the runner calm on race day
///         (mood maps to the engine's "race nerves" epsilon); Bytes is the
///         internal reward balance (byte-minter's role, simplified).
contract PocketGP {
    uint64 internal constant BASE_SATIATION = 25 minutes;
    // START_BYTES is GONE (owner ruling): a hatch-time BYTES grant turned the
    // CDT pet purchase into an arb vector. Users train with gas, so the game
    // is otherwise free to enter; every BYTES in supply is now race-earned.
    /// A pet costs USDC to hatch — a SPAM DETERRENT, not a revenue play.
    /// Without a cost, BYTES is farmable by script: spin up fresh addresses,
    /// take the first-win purses, repeat. Identity is free on-chain, so the
    /// mint has to cost something real.
    /// OWNER RULING 2026-09-27: every q-racing fee is USDC (6 decimals — 3e6 is
    /// $3, never an 18-decimal constant) paid to the q-racing Treasury
    /// (src/Treasury.sol), which parks idle USDC as protocol-owned liquidity and
    /// pays its yield to the Monday daily finishers. USDC is a plain ERC20 (no
    /// fee-on-transfer / rebasing) so a straight transferFrom is safe.
    IERC20 public immutable usdc;
    address public treasury;
    uint256 public petPrice = 3e6;   // 3 USDC (6 decimals)
    uint256 internal constant PAINT_PRICE = 25;
    uint8 internal constant NUM_PAINTS = 8;

    // snack tiers: pricier snacks keep the runner full for longer
    uint64[3] internal SATIATION = [uint64(25 minutes), 60 minutes, 150 minutes];
    uint256[3] internal SNACK_PRICE = [uint256(10), 15, 25];
    uint256[2] internal SNACK_UPG_COST = [uint256(80), 250];
    uint32[4] internal FOCUS_MULT_PCT = [uint32(100), 70, 50, 30];
    uint256[3] internal FOCUS_COST = [uint256(70), 200, 500];
    /// Owner ruling 2026-09-03: alpha-selling tutors RETIRED — measured
    /// PLACEBO for tabular (dud rate and converged skill are alpha-invariant
    /// from 100K to 200K) and POISON for NN brains (any hot alpha diverges
    /// shared weights). Alpha is per-kind fixed at the measured optima; the
    /// tutor upgrade now sells PROBE CADENCE — how often trainBatch checks
    /// whether an NN pet's brain has converged (pace and gas, never outcome:
    /// the frozen policy's quality is protocol-determined; a better tutor
    /// just catches the peak in fewer wasted races).
    uint32 internal constant TABULAR_ALPHA_PPM = 100_000;
    /// 6_250 with the Q8.8 kernel (finding #11: at sub-resolution the old
    /// 12_500 is the churn-dominant rate — measured 8/20 LEGEND duds vs
    /// 1/20 at the calm clock).
    uint32 internal constant NN_ALPHA_PPM = 6_250;
    uint8[4] internal PROBE_EVERY = [uint8(10), 8, 6, 4];

    /// Probe-and-freeze graduation (research/neural-brain-v1.md finding #7:
    /// NN training must never be an open tap — continued training past
    /// convergence measurably destroys the brain). Free and default for
    /// every NN pet; resumeTraining is the informed opt-out.
    mapping(uint256 => bool) public graduated;

    event Graduated(uint256 indexed id, uint32 trainRaces);

    error PetGraduated();
    uint256[3] internal TUTOR_COST = [uint256(100), 300, 700];

    struct Pet {
        bool exists;
        string name;
        uint8 paint;
        uint16 paintsOwned;   // bitmask
        uint64 fedTs;
        uint16 streak;
        uint8[3] upgrades;    // snack, focus, tutor
        uint32 trainRaces;
        uint32 races;
        uint32 wins;
        uint32 seedBase;   // per-pet training seed origin (see train())
        bool bred;         // born of Breeding.breed -> trains on the COOLED
                           // schedule (see _trainEpsPct); packs into the slot.
    }

    struct Tier {
        uint256 trackId;
        uint16 par;          // filled from the track at setTier
        uint32 entry;
        uint32[4] purse;
        uint8 rivalEpsPct;
        uint256[3] rivalIds;
        uint8 contentionMode; // D14: 0 = legacy RPS on every conflict; 1 =
                              // merit-priority (earned lead converts, RPS only
                              // on exact dead heats). Tier races only — the
                              // 2-car money venues (ghost wager, daily) stay
                              // legacy pending an owner ruling.
    }

    // ---- THE GHOST -------------------------------------------------------
    // A single GLOBAL brain that trains alongside everyone: every player
    // training race also trains the Ghost on that same track, so it grows with
    // the whole community rather than sitting frozen like the league field.
    // Players stake BYTES to race it head-to-head. This is what makes an
    // opponent worth having — the league rivals are the ladder, the Ghost is
    // the thing that gets better while you sleep.
    uint256 public constant GHOST_ID = 0x6057;
    uint32 public ghostRaces;
    /// You STAKE BYTES on the Ghost — win more, lose more. Retry as often as
    /// you like; the stake is burned on every loss, and the payout lands once a
    /// day on your first win.
    ///
    /// The multiplier DECAYS with each attempt that day (180% → 160% → …,
    /// floored at 100%), which is what stops "retry until you win" from being
    /// a money printer. With a flat 1.8x, grinding retries is +EV for anything
    /// above a ~36% win rate; with the decay, each extra attempt is worth less
    /// than the last while still costing a full stake, so the grind pays for
    /// itself and no further.
    uint256 public constant MAX_STAKE = 500;
    uint16 public constant GHOST_MULT_START_PCT = 180;
    uint16 public constant GHOST_MULT_STEP_PCT = 20;
    uint16 public constant GHOST_MULT_FLOOR_PCT = 100;
    mapping(uint32 => mapping(address => bool)) public ghostPaidToday;
    mapping(uint32 => mapping(address => uint16)) public ghostTriesToday;

    /// The decaying win-multiplier as a function of attempts today: 180% - 20%
    /// per try, floored at 100%. Shared by the Ghost and the daily wager.
    function _decayMult(uint256 tries) internal pure returns (uint16) {
        uint256 dec = tries * GHOST_MULT_STEP_PCT;
        return dec + GHOST_MULT_FLOOR_PCT >= GHOST_MULT_START_PCT
            ? GHOST_MULT_FLOOR_PCT
            : uint16(GHOST_MULT_START_PCT - dec);
    }

    /// What a win would pay right now, per unit staked (percent).
    function ghostMultPct(address who) public view returns (uint16) {
        return _decayMult(ghostTriesToday[today()][who]);
    }

    // ---- DAILY MAZE ------------------------------------------------------
    uint32 public constant DAY = 1 days;
    mapping(uint32 => mapping(address => bool)) public dailyClaimed;   // paid, not attempted
    uint256 public constant DAILY_REWARD = 40;
    // ---- RACE-DAY WEATHER ------------------------------------------------
    // Shared conditions rolled per day. Measured on the Pro circuit: a trained
    // pet wins 83% in calm but only 51% at 6% and 40% at 15%, while an
    // under-trained pet stays pinned at 7-11% — so weather makes outcomes
    // genuinely uncertain WITHOUT erasing skill. At 22% the gap collapses to 23
    // points and skill stops mattering, which is why the band is capped at 15.
    // Costs the brain nothing to learn: it is applied to every car equally at
    // race time and never enters the state hash.
    uint8 public constant WEATHER_MAX_PCT = 15;

    /// deterministic per day, same for everyone
    function weatherPct() public view returns (uint8) {
        uint256 r = uint256(keccak256(abi.encodePacked("weather", today()))) % 100;
        if (r < 40) return 0;         // 40% calm
        if (r < 75) return 4;         // 35% breezy
        if (r < 95) return 9;         // 20% wet
        return WEATHER_MAX_PCT;       //  5% squall
    }

    // ---- CONSUMABLES ------------------------------------------------------
    // Design rule learned from the boost experiments: a consumable may modify
    // the RACE, never the BRAIN. Anything that changes what the pet must learn
    // (new tiles, new senses) degrades convergence; anything that nudges a
    // single race is free. Both of these are pure race-time modifiers.
    uint256 public constant TONIC_PRICE = 30;   // steadies the paws for one race
    uint256 public constant TREAD_PRICE = 45;   // cancels the weather for one race
    // Consumables are the pet's, so they ride with the token: keyed by tokenId.
    mapping(uint256 => uint16) public tonics;
    mapping(uint256 => uint16) public treads;

    // Burn from the resolved OWNER (player), not msg.sender: a burner buys with
    // the owner's BYTES, and the consumable rides with the pet's tokenId anyway.
    function buyTonic(uint256 id, uint16 n) external { address player = _own(id); token.burn(player, TONIC_PRICE * n); tonics[id] += n; }
    function buyTread(uint256 id, uint16 n) external { address player = _own(id); token.burn(player, TREAD_PRICE * n); treads[id] += n; }

    /// Race epsilon actually used: mood, plus weather, minus whatever the
    /// player spent to counteract it. Keyed by the racing pet's tokenId.
    function _epsWithConditions(uint256 id, bool useTonic, bool useTread) internal returns (uint8) {
        Pet storage p = pets[id];
        uint256 eps = _raceEpsPct(p);
        uint8 w = weatherPct();
        if (useTread && treads[id] > 0) { treads[id]--; w = 0; }
        eps += w;
        if (useTonic && tonics[id] > 0) { tonics[id]--; eps = eps > 3 ? eps - 3 : 0; }
        return uint8(eps > 25 ? 25 : eps);
    }



    error NotOwner();
    error BadTier();
    error BadCount();
    error BadStake();
    error TierLocked();
    error GhostPending();     // one ghost commit at a time; settle it first (settleGhost is permissionless)
    error NoGhostCommit();
    error SeedNotReady();     // the seed block has not been mined yet
    error PetRetired();       // retired-to-stud: brain-mutating action or wager barred
    error BadSession();       // grantSession: zero key or non-future expiry

    // ---- FINISH-RELIABILITY HEALTH BADGE ---------------------------------
    // Research proved engine skill is BIMODAL (research/photo-finish-live.md
    // appendix): healthy-vs-healthy is ~a coin flip, healthy-vs-dud is 100-0,
    // and there are NO intermediate speed classes. So a pet has a reliability
    // STATE, not a speed class. We keep a rolling window of the pet's last
    // up-to-16 REAL (non-training) finishes as a bitfield and grade it in
    // healthOfToken(); wager entry gates on HEALTHY so a dud — a guaranteed
    // 100-0 loss, the worst possible experience — can never be fielded.
    // The finish window is the PET's record, so it rides with the token:
    // keyed by tokenId, like every other read on this surface.
    mapping(uint256 => uint16) public recentFinishBits;  // 1 = finished, bit0 = most recent
    mapping(uint256 => uint8) public recentCount;         // saturates at 16

    /// Push one real-race outcome into the rolling 16-race window: shift the
    /// bits left (dropping the 17th-oldest, since the field is uint16), set
    /// bit0 on a finish, and grow the count up to a cap of 16.
    function _recordFinish(uint256 id, bool finished) internal {
        recentFinishBits[id] = (recentFinishBits[id] << 1) | (finished ? uint16(1) : uint16(0));
        if (recentCount[id] < 16) recentCount[id]++;
    }

    function _popcount16(uint16 x) internal pure returns (uint8 c) {
        unchecked { for (uint16 v = x; v != 0; v &= (v - 1)) c++; }
    }

    /// Finish-reliability grade: 0 UNRATED, 1 DUD, 2 MARGINAL, 3 HEALTHY.
    /// The window is exactly 16 bits and unused high bits are always 0, so a
    /// full-word popcount equals "finishes among the last n races".
    /// Thresholds follow the measured bimodality (see the note above and
    /// research/photo-finish-live.md appendix):
    ///   - HEALTHY needs >=4 recent races AND >=75% finished. A converged brain
    ///     finishes ~100%, so it clears this within a handful of races; nothing
    ///     else does.
    ///   - DUD is the measured "more training won't fix it" state: a
    ///     well-trained pet (>=60 train races) that keeps racing yet has NOT
    ///     finished a single one of its last >=6. This is exactly the car that
    ///     loses 100-0, so it must be kept out of wagers.
    ///   - MARGINAL: it has finished at least once but hasn't proven HEALTHY.
    ///   - UNRATED: not enough signal yet (or not a pet).
    /// tokenId-native health grade: 0 UNRATED, 1 DUD, 2 MARGINAL, 3 HEALTHY,
    /// 4 RETIRED (has bred — barred from racing entries; the wager/tournament
    /// gates require exactly HEALTHY, so RETIRED is rejected there for free.
    /// UI: treats unknown grades as unrated, acceptable this stage).
    function healthOfToken(uint256 id) public view returns (uint8) {
        Pet storage p = pets[id];
        if (!p.exists) return 0;                               // not a pet
        if (_isRetired(id)) return 4;                          // RETIRED
        uint8 n = recentCount[id];
        uint8 f = _popcount16(recentFinishBits[id]);          // finishes in window
        if (n >= 4 && uint256(f) * 4 >= uint256(n) * 3) return 3;                 // HEALTHY: >=75%
        if (n >= 6 && f == 0 && p.trainRaces >= 60) return 1;                     // DUD
        if (f > 0) return 2;                                                       // MARGINAL
        return 0;                                                                  // UNRATED
    }

    // ---- CORE STATE ------------------------------------------------------
    address public owner;
    QRaceEngine public immutable engine;
    TrackManager public immutable tracks;

    // ---- PET IDENTITY (ERC-721, fully token-keyed) -----------------------
    // Pets are NFTs; ALL pet state AND every gameplay entrypoint key off the
    // tokenId, so a wallet plays ANY pet it owns with no switching tx — the
    // old activePet register + setActivePet + the address-taking wrapper layer
    // were deleted (owner ruling: "switching becomes a tx each time + dormant
    // pets can't be raced"). Which pet the player is "on" is a pure client
    // choice. Every state-mutating entrypoint guards with _own(id); the
    // commitment venues (Wagers open/accept, Tournament register, ghost
    // commit) still SNAPSHOT the tokenId at the commitment moment, unchanged.
    PetNFT public petNFT;
    function setPetNFT(PetNFT n) external onlyOwner { petNFT = n; }
    /// Grant/revoke another contract the right to mint PetNFTs. PocketGP is the
    /// PetNFT's root `game` (only it may call petNFT.setMinter), so this is the
    /// sole admin surface for adding minters — e.g. Genesis, which mints starter
    /// pets directly (Breeding, by contrast, mints via initBredPet and needs no
    /// minter grant).
    function setPetMinter(address m, bool ok) external onlyOwner { petNFT.setMinter(m, ok); }

    /// THE ownership guard, now SESSION-AWARE and returning the resolved OWNER.
    /// The caller passes if it either (a) owns the pet, or (b) holds the owner's
    /// live session key (burner delegation, see the SESSION block below).
    /// ownerOf reverts NotMinted for a never-hatched id, and both mint paths set
    /// pets[id].exists, so a passing check also proves the pet is real.
    ///
    /// Returns `player` = ownerOf(id), resolved AT CALL TIME. EVERY guarded
    /// entrypoint routes fees, rewards, and per-wallet limits through this
    /// returned address — never msg.sender — so a session key (burner) can drive
    /// the pet with zero prompts yet NEVER receives BYTES, never consumes the
    /// owner's once-a-day payout slots for itself, and never pays from its own
    /// balance. Resolving the owner live also means a pet TRANSFER instantly
    /// strips the old owner's session access to it: the new owner is returned,
    /// and the old owner's session key no longer matches.
    function _own(uint256 id) internal view returns (address player) {
        player = petNFT.ownerOf(id);          // reverts NotMinted for a phantom id
        if (msg.sender == player) return player;
        Session storage s = sessions[player]; // the CURRENT owner's session
        if (s.key == msg.sender && s.expiry >= block.timestamp) return player;
        revert NotOwner();
    }

    // ---- SESSION-KEY DELEGATION (burner play) ----------------------------
    // A pet owner authorizes a browser "burner" key to drive ALL their pets
    // with ZERO per-action wallet prompts. The session key is a pure ACTUATOR:
    // _own() resolves the owner and every guarded entrypoint routes value/limits
    // through that owner, so the burner spends the OWNER's BYTES and rewards land
    // on the OWNER, never the burner. Scope is deliberately PocketGP's gameplay
    // care loop (feed/train/race/daily/ghost). PetNFT transfers and approvals are
    // UNTOUCHED — a burner can play a pet but can never move, sell, or approve
    // it. The sibling contracts (Wagers/Workshop/Tournament/Breeding) keep their
    // own strict owner checks this pass; a v2 could teach them the same
    // sessionOf() read if burner PvP/crafting is ever wanted.
    struct Session { address key; uint64 expiry; }
    mapping(address owner => Session) internal sessions;
    uint64 public constant MAX_SESSION = 30 days;

    event SessionGranted(address indexed owner, address indexed key, uint64 expiry);
    event SessionRevoked(address indexed owner);

    /// Authorize `key` to play ALL the caller's pets until `expiry` (clamped to
    /// at most 30 days out). Re-granting OVERWRITES any prior session outright —
    /// there is exactly one live burner per owner. The stored/emitted expiry is
    /// the clamped value, so sessionOf() and the event always agree.
    function grantSession(address key, uint64 expiry) external {
        if (key == address(0) || expiry <= block.timestamp) revert BadSession();
        uint64 cap = uint64(block.timestamp) + MAX_SESSION;
        if (expiry > cap) expiry = cap;
        sessions[msg.sender] = Session({key: key, expiry: expiry});
        emit SessionGranted(msg.sender, key, expiry);
    }

    /// Immediately revoke the caller's session key. The burner can no longer act
    /// for any of the caller's pets from the next block on.
    function revokeSession() external {
        delete sessions[msg.sender];
        emit SessionRevoked(msg.sender);
    }

    /// The live session for `owner_`: (key, expiry). Zero key == none/revoked.
    function sessionOf(address owner_) external view returns (address key, uint64 expiry) {
        Session storage s = sessions[owner_];
        return (s.key, s.expiry);
    }

    mapping(uint256 => Pet) internal pets;
    mapping(uint8 => Tier) internal tiers;
    uint8 public tierCount;
    mapping(uint256 => uint16[8]) internal trophies;
    mapping(uint256 => uint16[8]) internal bestSteps;
    /// bitmask of tiers whose purse this pet has already collected — a
    /// circuit is a milestone, not an income stream (keyed by tokenId)
    mapping(uint256 => uint8) public pursePaid;

    /// One win unlocks the next circuit — winning IS the milestone. Difficulty
    /// lives in the races themselves (rival sharpness per tier), not in
    /// stacking extra requirements on the gate.
    uint16 public constant WINS_TO_ADVANCE = 1;

    event GhostChallenge(address indexed player, uint8 tier, uint256 stake, uint16 multPct, bool won, bool paidToday, uint256 petId);
    event GhostCommitted(address indexed player, uint8 tier, uint256 stake, uint16 multPct, uint64 targetBlock);
    event GhostRearmed(address indexed player, uint64 targetBlock);
    /// steps = the pet's tick count this run (finisher's time when `finished`);
    /// petId identifies the racer so the app can show a pet name on the "fastest
    /// daily" board/ticker (indexer request).
    event DailyRun(address indexed player, uint32 day, bool finished, uint8 rank, uint16 steps, uint256 petId);

    constructor(QRaceEngine e, TrackManager tm, IERC20 usdc_) {
        owner = msg.sender; engine = e; tracks = tm; usdc = usdc_; treasury = msg.sender; // replace via setTreasury at deploy
    }

    function today() public view returns (uint32) { return uint32(block.timestamp / 1 days); }

    // ---- ADMIN -----------------------------------------------------------
    function setPetPrice(uint256 p) external onlyOwner { petPrice = p; }
    function setTreasury(address to) external onlyOwner { treasury = to; }
    /// let another game contract (e.g. Wagers escrow) mint/burn BYTES
    function setTokenMinter(address m, bool ok) external onlyOwner { token.setMinter(m, ok); }

    function setTier(uint8 idx, Tier calldata t) external onlyOwner {
        tiers[idx] = t;
        (,, uint16 par,,,) = tracks.getTrack(t.trackId);
        tiers[idx].par = par;
        if (idx + 1 > tierCount) tierCount = idx + 1;
    }

    /// On-chain rival training: batched training races so rivals learn through
    /// the exact same engine path the player uses (no cross-engine drift).
    function trainRival(uint8 tierIdx, uint8 rivalSlot, uint16 count, uint32 seedBase, uint8 epsPct) external onlyOwner {
        Tier storage t = tiers[tierIdx];
        uint256[] memory ids = new uint256[](1);
        ids[0] = t.rivalIds[rivalSlot];
        for (uint16 r; r < count; r++) {
            QRaceEngine.RaceCfg memory cfg;
            cfg.training = true;
            cfg.epsPct = epsPct;
            cfg.decay = true;
            cfg.raceEps = new uint8[](0);
            unchecked { cfg.seed = seedBase + uint32(r) * 137; }
            cfg.alphaPpm = 100_000;
            cfg.tierTag = tierIdx;
            engine.runRace(address(uint160(ids[0])), ids, t.trackId, cfg);
        }
    }

    // ---- PET -------------------------------------------------------------
    /// Caller must approve `petPrice` of USDC to this contract first. Mints a
    /// fresh pet NFT (tokenId from 1). A wallet may hold a whole stable —
    /// each createPet mints one more token, all playable directly by id.
    /// NO BYTES grant on hatch (owner ruling — see the START_BYTES note up
    /// top): the pet earns its first BYTES on the track.
    function createPet(string calldata name) external returns (uint256 id) {
        if (petPrice > 0) require(usdc.transferFrom(msg.sender, treasury, petPrice), "usdc");
        id = petNFT.mint(msg.sender);
        Pet storage p = pets[id];
        p.exists = true;
        p.name = name;
        p.paintsOwned = 1;
        p.fedTs = uint64(block.timestamp);
        p.seedBase = mix(uint32(id), 0xC0FFEE);
    }

    // ---- BREEDING (stage 3; src/Breeding.sol owns all breeding state) -----
    /// The Breeding contract: sole caller of initBredPet, and the single source
    /// of truth for retirement (read via IBreedingReg at the two gates).
    address public breeding;
    function setBreeding(address b) external onlyOwner { breeding = b; }

    /// True if the token has bred at least once — retired from RACING entries
    /// (league/wagers/tournaments) but still breedable/scoutable forever.
    function _isRetired(uint256 id) internal view returns (bool) {
        return breeding != address(0) && IBreedingReg(breeding).retired(id);
    }

    /// The Genesis starter ceremony (src/Genesis.sol) — the second caller of
    /// initBredPet (owner ruling 2026-09-27: a Genesis starter is a first-class
    /// PocketGP pet, "one citizenship").
    address public genesis;
    function setGenesis(address g) external onlyOwner { genesis = g; }

    /// Hatch an INHERITED-brain pet — the mint hook for Breeding.breed AND for
    /// Genesis.mintStarter (a starter is a mutated self-cross BUD of a certified
    /// line: an inherited brain exactly like a bred child). Mirrors createPet
    /// minus the fee (Breeding/Genesis charge their own, routed to the Treasury)
    /// and minus the name (EIP-170 squeeze — born unnamed; rename()). PocketGP
    /// is the PetNFT's root minter, so minting HERE spares a setPetMinter grant.
    /// The pet is flagged `bred` -> the cooled training schedule (the 90% ramp
    /// CORRUPTS an inherited brain, docs/BREEDING-DESIGN.md). A Genesis starter
    /// is additionally born GRADUATED (frozen): it is a bud of CERTIFIED stock,
    /// and every post-certification TD regime measured (finding #18/#19, seven
    /// regimes incl. probe-freeze and gentle eps-15) destroys the certified
    /// transfer — "training = SELECTION" for genesis brains. resumeTraining is
    /// the informed opt-out, exactly as for a probe-graduated NN pet (the flag
    /// only gates NN kinds; a tabular starter trains cooled).
    function initBredPet(address owner_) external returns (uint256 id) {
        bool starter = msg.sender == genesis;
        if (msg.sender != breeding && !starter) revert NotOwner();
        id = petNFT.mint(owner_);
        Pet storage p = pets[id];
        p.exists = true;
        p.paintsOwned = 1;
        p.fedTs = uint64(block.timestamp);
        p.seedBase = mix(uint32(id), 0xB4ED);
        p.bred = true;
        if (starter) graduated[id] = true;
    }

    function rename(uint256 id, string calldata name) external { _own(id); pets[id].name = name; }

    /// Feeding refreshes satiation. Never required to play — a hungry runner
    /// just drives with shakier paws (higher race epsilon).
    function feed(uint256 id) external {
        address player = _own(id);
        Pet storage p = pets[id];
        token.burn(player, SNACK_PRICE[p.upgrades[0]]);   // owner's BYTES, not the burner's
        p.fedTs = uint64(block.timestamp);
    }

    /// kind: 0 snack (satiation), 1 focus, 2 tutor
    function buyUpgrade(uint256 id, uint8 kind) external {
        address player = _own(id);
        Pet storage p = pets[id];
        uint8 lvl = p.upgrades[kind];
        uint256 cost;
        if (kind == 0) { if (lvl >= 2) revert BadCount(); cost = SNACK_UPG_COST[lvl]; }
        else if (kind == 1) { if (lvl >= 3) revert BadCount(); cost = FOCUS_COST[lvl]; }
        else { if (lvl >= 3) revert BadCount(); cost = TUTOR_COST[lvl]; }
        token.burn(player, cost);   // owner pays
        p.upgrades[kind] = lvl + 1;
    }

    function buyPaint(uint256 id, uint8 idx) external {
        address player = _own(id);
        if (idx >= NUM_PAINTS) revert BadCount();
        Pet storage p = pets[id];
        if (p.paintsOwned & (uint16(1) << idx) == 0) {
            token.burn(player, PAINT_PRICE);   // owner pays
            p.paintsOwned |= uint16(1) << idx;
        }
        p.paint = idx;
    }

    // ---- MOOD ------------------------------------------------------------
    /// mood level 1..4: grumpy (starving), peckish, happy, pumped.
    /// Purely hunger + streak; nothing here ever gates an action.
    function _moodLevel(Pet storage p) internal view returns (uint8 lvl) {
        uint64 satiation = SATIATION[p.upgrades[0]];
        uint64 since = uint64(block.timestamp) - p.fedTs;
        if (since < satiation) lvl = p.streak >= 2 ? 4 : 3;
        else if (since < 2 * satiation) lvl = 2;
        else lvl = 1;
    }
    /// race-day nerves: mood epsilon x focus chip; a starving engine coughs
    function _raceEpsPct(Pet storage p) internal view returns (uint8) {
        uint8 lvl = _moodLevel(p);
        uint32 base = lvl == 4 ? 2 : lvl == 3 ? 3 : lvl == 2 ? 7 : 12;
        uint32 eps = base * FOCUS_MULT_PCT[p.upgrades[1]] / 100;
        if (lvl == 1) eps += 4;
        if (eps > 20) eps = 20;
        return uint8(eps);
    }
    /// A BRED pet trains at this flat epsilon instead of the fresh ramp.
    /// MEASURED (docs/BREEDING-DESIGN.md): an inherited brain is CORRUPTED by
    /// the 90% restart (100%-inheritance children fell from 88% race-ready to
    /// 0-25% after "training"), while the cooled regime is non-corrupting
    /// (molt.js Q1: 0/3 converged brains broke at eps=15%). The design band is
    /// 15-20%; 20 takes the top of it so the child still explores enough to
    /// fill the 60% of rows the young-brain discount dropped.
    uint8 internal constant BRED_TRAIN_EPS = 20;

    /// training epsilon schedule: 90% cooling to 15% as lifetime runs accrue.
    /// Bred pets skip the ramp entirely — they start COOLED (see above).
    function _trainEpsPct(Pet storage p) internal view returns (uint8) {
        if (p.bred) return BRED_TRAIN_EPS;
        uint256 drop = uint256(p.trainRaces) * 4 / 10;
        return uint8(drop >= 75 ? 15 : 90 - drop);
    }

    // ---- TRAINING --------------------------------------------------------
    uint16 public constant MAX_TRAIN_BATCH = 20;

    /// Bulk practice: run `count` training races in ONE transaction, rotating
    /// over every unlocked circuit up to `tierIdx`. Rotation matters — drilling
    /// a single track makes a pet FORGET the earlier ones.
    function trainBatch(uint256 id, uint8 tierIdx, uint16 count) external returns (uint16 finishes) {
        address player = _own(id); _notCommitted(id);
        // A retired stud's brain is FROZEN forever (see clearHead): training
        // exists only to mutate the Q-table, so on a frozen brain it is a pure
        // gas-burning no-op. Revert loudly instead of silently doing nothing.
        if (_isRetired(id)) revert PetRetired();
        if (tierIdx >= tierCount) revert BadTier();
        if (count == 0 || count > MAX_TRAIN_BATCH) revert BadCount();
        if (!_tierUnlocked(id, tierIdx)) revert TierLocked();
        uint8 pk = engine.brainKind(id);
        if (pk != 0 && graduated[id]) revert PetGraduated();
        uint8 n;
        uint8[] memory rot = new uint8[](uint256(tierIdx) + 1);
        for (uint8 i; i <= tierIdx; i++) if (_tierUnlocked(id, i)) rot[n++] = i;
        uint8 probeEvery = PROBE_EVERY[pets[id].upgrades[2]];
        for (uint16 k; k < count; k++) {
            (, bool fin,) = _trainOnce(id, rot[k % n], player);
            if (fin) finishes++;
            // probe-and-freeze: greedy-probe the TARGET tier every
            // probeEvery races; freeze the brain the moment it's good
            if (pk != 0 && (k + 1) % probeEvery == 0 && _greedyProbe(id, tierIdx, player)) {
                graduated[id] = true;
                emit Graduated(id, pets[id].trainRaces);
                break;
            }
        }
    }

    /// One greedy solo race on the target tier's track — the graduation
    /// probe. Measurement only: no trainRaces increment, no ghost feed.
    function _greedyProbe(uint256 id, uint8 tierIdx, address player) internal returns (bool fin) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        QRaceEngine.RaceCfg memory cfg;
        cfg.raceEps = new uint8[](1); // eps 0 = pure best-action
        unchecked { cfg.seed = pets[id].seedBase + pets[id].trainRaces * 977; }
        cfg.tierTag = tierIdx;
        (, fin,) = engine.runRace(player, ids, tiers[tierIdx].trackId, cfg);
    }

    /// Graduation is FINAL for NN brains (2026-10-02, design-vs-implementation
    /// audit #5; training-levers.md: post-graduation training is "hard-blocked,
    /// never player-exposed"): continued training past convergence measurably
    /// DESTROYS an NN brain (OPT E, research/neural-brain-v1.md), and
    /// WorldCampaign.budFromPet copies the pet's CURRENT brain, so a retrained
    /// Genesis starter would poison every later W1 root. The flag only ever
    /// gated NN kinds, so this is now a no-op for tabular pets.
    function resumeTraining(uint256 id) external {
        _own(id);
        if (engine.brainKind(id) != 0 && graduated[id]) revert PetGraduated();
        delete graduated[id];
    }

    /// One hands-off training race. Unlimited — practice is never paywalled.
    function train(uint256 id, uint8 tierIdx) external {
        address player = _own(id); _notCommitted(id);
        if (_isRetired(id)) revert PetRetired();   // frozen brain — see trainBatch
        if (engine.brainKind(id) != 0 && graduated[id]) revert PetGraduated();
        if (tierIdx >= tierCount) revert BadTier();
        if (!_tierUnlocked(id, tierIdx)) revert TierLocked();
        _trainOnce(id, tierIdx, player);
    }

    // `player` is the resolved OWNER (from _own): training has no fee/reward, but
    // the engine's last-race attribution (lastRace[player]) must read the owner,
    // not a burner, so the owner's client sees the replay.
    function _trainOnce(uint256 id, uint8 tierIdx, address player) internal returns (uint8 rank, bool finished, uint16 steps) {
        Pet storage p = pets[id];
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;   // engine brain is keyed by tokenId — training writes this pet's Q-table
        QRaceEngine.RaceCfg memory cfg;
        cfg.training = true;
        cfg.epsPct = _trainEpsPct(p);
        cfg.decay = true;
        cfg.raceEps = new uint8[](0);
        unchecked { cfg.seed = p.seedBase + p.trainRaces * 137; }
        cfg.alphaPpm = engine.brainKind(id) == 0 ? TABULAR_ALPHA_PPM : NN_ALPHA_PPM;
        cfg.tierTag = tierIdx;
        (rank, finished, steps) = engine.runRace(player, ids, tiers[tierIdx].trackId, cfg);
        p.trainRaces++;
        _trainGhost(tiers[tierIdx].trackId, tierIdx);
    }

    /// The Ghost learns from every training race anyone runs.
    /// The evolving-boss pack. When set, every community training race feeds a
    /// pack member (round-robin) instead of the single legacy ghost, and
    /// challenges fight the pack's current CHAMPION. Molting (cull worst,
    /// breed from the two best, probation-test the child) is permissionless in
    /// GhostPack once its cadence is reached.
    GhostPack public ghostPack;
    function setGhostPack(GhostPack gp) external onlyOwner { ghostPack = gp; }

    /// The brain a challenger actually fights: pack champion when the pack is
    /// live, else the legacy single ghost.
    function ghostOpponent() public view returns (uint256) {
        return address(ghostPack) == address(0) ? GHOST_ID : ghostPack.championId();
    }

    function _trainGhost(uint256 trackId, uint8 tierIdx) internal {
        if (address(ghostPack) != address(0)) {
            ghostPack.absorb(trackId, tierIdx);
            ghostRaces++;
            return;
        }
        uint256[] memory gids = new uint256[](1);
        gids[0] = GHOST_ID;
        QRaceEngine.RaceCfg memory gcfg;
        gcfg.training = true;
        gcfg.epsPct = ghostRaces > 200 ? 20 : 60;
        gcfg.decay = true;
        gcfg.raceEps = new uint8[](0);
        unchecked { gcfg.seed = uint32(0x60570000) + ghostRaces * 137; }
        gcfg.alphaPpm = 100_000;
        gcfg.tierTag = tierIdx;
        engine.runRace(address(uint160(GHOST_ID)), gids, trackId, gcfg);
        ghostRaces++;
    }

    // ---- THE GHOST -------------------------------------------------------
    /// Ghost challenges are TWO transactions (commit, then settle) because the
    /// engine is deterministic given a seed and every brain is public state: a
    /// single-tx challenge seeded from mix() could be simulated off-chain and
    /// submitted only on winning seeds. That turns the first-win-of-day payout
    /// into a guaranteed daily faucet (stake * 180% on demand) and the decay
    /// multiplier never bites, because losing tries are simply never sent.
    /// Committing burns the stake and fixes a FUTURE block whose hash seeds the
    /// race — the outcome is unknowable while the stake goes at risk. Same
    /// scheme Wagers already uses for PvP.
    struct GhostCommit {
        uint256 stake;
        uint256 opponentId;   // champion snapshotted at commit — a mid-flight molt must not swap the matchup
        uint64 targetBlock;   // blockhash(targetBlock) seeds the race
        uint16 multPct;       // payout rate locked at commit: the burn IS the try
        uint8 tierIdx;
        bool pending;
        // The PLAYER's brain, snapshotted at commit: the explicit tokenId the
        // player committed with. Settle races THIS id, never anything resolved
        // at settle time, so what raced is what was committed — a multi-pet
        // wallet cannot swap in a different owned brain once the seed is known.
        uint256 playerId;
    }
    uint256 public constant GHOST_SETTLE_DELAY = 4;   // blocks between commit and seed
    mapping(address => GhostCommit) public ghostCommits;

    /// Commit phase. Burns the stake, fixes the seed block, does NOT race.
    /// One commit at a time per player wallet: settleGhost is permissionless,
    /// so a pending commit can always be cleared by anyone. The committed PET
    /// is frozen (see _notCommitted) but the wallet's OTHER pets play freely.
    // The ghost wager is keyed entirely to the resolved OWNER (`player`), never
    // the tx submitter: a burner may COMMIT, but the commit slot, the decay-tries
    // counter, the burned stake, and (at settle) the payout all belong to the
    // owner. settleGhost(owner) is then the reveal — so a session key can start a
    // wager but the economics land only on the owner. (challengeGhost is not in
    // the spec's headline session list, but _own() now admits sessions for ALL
    // guarded entrypoints, so it must be owner-routed for value safety like the
    // rest.)
    function challengeGhost(uint256 id, uint8 tierIdx, uint256 stake) external {
        address player = _own(id);
        if (tierIdx >= tierCount) revert BadTier();
        if (!_tierUnlocked(id, tierIdx)) revert TierLocked();
        if (stake == 0 || stake > MAX_STAKE) revert BadStake();
        if (ghostCommits[player].pending) revert GhostPending();
        uint16 multPct = ghostMultPct(player);
        ghostTriesToday[today()][player]++;
        // Retired pets keep ghost access as a FUN exhibition (race your stud vs
        // the champion) but are economically INERT: no stake at risk and no
        // payout at settle. A wager needs a payout path — with none, we don't
        // let them stake (same principle as the blocked wagered daily).
        if (!_isRetired(id)) token.burn(player, stake);   // owner's stake, at risk every attempt
        uint64 target = uint64(block.number + GHOST_SETTLE_DELAY);
        ghostCommits[player] = GhostCommit({
            stake: stake,
            opponentId: ghostOpponent(),   // the pack champion once the pack is live
            targetBlock: target,
            multPct: multPct,
            tierIdx: tierIdx,
            pending: true,
            playerId: id   // _own just proved this is the owner's real pet
        });
        brainCommitted[id] = true;   // freeze THIS brain until settle
        emit GhostCommitted(player, tierIdx, stake, multPct, target);
    }

    /// Reveal phase. Permissionless so a player who sees a losing seed cannot
    /// stall the result away. If the seed block has aged out of the EVM's
    /// 256-block blockhash window (blockhash() returns 0 — a constant, farmable
    /// seed), re-arm to a fresh future block instead of racing on zero or
    /// bricking the commit.
    function settleGhost(address player) external returns (bool settled, bool won) {
        GhostCommit storage c = ghostCommits[player];
        if (!c.pending) revert NoGhostCommit();
        if (block.number <= c.targetBlock) revert SeedNotReady();
        bytes32 bh = blockhash(c.targetBlock);
        if (bh == bytes32(0)) {
            c.targetBlock = uint64(block.number + GHOST_SETTLE_DELAY);
            emit GhostRearmed(player, c.targetBlock);
            return (false, false);
        }

        // Race the tokenId SNAPSHOTTED AT COMMIT — the raced brain was fixed at
        // the commitment moment, and brainCommitted[] froze its Q-table (from
        // ANY wallet, so even a mid-flight transfer cannot mutate it) until now.
        uint256 pid = c.playerId;
        uint256[] memory ids = new uint256[](2);
        ids[0] = pid;
        ids[1] = c.opponentId;
        uint8[] memory eps = new uint8[](2);
        eps[0] = _epsWithConditions(pid, false, false);
        eps[1] = 3 + weatherPct();

        QRaceEngine.RaceCfg memory cfg;
        cfg.training = false;
        cfg.raceEps = eps;
        // keccak, not mix(): mix() folds in same-block values the tx sender can
        // grind. Here every input was fixed at commit except bh; the player
        // address decorrelates two settles sharing a target block.
        cfg.seed = uint32(uint256(keccak256(abi.encodePacked(bh, player))));
        cfg.tierTag = c.tierIdx;
        cfg.duelGame = 1; // D17 Lane Blotto
        // A retired pet's brain is FROZEN: training==false already pins its
        // movement Q-table; bit 0 (the subject, ids[0]==pid) freezes the duel
        // (Blotto) brain too, so a venue run never mutates the stud product.
        if (_isRetired(pid)) cfg.noLearnMask = 1;
        (uint8 rank,,) = engine.runRace(player, ids, tiers[c.tierIdx].trackId, cfg);
        settled = true;
        won = rank == 0;

        uint32 d = today();
        uint256 stake = c.stake;
        uint16 multPct = c.multPct;
        uint8 tierIdx = c.tierIdx;
        delete brainCommitted[pid];   // the commit resolved — thaw the brain
        delete ghostCommits[player];

        if (won) {
            ghostWins[player]++;
            // Retired pets earn ZERO. Do NOT mint and do NOT consume the
            // wallet's once-a-day payout slot: a real (non-retired) pet in the
            // same wallet must still be able to collect it later.
            if (!_isRetired(pid) && !ghostPaidToday[d][player]) {
                ghostPaidToday[d][player] = true;
                token.mint(player, stake * multPct / 100);
            }
        } else ghostLosses[player]++;
        emit GhostChallenge(player, tierIdx, stake, multPct, won, ghostPaidToday[d][player], pid);
    }

    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }
    /// The race outcome is deterministic in (seed, both brains). Once the seed
    /// block is mined its hash is public, so if the player could still mutate
    /// the COMMITTED Q-table before settlement they could re-simulate after
    /// every perturbation (train/clearHead), and settle only when the known
    /// seed wins — restoring exactly the exploit the commit removed. So THAT
    /// pet's brain is frozen while its ghost commit is pending — keyed by
    /// tokenId, so it holds across transfers, while the wallet's other pets
    /// play freely. Settlement is permissionless and at most
    /// GHOST_SETTLE_DELAY+1 blocks away, so the freeze is momentary.
    mapping(uint256 => bool) public brainCommitted;
    function _notCommitted(uint256 id) internal view {
        if (brainCommitted[id]) revert GhostPending();
    }

    Bytes public token;
    function setToken(Bytes t) external onlyOwner { token = t; }

    DailyMaze public daily;
    function setDaily(DailyMaze d_) external onlyOwner { daily = d_; }
    // dailyTrackOf stays for the UI; the other DailyMaze passthroughs
    // (rollDailyMaze/lastDailyAlias/MAX_*) were dropped for EIP-170 headroom —
    // call them on `daily` directly (its whole surface is public).
    function dailyTrackOf(uint32 d) external view returns (uint256) { return daily.dailyTrackOf(d); }

    /// Optional wager on the daily, ON TOP of the flat reward. Stake is burned;
    /// finishing pays it back at the same decaying rate the Ghost uses, so the
    /// static earning and the gamble are independent choices.
    mapping(uint32 => mapping(address => uint16)) public dailyTriesToday;
    function dailyMultPct(address who) public view returns (uint16) {
        return _decayMult(dailyTriesToday[today()][who]);
    }

    function runDailyWagered(uint256 id, uint256 stake) external returns (bool finished, uint16 steps) {
        address player = _own(id);
        // Retired pets are barred from the WAGERED daily outright: a wager needs
        // a payout path and retirees earn nothing, so we don't let them stake
        // (the FREE runDaily stays open as their exhibition run).
        if (_isRetired(id)) revert PetRetired();
        if (stake == 0 || stake > MAX_STAKE) revert BadStake();
        uint32 d = today();
        uint16 multPct = dailyMultPct(player);       // owner's decay tries
        dailyTriesToday[d][player]++;
        token.burn(player, stake);                   // owner's stake
        (finished, steps) = _runDaily(id, player);
        if (finished) token.mint(player, stake * multPct / 100);   // owner collects
    }

    function runDaily(uint256 id) external returns (bool finished, uint16 steps) {
        address player = _own(id);
        return _runDaily(id, player);
    }
    // `player` is the resolved OWNER; every identity/limit/reward keys off it,
    // not msg.sender. The RACE SEED, by contrast, is deliberately OWNER-FREE: a
    // pure function of (day, the day's maze id) — see previewDailySeed — so ONE
    // shared daily seed feeds EVERY player's race. Same maze, same dice for all;
    // the only differentiator is each pet's trained brain (plus mood/item
    // inputs, and the engine's own tokenId-keyed exploration). Because the seed
    // omits blockhash/timestamp, retrying the same day reproduces the identical
    // race — the outcome is decided by the brain, not by an independent random
    // roll each attempt (the ~10% finish rate the folded-in mix() used to give).
    function _runDaily(uint256 id, address player) internal returns (bool finished, uint16 steps) {
        uint32 d = today();
        uint256 trackId = daily.rollDailyMaze();

        uint256[] memory ids = new uint256[](2);
        ids[0] = id;
        ids[1] = ghostOpponent();   // the pack champion once the pack is live
        uint8[] memory eps = new uint8[](2);
        eps[0] = _epsWithConditions(id, false, false);
        eps[1] = 3 + weatherPct();

        QRaceEngine.RaceCfg memory cfg;
        cfg.training = false;
        cfg.raceEps = eps;
        cfg.seed = previewDailySeed(d, trackId);   // shared, owner-free, block-stable
        cfg.tierTag = 200; // daily marker for the UI
        cfg.duelGame = 1; // D17 Lane Blotto
        bool ret = _isRetired(id);
        if (ret) cfg.noLearnMask = 1;   // freeze the retiree's duel brain (movement Q already frozen by training==false)
        (uint8 rank, bool fin, uint16 st) = engine.runRace(player, ids, trackId, cfg);
        finished = fin; steps = st;
        // Real, non-training race PocketGP ran for the player -> feed the
        // finish-reliability window (training explores on purpose and never
        // counts). See healthOfToken() and the wager gate.
        _recordFinish(id, fin);
        // Attempt as often as you like; the reward lands once a day, on the
        // first finish. Beating the Ghost on it pays double. Retired pets earn
        // ZERO and do NOT consume the OWNER's once-a-day slot (a real pet in
        // the same wallet must still be able to claim it).
        if (fin && !ret && !dailyClaimed[d][player]) {
            dailyClaimed[d][player] = true;
            token.mint(player, rank == 0 ? DAILY_REWARD * 2 : DAILY_REWARD);
        }
        emit DailyRun(player, d, fin, rank, st, id);
    }

    /// The ONE shared daily race seed for `day`, given that day's maze id.
    /// keccak of (day, maze id) ONLY — no owner, no msg.sender, no
    /// blockhash/timestamp: every player on a given day races the exact same
    /// dice, and re-running the same day reproduces the identical race. The maze
    /// id (DailyMaze stores one track per day, stable once rolled) rotates the
    /// seed day to day. Pure + public so the UI can reproduce the seed off-chain.
    /// NB: this is NOT the grind-resistant per-race mix() — the daily seed is
    /// public and fixed on purpose; the pet's trained brain is the differentiator.
    function previewDailySeed(uint32 day, uint256 trackId) public pure returns (uint32) {
        return uint32(uint256(keccak256(abi.encode(day, trackId))));
    }

    /// Roughly 1 brain in 5 converges to a confident WRONG policy (a stable
    /// loop) that more training cannot escape — measured, see README. Rather
    /// than leave a player with a permanently broken pet, this wipes the
    /// Q-table and restarts the exploration schedule. Free: the player already
    /// paid for the training that failed.
    function clearHead(uint256 id) external {
        _own(id); _notCommitted(id);
        // NEVER wipe a retired stud's brain. A stud is a purchasable PRODUCT and
        // its brain IS the bloodline (breedBrains inherits the Q-table): wiping
        // it would rug buyers who valued the lineage on that brain. Same brain-
        // freeze invariant as the ghost commit-reveal, extended permanently.
        if (_isRetired(id)) revert PetRetired();
        Pet storage p = pets[id];
        engine.resetBrain(id);
        p.trainRaces = 0;
        // A fresh start also wipes the finish record: the reliability badge
        // described the OLD brain, which no longer exists.
        recentFinishBits[id] = 0;
        recentCount[id] = 0;
        // The cooled schedule exists to protect an INHERITED brain; after a
        // wipe there is nothing left to protect, so the pet returns to the
        // fresh 90% ramp (a flat 20% on an empty Q-table would never converge).
        p.bred = false;
        unchecked { p.seedBase = mix(p.seedBase, 0x5EED); }
    }

    // ------------------------------------------------------------ racing
    function _tierUnlocked(uint256 id, uint8 tierIdx) internal view returns (bool) {
        if (tierIdx == 0) return true;
        return trophies[id][tierIdx - 1] >= WINS_TO_ADVANCE;
    }

    // unlockProgress (the "what is still missing" UI helper) moved to
    // PetLens.sol for EIP-170 headroom — it re-derives from getProgress/getTier.

    function race(uint256 id, uint8 tierIdx, uint32 seed) external { address player = _own(id); _race(id, tierIdx, seed, false, false, player); }
    function raceWithItems(uint256 id, uint8 tierIdx, uint32 seed, bool useTonic, bool useTread) external { address player = _own(id); _race(id, tierIdx, seed, useTonic, useTread, player); }
    // `player` is the resolved OWNER: entry burn, purse mint, engine attribution,
    // and the standings submission all key off it, never the burner's address.
    function _race(uint256 id, uint8 tierIdx, uint32 seed, bool useTonic, bool useTread, address player) internal {
        if (tierIdx >= tierCount) revert BadTier();
        // Retire-to-breed (stage 3): a parent leaves the LEAGUE on first breed.
        // Wagers/Tournament are gated by healthOfToken == HEALTHY (RETIRED != 3).
        if (_isRetired(id)) revert TierLocked();
        if (!_tierUnlocked(id, tierIdx)) revert TierLocked();
        Tier storage t = tiers[tierIdx];
        Pet storage p = pets[id];
        if (t.entry > 0) token.burn(player, uint256(t.entry));   // owner pays entry

        uint256[] memory ids = new uint256[](4);
        ids[0] = id;   // this pet's tokenId-keyed brain races
        ids[1] = t.rivalIds[0]; ids[2] = t.rivalIds[1]; ids[3] = t.rivalIds[2];
        uint8 w = weatherPct();
        uint8[] memory eps = new uint8[](4);
        eps[0] = _epsWithConditions(id, useTonic, useTread);
        eps[1] = t.rivalEpsPct + w; eps[2] = t.rivalEpsPct + w; eps[3] = t.rivalEpsPct + w;

        QRaceEngine.RaceCfg memory cfg;
        cfg.training = false;
        cfg.raceEps = eps;
        cfg.seed = mix(seed, uint32(p.races) | 0x8000_0000);
        cfg.tierTag = tierIdx;
        cfg.contentionMode = t.contentionMode; // D14
        cfg.duelGame = 1; // D17 Lane Blotto: every game duel is Blotto, first to 3 lanes
        (uint8 rank, bool finished, uint16 steps) = engine.runRace(player, ids, t.trackId, cfg);

        // Real, non-training race PocketGP ran for the player -> feed the
        // finish-reliability window (training never counts). See healthOfToken().
        _recordFinish(id, finished);

        // A circuit pays for WINNING it, once. Placing 2nd pays nothing — and
        // critically, a loss must not CONSUME the payout: paying out on any
        // finish meant a player whose first race came 3rd collected 5 BYTES and
        // could never earn the 25 for actually winning.
        uint8 mask = uint8(1) << tierIdx;
        if (rank == 0 && pursePaid[id] & mask == 0) {
            pursePaid[id] |= mask;
            token.mint(player, uint256(t.purse[0]));   // purse to the owner, never the burner
        }
        p.races++;
        if (rank == 0) {
            p.wins++;
            p.streak++;
            trophies[id][tierIdx]++;
        } else {
            p.streak = 0;
        }
        if (finished && (bestSteps[id][tierIdx] == 0 || steps < bestSteps[id][tierIdx])) {
            bestSteps[id][tierIdx] = steps;
        }
        // Standings leaderboard is owner-addressed: a burner's result is the
        // owner's result, so it lands under the owner on the board.
        if (finished && address(standings) != address(0)) standings.submit(tierIdx, player, steps, id);
    }

    function mix(uint32 a, uint32 b) internal view returns (uint32 x) {
        unchecked {
            x = a ^ b ^ uint32(uint256(blockhash(block.number - 1))) ^ uint32(block.timestamp);
            x ^= x >> 16; x *= 0x7feb352d; x ^= x >> 15; x *= 0x846ca68b; x ^= x >> 16;
        }
    }

    /// Best-time boards live in their own contract for EIP-170 headroom.
    Standings public standings;
    function setStandings(Standings s_) external onlyOwner { standings = s_; }

    mapping(address => uint32) public ghostWins;
    mapping(address => uint32) public ghostLosses;

    // ------------------------------------------------------------ views
    /// tokenId-native raw pet record. Rides with the token, so a buyer reads
    /// the pet they now own directly by id. Derived fields (mood/eps/
    /// satiation) are served by PetLens.getPetCard — the rich card was moved
    /// OUT of here (with the whole address-keyed view layer) for EIP-170
    /// headroom. Returning the struct keeps PocketGP small (a flat 16-tuple
    /// both blows the via_ir stack and the code-size limit).
    function getPetByToken(uint256 id) external view returns (Pet memory) {
        return pets[id];
    }

    // NOTE: ownerOfToken / raceEpsOfToken / scoutableToken / getPetCard /
    // unlockProgress live in PetLens.sol (EIP-170 headroom — each is a pure
    // re-derivation from getPetByToken + the scoutingOptOut mapping + petNFT).
    // Wagers/Tournament/Workshop and the UI read them there.

    // ---- SCOUTING CONSENT ------------------------------------------------
    // Car fielding (Wagers/Tournament) lets a scout race someone else's brain
    // for a revenue split. Fielding a brain in a NON-training race never writes
    // its Q-table, so it cannot be damaged — but an owner may still want to
    // opt out of being scouted. We store the INVERSE so the default (a fresh
    // pet, never having called setScoutable) is scoutable with no action.
    mapping(uint256 => bool) public scoutingOptOut;
    /// Opt one of the caller's pets in/out of being scouted (keyed by tokenId).
    function setScoutable(uint256 id, bool allowed) external { _own(id); scoutingOptOut[id] = !allowed; }

    /// exposed for Wagers, so a PvP match races the same track as the tier
    function tierTrack(uint8 tierIdx) external view returns (uint256) { return tiers[tierIdx].trackId; }

    /// The dedicated 2-car duel track for PvP wagers. The tier tracks are 4-car
    /// (single/quad start); a head-to-head wager wants a purpose-built 2-start
    /// twin track (TWINFORK — 65.9% faster-brain wins vs 59.7% on the shipped
    /// TWINSTART, research/track-authoring-rules.md). Unset (max) => Wagers
    /// falls back to the tier track, so nothing changes until the deploy wires
    /// it. Track id 0 is a valid track, hence the max sentinel rather than 0.
    uint256 private _duelTrack = type(uint256).max;
    function duelTrack() external view returns (uint256) { return _duelTrack; }
    function setDuelTrack(uint256 id) external onlyOwner { _duelTrack = id; }

    function getProgress(uint256 id) external view returns (uint16[8] memory tro, uint16[8] memory best) {
        return (trophies[id], bestSteps[id]);
    }

    function getTier(uint8 idx)
        external view
        returns (uint256 trackId, uint32 entry, uint32[4] memory purse, uint8 rivalEpsPct, uint256[3] memory rivalIds)
    {
        Tier storage t = tiers[idx];
        return (t.trackId, t.entry, t.purse, t.rivalEpsPct, t.rivalIds);
    }
}
