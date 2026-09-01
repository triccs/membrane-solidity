// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Bytes} from "./Bytes.sol";
import {IPetLens} from "./PetLens.sol";

interface IWagers {
    /// STAGE 2: schedule a bracket match on two specific brain TOKENS.
    function openExternal(uint256 carTokenA, uint256 carTokenB, uint256 trackId) external returns (uint256 id);
    /// The winning CAR TOKEN — the authoritative bracket result.
    function winnerTokenOf(uint256 id) external view returns (uint256 token, bool settled);
}
interface ITierSource {
    function tierTrack(uint8 tierIdx) external view returns (uint256);
    /// 3 == HEALTHY. A RETIRED token grades != HEALTHY, so this gate also keeps
    /// retirees out of the bracket (stage 3).
    function healthOfToken(uint256 id) external view returns (uint8);
    // NOTE: scoutableToken / ownerOfToken live in PetLens (PocketGP EIP-170
    // headroom) — read via the `lens` below. The address-keyed game surface
    // (activePetOf & co) is GONE: entries are token-keyed only.
}

/// @title Tournament — single-elimination bracket, ported from
///        membrane-core/contracts/tournament with its defects fixed.
/// @notice The CosmWasm original does four things this port deliberately does
///         NOT copy:
///
///   1. **Its race call could never work.** It *queried* the race engine for a
///      result keyed `tournament_match_<id>`, but the engine generates ids as
///      `race_<track>_<time>` — the lookup can never hit, and no test covers it.
///      Here a match is a real scheduled race in `Wagers`, resolved on-chain.
///   2. **Odd entrants were silently eliminated.** `len/2` pairing dropped the
///      unpaired car with no bye logic, despite 2..32 entrants being allowed.
///      Here an odd racer gets a BYE and advances.
///   3. **`criteria` was dead code** — stored, never used to select anyone. It
///      is not ported.
///   4. **`TokenfactoryPassthrough` forwarded arbitrary messages** to the
///      minter. Here the prize is minted from the entry pool only.
///
///         Prizes come out of entry fees rather than thin air: entries are
///         burned, and the winner is minted the pool minus a rake that is never
///         minted at all. Net supply change is negative, so a tournament is a
///         BYTES sink rather than another faucet.
///
///         Because each match is a `Wagers` match, spectators can bet on a
///         bracket exactly like a PvP duel — the "pre-planned race" case.
contract Tournament {
    uint8 public constant MAX_ENTRANTS = 32;
    uint8 public constant MIN_ENTRANTS = 2;
    uint256 public constant RAKE_BPS = 500;   // 5% of the pool, burned
    /// Fielded-entry prize split, identical to Wagers: 70% fielder, 30% owner.
    /// Same rationale — reward scouting over passive ownership while still
    /// paying the owner of a strong brain.
    uint256 public constant OWNER_SHARE_BPS = 3000;

    enum Status { Idle, Registering, Running, Complete }

    /// An entrant is a (fielder, car) pair: `fielder` paid the fee and collects
    /// the fielder cut; `car` is the pet TOKEN whose brain actually races.
    /// STAGE 2 — bait-and-switch fix: `car` is the tokenId SNAPSHOTTED at
    /// registration (the commitment moment), NOT an address resolved to the
    /// active pet inside Wagers.settle. THE HOLE this closes: an entrant could
    /// register showing a healthy champion, then setActivePet to a different
    /// brain before the bracket raced, cheating everyone betting on the matches.
    struct Ent {
        address fielder;
        uint256 car;
    }

    struct Bracket {
        Status status;
        uint8 tierIdx;
        uint256 trackId;
        uint256 entryFee;
        uint8 round;
        uint8 aliveCount;
        uint256 pool;
        address champion;      // the winning entry's FIELDER
        uint256 championCar;   // the winning entry's CAR TOKEN (owned by champion if self-fielded)
    }

    address public owner;
    Bytes public immutable token;
    IWagers public immutable wagers;
    ITierSource public immutable game;
    /// tokenId-native reads split out of PocketGP for EIP-170 headroom (stage 3).
    IPetLens public immutable lens;

    Bracket public cur;
    uint256 public tournamentId;

    /// entrants for the current tournament, and the survivors of each round.
    /// Each is a (fielder, car) pair carried intact through every round.
    Ent[] internal entrants;
    mapping(address => bool) public registered;   // keyed on the FIELDER (msg.sender)
    Ent[] internal alive;      // survivors, rebuilt each round
    Ent[] internal nextAlive;

    /// pending matches this round: wagers match id per pairing, plus the two
    /// competing entries so the winning CAR (what winnerOf returns) can be
    /// mapped back to its (fielder, car) pair.
    uint256[] internal pending;
    Ent[] internal pendA;
    Ent[] internal pendB;

    event Created(uint256 indexed id, uint8 tierIdx, uint256 entryFee);
    event Registered(uint256 indexed id, address indexed who);
    event Started(uint256 indexed id, uint8 entrants, uint8 rounds);
    event MatchScheduled(uint256 indexed id, uint8 round, uint256 wagerId, uint256 carA, uint256 carB);
    event Bye(uint256 indexed id, uint8 round, uint256 car);
    event RoundAdvanced(uint256 indexed id, uint8 round, uint8 survivors);
    event Champion(uint256 indexed id, address indexed who, uint256 prize);

    error NotOwner();
    error BadState();
    error AlreadyIn();
    error Full();
    error NotEnough();
    error MatchesPending();
    /// Fielded car has not proven it reliably FINISHES (health badge != HEALTHY).
    error NotRaceReady();

    constructor(Bytes t, IWagers w, ITierSource g, IPetLens l) { owner = msg.sender; token = t; wagers = w; game = g; lens = l; }
    modifier onlyOwner() { if (msg.sender != owner) revert NotOwner(); _; }

    function entrantCount() external view returns (uint256) { return entrants.length; }
    /// The CAR TOKENS still alive (the racing brains). STAGE 2: tokenIds now,
    /// since an entry commits a specific token rather than an address.
    function aliveList() external view returns (uint256[] memory a) {
        a = new uint256[](alive.length);
        for (uint256 i; i < alive.length; i++) a[i] = alive[i].car;
    }
    /// The fielders behind the surviving cars, in the same order as aliveList.
    function aliveFielders() external view returns (address[] memory f) {
        f = new address[](alive.length);
        for (uint256 i; i < alive.length; i++) f[i] = alive[i].fielder;
    }
    function pendingMatches() external view returns (uint256[] memory) { return pending; }

    /// Open registration for a new bracket on a tier's track.
    function create(uint8 tierIdx, uint256 entryFee) external onlyOwner {
        if (cur.status == Status.Registering || cur.status == Status.Running) revert BadState();
        tournamentId++;
        for (uint256 i; i < entrants.length; i++) registered[entrants[i].fielder] = false;
        delete entrants; delete alive; delete nextAlive; delete pending; delete pendA; delete pendB;
        cur = Bracket({
            status: Status.Registering, tierIdx: tierIdx, trackId: game.tierTrack(tierIdx),
            entryFee: entryFee, round: 0, aliveCount: 0, pool: 0,
            champion: address(0), championCar: 0
        });
        emit Created(tournamentId, tierIdx, entryFee);
    }

    // The address-wrapper layer (register / registerFor(address)) was DELETED
    // with the activePet register: entries are token-keyed, the client picks
    // which owned pet it fields.

    /// Enter FIELDING a specific pet TOKEN: you pay the fee (burned into the
    /// prize pool) and collect the fielder cut; that token's brain races
    /// through the whole bracket. Fielding a token you do not own requires the
    /// owner's consent. One entry per fielder. The tokenId is SNAPSHOTTED into
    /// the entry, so the same brain competes in every round.
    function registerForToken(uint256 carToken) external {
        if (cur.status != Status.Registering) revert BadState();
        if (registered[msg.sender]) revert AlreadyIn();
        if (entrants.length >= MAX_ENTRANTS) revert Full();
        // Only a HEALTHY car may enter the bracket: skill is bimodal, so a dud
        // would just lose 100-0 in its first match and forfeit the entry fee.
        // Guards the fielder's fee and the car owner's reputation alike (also
        // rejects a non-pet token: id 0 -> UNRATED).
        if (game.healthOfToken(carToken) != 3) revert NotRaceReady();
        // consent: fielding someone else's brain needs their opt-in.
        if (lens.ownerOfToken(carToken) != msg.sender) require(lens.scoutableToken(carToken), "not scoutable");
        if (cur.entryFee > 0) token.burn(msg.sender, cur.entryFee);
        cur.pool += cur.entryFee;
        registered[msg.sender] = true;
        entrants.push(Ent({fielder: msg.sender, car: carToken}));
        emit Registered(tournamentId, msg.sender);
    }

    /// Lock the field and schedule round 1.
    function start() external onlyOwner {
        if (cur.status != Status.Registering) revert BadState();
        if (entrants.length < MIN_ENTRANTS) revert NotEnough();
        cur.status = Status.Running;
        cur.round = 1;
        for (uint256 i; i < entrants.length; i++) alive.push(entrants[i]);
        cur.aliveCount = uint8(alive.length);
        emit Started(tournamentId, uint8(alive.length), _roundsFor(uint8(alive.length)));
        _scheduleRound();
    }

    /// Pair up the survivors. An odd racer gets a BYE and advances untouched —
    /// the Rust dropped them.
    function _scheduleRound() internal {
        delete pending;
        delete nextAlive;
        delete pendA;
        delete pendB;
        uint256 n = alive.length;
        uint256 i;
        for (; i + 1 < n; i += 2) {
            // the CAR TOKENS race; the fielders ride along in pendA/pendB
            uint256 wid = wagers.openExternal(alive[i].car, alive[i + 1].car, cur.trackId);
            pending.push(wid);
            pendA.push(alive[i]);
            pendB.push(alive[i + 1]);
            emit MatchScheduled(tournamentId, cur.round, wid, alive[i].car, alive[i + 1].car);
        }
        if (i < n) {                       // odd one out
            nextAlive.push(alive[i]);
            emit Bye(tournamentId, cur.round, alive[i].car);
        }
    }

    /// Collect the results of every scheduled match and move to the next round.
    /// Each match must already be settled in Wagers (permissionless there), so
    /// nobody here has discretion over who advances.
    function advanceRound() external {
        if (cur.status != Status.Running) revert BadState();
        for (uint256 k; k < pending.length; k++) {
            (uint256 who, bool settled) = wagers.winnerTokenOf(pending[k]);
            if (!settled) revert MatchesPending();
            // winnerTokenOf returns the winning CAR TOKEN; carry its (fielder,
            // car) pair on to the next round.
            Ent memory win = who == pendA[k].car ? pendA[k] : pendB[k];
            nextAlive.push(win);
        }
        delete alive;
        for (uint256 k; k < nextAlive.length; k++) alive.push(nextAlive[k]);
        cur.aliveCount = uint8(alive.length);

        if (alive.length == 1) {
            cur.status = Status.Complete;
            cur.champion = alive[0].fielder;
            cur.championCar = alive[0].car;
            uint256 prize = cur.pool - (cur.pool * RAKE_BPS / 10_000);   // rake never minted
            if (prize > 0) _payoutSplit(alive[0].fielder, alive[0].car, prize);
            emit Champion(tournamentId, cur.champion, prize);
            return;
        }
        cur.round++;
        emit RoundAdvanced(tournamentId, cur.round, uint8(alive.length));
        _scheduleRound();
    }

    /// 70% fielder / 30% owner, one mint when they are the same address. The
    /// owner-share resolves to whoever holds the champion's car TOKEN AT PAYOUT
    /// (lens.ownerOfToken), so if the brain changed hands during the bracket the
    /// current owner earns — the intended "value follows the NFT" semantic.
    function _payoutSplit(address fielder, uint256 carToken, uint256 amount) internal {
        address carOwner = lens.ownerOfToken(carToken);
        if (fielder == carOwner) { token.mint(fielder, amount); return; }
        uint256 ownerCut = amount * OWNER_SHARE_BPS / 10_000;
        if (ownerCut > 0) token.mint(carOwner, ownerCut);
        token.mint(fielder, amount - ownerCut);   // remainder incl. rounding dust
    }

    function _roundsFor(uint8 n) internal pure returns (uint8 r) {
        uint256 x = 1;
        while (x < n) { x <<= 1; r++; }
    }
}
