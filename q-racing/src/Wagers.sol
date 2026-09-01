// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {Bytes} from "./Bytes.sol";
import {IPetLens} from "./PetLens.sol";

interface IGame {
    function weatherPct() external view returns (uint8);
    function tierTrack(uint8 tierIdx) external view returns (uint256);
    /// Dedicated 2-car duel track for PvP wagers (type(uint256).max = unset).
    function duelTrack() external view returns (uint256);
    /// Finish-reliability grade of a specific token: 3 == HEALTHY (a RETIRED
    /// token grades != HEALTHY, so this gate also keeps retirees out of wagers).
    function healthOfToken(uint256 id) external view returns (uint8);
    // NOTE: raceEpsOfToken / scoutableToken / ownerOfToken live in PetLens
    // (PocketGP EIP-170 headroom) — read via the `lens` below. The address-
    // keyed game surface (activePetOf & co) is GONE: everything is token-keyed.
}

/// @title Wagers — head-to-head PvP matches and spectator betting on them.
/// @notice Two things that must be true for betting to be honest:
///
///  1. **The result cannot be known when money goes in.** A race here is not run
///     on the transaction that creates it. Accepting a challenge fixes a future
///     `settleBlock`; the race seed is `blockhash(settleBlock)`, which nobody —
///     including the players — can know while bets are open. If settlement is
///     so late the hash ages out of the EVM's 256-block window, the match
///     re-arms to a new future block. Contrast the base game's free flows,
///     which seed from `blockhash(block.number-1)` and `block.timestamp`: fine
///     when no counterparty money rides on the outcome. PocketGP's staked
///     Ghost challenge uses this same commit-then-reveal scheme (see
///     `challengeGhost`/`settleGhost`).
///
///  2. **Nobody has discretion over the outcome.** `settle()` is permissionless
///     and reads the result out of the engine; there is no privileged reporter
///     who could stall or lie. Weather is derived from the day index, so it is
///     public before bets open rather than a hidden roll.
///
///  Payouts are parimutuel and pull-based: winners claim their own share, so no
///  loop ever walks the bettor list.
contract Wagers {
    uint256 public constant SETTLE_DELAY = 4;        // blocks between accept and race
    uint256 public constant RAKE_BPS = 300;          // 3%, burned — a BYTES sink
    uint256 public constant MIN_BET = 1;
    /// Fielded-duel split: the winning side's prize goes 70% to the FIELDER (who
    /// chose the car and posted the stake) and 30% to the car's OWNER.
    /// WHY 70/30: scouting a great car must out-earn self-fielding a mediocre
    /// one — the person who did the work of finding the brain and put capital at
    /// risk takes the majority — while a strong car's owner still earns
    /// passively, which is the incentive to stay scoutable and breed better
    /// brains. When the fielder owns the car it collapses to a single payment.
    uint256 public constant OWNER_SHARE_BPS = 3000;  // 30% to the owner

    enum Status { Open, Locked, Settled, Void }

    struct Match {
        address a;            // the FIELDER of side A (pays stake, collects the fielder cut)
        address b;            // the FIELDER of side B
        uint256 stake;        // each side posts this
        uint8 tierIdx;
        uint256 trackId;
        uint64 settleBlock;
        Status status;
        uint8 winnerIdx;      // 0 = a, 1 = b
        // STAGE 2 — bait-and-switch fix. carA/carB are the pet tokenIds
        // SNAPSHOTTED when each side committed (open for A, accept for B), NOT
        // resolved from activePetOf at settle. THE HOLE this closes: a multi-pet
        // wallet could accept a duel with its healthy champion showing, let
        // spectators bet, then setActivePet to a weaker/different brain before
        // settlement — a bait-and-switch on everyone who staked. The tokenId is
        // now frozen at the commitment moment, so what raced is what was shown.
        uint256 carA;         // tokenId raced for side A, snapshotted at OPEN
        uint256 carB;         // tokenId raced for side B, snapshotted at ACCEPT
    }

    struct Pool {
        uint256 onA;
        uint256 onB;
        bool raked;
    }

    QRaceEngine public immutable engine;
    Bytes public immutable token;
    IGame public immutable game;
    /// tokenId-native reads split out of PocketGP for EIP-170 headroom (stage 3).
    IPetLens public immutable lens;

    Match[] public matches;
    mapping(uint256 => Pool) public pools;
    mapping(uint256 => mapping(address => uint256)) public betOnA;
    mapping(uint256 => mapping(address => uint256)) public betOnB;
    mapping(uint256 => mapping(address => bool)) public claimed;

    event Opened(uint256 indexed id, address indexed a, uint256 stake, uint8 tier);
    event Accepted(uint256 indexed id, address indexed b, uint64 settleBlock);
    event Bet(uint256 indexed id, address indexed who, bool onA, uint256 amount);
    event Settled(uint256 indexed id, uint8 winnerIdx, uint16 stepsA, uint16 stepsB);
    event Voided(uint256 indexed id);
    event Rearmed(uint256 indexed id, uint64 settleBlock);

    /// Schedulers (the Tournament) may create matches nobody staked on, so a
    /// pre-planned race can still be bet on by spectators.
    mapping(address => bool) public schedulers;
    address public owner;
    function setScheduler(address s_, bool ok) external { require(msg.sender == owner, "owner"); schedulers[s_] = ok; }

    error BadState();
    error TooEarly();
    error TooLate();
    error NotAParty();
    /// Fielded car has not proven it reliably FINISHES (health badge != HEALTHY).
    error NotRaceReady();

    constructor(QRaceEngine e, Bytes t, IGame g, IPetLens l) { engine = e; token = t; game = g; lens = l; owner = msg.sender; }

    /// Create a bettable match between two racers with NO racer stake — used by
    /// the Tournament so a scheduled bracket match is a spectator market like
    /// any other. Same future-blockhash seeding, so the bracket cannot be
    /// steered by whoever triggers it either.
    /// STAGE 2: schedulers pass the CAR TOKENS directly (the Tournament already
    /// snapshotted each entrant's tokenId at registration), so a bracket match
    /// races the committed brain and inherits the same bait-and-switch immunity
    /// as a PvP duel. `a`/`b` are set to the tokens' CURRENT owners purely so
    /// winnerOf keeps returning a plausible address for back-compat; the
    /// authoritative result is winnerTokenOf.
    function openExternal(uint256 carTokenA, uint256 carTokenB, uint256 trackId) external returns (uint256 id) {
        require(schedulers[msg.sender], "not scheduler");
        id = matches.length;
        address ownerA = lens.ownerOfToken(carTokenA);
        address ownerB = lens.ownerOfToken(carTokenB);
        matches.push(Match({
            a: ownerA, b: ownerB, stake: 0, tierIdx: 0, trackId: trackId,
            settleBlock: uint64(block.number + SETTLE_DELAY),
            status: Status.Locked, winnerIdx: 0,
            carA: carTokenA, carB: carTokenB
        }));
        emit Accepted(id, ownerB, uint64(block.number + SETTLE_DELAY));
    }

    /// Winning FIELDER of a settled match (back-compat; for external matches
    /// this is the winning token's owner at schedule time).
    function winnerOf(uint256 id) external view returns (address who, bool settled) {
        Match storage m = matches[id];
        settled = m.status == Status.Settled;
        who = m.winnerIdx == 0 ? m.a : m.b;
    }

    /// Winning CAR TOKEN of a settled match — the authoritative result the
    /// Tournament maps back to its (fielder, car) entry.
    function winnerTokenOf(uint256 id) external view returns (uint256 token, bool settled) {
        Match storage m = matches[id];
        settled = m.status == Status.Settled;
        token = m.winnerIdx == 0 ? m.carA : m.carB;
    }

    function count() external view returns (uint256) { return matches.length; }

    // ------------------------------------------------------------ PvP
    // The address-wrapper layer (openChallenge / openChallengeFor(address) /
    // accept / acceptFor(address)) was DELETED with the activePet register:
    // gameplay is token-keyed, the client picks which owned pet it fields.
    // Your stake is escrowed (burned here, re-minted on payout) until someone
    // accepts or you cancel.

    /// Post a challenge FIELDING a specific pet TOKEN — the race runs that
    /// brain while YOU pay the stake and collect the fielder cut. Fielding a
    /// token you do not own requires the owner's consent (`scoutableToken`). A
    /// non-training race never writes a Q-table, so fielding cannot damage the
    /// scouted brain. The tokenId is SNAPSHOTTED into the match here, so nothing
    /// about the raced brain can change between now and settlement.
    function openChallengeFor(uint8 tierIdx, uint256 stake, uint256 carToken) external returns (uint256 id) {
        require(stake > 0, "stake");
        // Only a HEALTHY car may be wagered. Skill is bimodal (a dud loses
        // 100-0), so the badge protects the fielder's staked BYTES and the car
        // owner's reputation. Also rejects a non-pet token (id 0 -> UNRATED).
        if (game.healthOfToken(carToken) != 3) revert NotRaceReady();
        // consent: fielding someone else's brain needs their opt-in.
        if (lens.ownerOfToken(carToken) != msg.sender) require(lens.scoutableToken(carToken), "not scoutable");
        token.burn(msg.sender, stake);
        id = matches.length;
        // 2-car PvP wager: race the dedicated duel track (TWINFORK) when the
        // game has one configured, else fall back to the tier track.
        uint256 dt = game.duelTrack();
        matches.push(Match({
            a: msg.sender, b: address(0), stake: stake, tierIdx: tierIdx,
            trackId: dt == type(uint256).max ? game.tierTrack(tierIdx) : dt, settleBlock: 0,
            status: Status.Open, winnerIdx: 0,
            carA: carToken, carB: 0
        }));
        emit Opened(id, msg.sender, stake, tierIdx);
    }

    function cancel(uint256 id) external {
        Match storage m = matches[id];
        if (m.status != Status.Open) revert BadState();
        if (msg.sender != m.a) revert NotAParty();
        m.status = Status.Void;
        token.mint(m.a, m.stake);
        emit Voided(id);
    }

    /// Accept a challenge FIELDING a specific pet TOKEN. This does NOT race —
    /// it fixes the block whose hash will seed the race, so the outcome is
    /// unknowable while bets are open. You pay the stake and
    /// collect the fielder cut; the race runs that token's brain. Fielding a
    /// token you do not own needs the owner's consent. The tokenId is
    /// SNAPSHOTTED into the match, so it cannot be swapped before settlement.
    function acceptFor(uint256 id, uint256 carToken) external {
        Match storage m = matches[id];
        if (m.status != Status.Open) revert BadState();
        require(msg.sender != m.a, "self");
        // Same HEALTHY gate as openChallengeFor (rejects id 0 -> UNRATED too).
        if (game.healthOfToken(carToken) != 3) revert NotRaceReady();
        if (lens.ownerOfToken(carToken) != msg.sender) require(lens.scoutableToken(carToken), "not scoutable");
        token.burn(msg.sender, m.stake);
        m.b = msg.sender;
        m.carB = carToken;
        m.settleBlock = uint64(block.number + SETTLE_DELAY);
        m.status = Status.Locked;
        emit Accepted(id, msg.sender, m.settleBlock);
    }

    // ------------------------------------------------------ spectator bets
    /// Back either racer. Closes automatically at `settleBlock` — the same block
    /// that supplies the seed, so no bet can be placed once the result exists.
    function bet(uint256 id, bool onA, uint256 amount) external {
        Match storage m = matches[id];
        if (m.status != Status.Locked) revert BadState();
        if (block.number >= m.settleBlock) revert TooLate();
        require(amount >= MIN_BET, "min");
        token.burn(msg.sender, amount);
        if (onA) { betOnA[id][msg.sender] += amount; pools[id].onA += amount; }
        else { betOnB[id][msg.sender] += amount; pools[id].onB += amount; }
        emit Bet(id, msg.sender, onA, amount);
    }

    // ------------------------------------------------------------ settle
    /// Permissionless. Anyone may settle once the seed block exists; the caller
    /// has no influence over the result.
    function settle(uint256 id) external {
        Match storage m = matches[id];
        if (m.status != Status.Locked) revert BadState();
        if (block.number <= m.settleBlock) revert TooEarly();

        bytes32 bh = blockhash(m.settleBlock);
        if (bh == bytes32(0)) {
            // Seed block aged out of the EVM's 256-block blockhash window.
            // Re-arm to a fresh future block rather than voiding: a void here
            // would give whichever side expects to lose (once the old hash was
            // public) a reason to hope nobody settles, and racing on the zero
            // hash would make every stale match share one farmable seed. The
            // match stays Locked, so betting reopens until the NEW settleBlock
            // — harmless, since the new seed is just as unknowable.
            m.settleBlock = uint64(block.number + SETTLE_DELAY);
            emit Rearmed(id, m.settleBlock);
            return;
        }

        // STAGE 2: the SNAPSHOTTED tokenIds race — no settle-time resolution.
        // carA/carB were fixed to specific brains at open/accept, so whatever a
        // multi-pet owner sets as their active pet after committing is
        // irrelevant here. The engine keys brains by tokenId directly.
        uint256[] memory ids = new uint256[](2);
        ids[0] = m.carA;
        ids[1] = m.carB;
        uint8 w = game.weatherPct();
        uint8[] memory eps = new uint8[](2);
        eps[0] = _cap(lens.raceEpsOfToken(m.carA) + w);
        eps[1] = _cap(lens.raceEpsOfToken(m.carB) + w);

        QRaceEngine.RaceCfg memory cfg;
        cfg.training = false;
        cfg.raceEps = eps;
        // unknowable while bets were open; the match id decorrelates two
        // matches that happen to share a settle block.
        cfg.seed = uint32(uint256(keccak256(abi.encodePacked(bh, id))));
        cfg.tierTag = 202;                 // pvp marker for the UI
        cfg.duelGame = 1;                  // D17 Lane Blotto: first to 3 lanes, draws re-throw
        // player stays m.a so existing replay lookups (keyed on the subject of
        // the race) still resolve; carIds carry the fielded brains.
        (uint8 rank,,) = engine.runRace(m.a, ids, m.trackId, cfg);

        m.winnerIdx = rank == 0 ? 0 : 1;
        m.status = Status.Settled;

        // the winning side splits its escrow (minus rake) between fielder and
        // car owner; rake is never minted = burned.
        uint256 pot = m.stake * 2;
        if (pot > 0) {
            uint256 rake = pot * RAKE_BPS / 10_000;
            address fielder  = m.winnerIdx == 0 ? m.a : m.b;
            uint256 carToken = m.winnerIdx == 0 ? m.carA : m.carB;
            // Owner-share goes to whoever owns the winning brain token AT SETTLE.
            // If the token changed hands after the wager was struck, the CURRENT
            // owner earns — the intended semantic (the brain's value follows the
            // NFT, and the person holding it at payout is the one rewarded).
            address carOwner = lens.ownerOfToken(carToken);
            _payoutSplit(fielder, carOwner, pot - rake);
        }

        emit Settled(id, m.winnerIdx, 0, 0);
    }

    /// Parimutuel: the losing side's pool, minus rake, is split pro-rata among
    /// the winning side. Pull-based — one claimant per call, no loops.
    function claim(uint256 id) external returns (uint256 payout) {
        Match storage m = matches[id];
        require(m.status == Status.Settled || m.status == Status.Void, "unsettled");
        require(!claimed[id][msg.sender], "claimed");
        claimed[id][msg.sender] = true;

        uint256 mine = betOnA[id][msg.sender] + betOnB[id][msg.sender];
        if (m.status == Status.Void) {              // refund stake, no rake
            require(mine > 0, "nothing");
            token.mint(msg.sender, mine);
            return mine;
        }

        Pool storage p = pools[id];
        bool wonA = m.winnerIdx == 0;
        uint256 mineWinning = wonA ? betOnA[id][msg.sender] : betOnB[id][msg.sender];
        require(mineWinning > 0, "nothing");

        uint256 winPool = wonA ? p.onA : p.onB;
        uint256 losePool = wonA ? p.onB : p.onA;
        uint256 rake = losePool * RAKE_BPS / 10_000;
        // stake back, plus a pro-rata slice of what the other side lost.
        // integer division rounds DOWN, so the contract can never owe more than
        // it holds — dust stays unminted rather than becoming a shortfall.
        payout = mineWinning + ((losePool - rake) * mineWinning) / winPool;
        token.mint(msg.sender, payout);
    }

    function _cap(uint256 v) internal pure returns (uint8) { return uint8(v > 25 ? 25 : v); }

    /// Split a prize between the fielder (70%) and the car owner (30%).
    /// One mint when they are the same address, so self-fielding (or fielding a
    /// car you own) pays in full with no redundant second mint.
    function _payoutSplit(address fielder, address carOwner, uint256 amount) internal {
        if (fielder == carOwner) { token.mint(fielder, amount); return; }
        uint256 ownerCut = amount * OWNER_SHARE_BPS / 10_000;
        if (ownerCut > 0) token.mint(carOwner, ownerCut);
        token.mint(fielder, amount - ownerCut);   // remainder incl. rounding dust
    }

    function getMatch(uint256 id)
        external view
        returns (address a, address b, uint256 stake, uint8 tierIdx, uint64 settleBlock,
                 Status status, uint8 winnerIdx, uint256 poolA, uint256 poolB)
    {
        Match storage m = matches[id];
        return (m.a, m.b, m.stake, m.tierIdx, m.settleBlock, m.status, m.winnerIdx,
                pools[id].onA, pools[id].onB);
    }
}
