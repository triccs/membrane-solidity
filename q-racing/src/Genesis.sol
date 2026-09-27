// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {PetNFT} from "./PetNFT.sol";
import {PocketGP} from "./PocketGP.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title Genesis — the campaign's starter ceremony (owner ruling 2026-09-05)
/// @notice Owner mints the starters. There are THREE starter lines, Pokemon-
///         style: three DISTINCT certified stars with measurably different
///         racing styles (junction sprinter / flow racer / balanced line — the
///         three majors, research/DEV-NOTES.md "STARTERS = MAJORS"). The lines
///         are UNOWNED brains (owner ruling 2026-09-27); a player mints their own
///         starter of a line, pays the ruled 3 USDC hatch fee, and receives a
///         fresh PetNFT whose engine brain is a MUTATED BUD of that line — a
///         ~lossless self-cross (mutatePct 15, inheritPct 100, finding #20) so
///         every starter is unique yet inherits the certified stock.
///
/// ONE CITIZENSHIP (owner ruling 2026-09-27): the starter is minted THROUGH
/// PocketGP.initBredPet (Genesis is PocketGP's `genesis`), so it is a first-
/// class PocketGP pet — Pet record (fed, seeded, cooled `bred` schedule),
/// health badge, PetLens card, tiers/dailies — AND, being a real PetNFT owned
/// by the player, a valid WorldCampaign.budFromPet root. The previous wiring
/// (Genesis minting the PetNFT directly via setPetMinter) left the token with
/// NO PocketGP record: never HEALTHY, born starving, zero seedBase, and exposed
/// to the eps-90 ramp that destroys inherited certified brains
/// (test/GenesisWiring.t.sol). NN starters are born GRADUATED (PocketGP note).
///
/// WHY certified stock (finding #22, research/campaign-launch-runbook.md): a
/// memorizer root cannot bootstrap an evolution tree (0/9 frozen, 0/6 raised).
/// The three starter lines MUST be clones of CERTIFIED stars. That validation
/// is OPERATIONAL, not on-chain: the owner registers the engine carIds of stars
/// produced by the measured protocol (raise -> Trial -> certify in
/// WorldCampaign). The contract trusts the owner's registration — it cannot,
/// and does not, re-derive certification here.
///
/// FEE (owner rulings 2026-09-05 + 2026-09-27): the initial pet mint costs
/// 3 USDC (6 decimals: 3e6), mirroring PocketGP's hatch fee — a straight
/// transferFrom of USDC from the buyer to the q-racing Treasury (src/
/// Treasury.sol). Anti-spam; the Treasury parks it as protocol-owned liquidity.
///
/// AUTH: Genesis must be (a) a QRaceEngine caller — engine.setCaller — to run
/// setBrainKind + breedBrains, and (b) PocketGP's genesis — game.setGenesis — to
/// hatch the starter via initBredPet. Both are wired in the deploy scripts. No
/// PetNFT minter grant is needed any more (PocketGP is the root minter).
contract Genesis {
    // --- measured / ruled constants ----------------------------------------
    /// The ruled initial pet mint fee: 3 USDC (6 decimals). Constant like
    /// Breeding.BREED_FEE — a governance ruling, not a live tunable.
    uint256 public constant MINT_FEE = 3e6;
    /// ~lossless self-branch inheritance with uniqueness (finding #20): 28/28
    /// branches stay in the parent's strong band across mutatePct 0..30. Same
    /// value WorldCampaign uses for its buds.
    uint8 public constant MUTATE_PCT = 15;
    uint8 public constant LINES = 3;

    // --- wiring / auth ------------------------------------------------------
    QRaceEngine public immutable engine;
    /// The hatchery: starters are minted through PocketGP.initBredPet.
    PocketGP public immutable game;
    PetNFT public immutable petNFT;
    /// The ruled 3 USDC fee is a plain transferFrom to the Treasury — the exact
    /// hatch-fee plumbing PocketGP/Breeding/WorldCampaign use.
    IERC20 public immutable usdc;
    address public immutable treasury;
    address public owner;

    // --- starter registry ---------------------------------------------------
    /// The certified star's engine carId backing each line (0..2).
    uint256[LINES] internal _starterLines;
    /// Set-ness is tracked explicitly (carId 0 is a theoretically-valid engine
    /// carId), so linesSet() is authoritative regardless of the registered id.
    bool[LINES] internal _lineSet;
    uint8 internal _setCount;

    error NotOwner();
    error BadLine();       // slot out of [0,3) or minting an unset line
    error LineNotSet();

    event StarterLineSet(uint8 indexed slot, uint256 brainCarId);
    event StarterMinted(uint8 indexed line, uint256 indexed tokenId, address indexed player);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// `_game.petNFT()` must already be set (the deploy scripts set it right
    /// after PocketGP's construction, long before Genesis).
    constructor(QRaceEngine _engine, PocketGP _game, IERC20 _usdc, address _treasury) {
        engine = _engine;
        game = _game;
        petNFT = _game.petNFT();
        usdc = _usdc;
        treasury = _treasury;
        owner = msg.sender;
    }

    // ---------------------------------------------------------------- registry
    /// Register one of the three starter lines to a certified star's engine
    /// carId. Owner-only. Certification is OPERATIONAL (see the contract note):
    /// the owner registers stars the measured protocol produced. Overwriting an
    /// already-set slot re-points that line (e.g. to a stronger star) — the
    /// set-count is unchanged on a re-point.
    function setStarterLine(uint8 slot, uint256 brainCarId) external onlyOwner {
        if (slot >= LINES) revert BadLine();
        if (!_lineSet[slot]) {
            _lineSet[slot] = true;
            _setCount++;
        }
        _starterLines[slot] = brainCarId;
        emit StarterLineSet(slot, brainCarId);
    }

    // ------------------------------------------------------------------ mint
    /// Mint a starter of `line` (0..2). Collects the ruled 3 USDC fee (the buyer
    /// must approve this contract for MINT_FEE of USDC first), hatches a fresh
    /// PocketGP pet (PetNFT + Pet record) to the caller via initBredPet, and
    /// seeds its engine brain as a mutated, kind-matched BUD of the registered
    /// line — the WorldCampaign._bud pattern: setBrainKind(kind-of-line) +
    /// breedBrains(line, line, child, seed, 15, 100).
    ///
    /// MULTIPLE STARTERS PER ADDRESS: allowed. The owner did NOT rule a
    /// one-per-wallet cap, so a wallet may mint any number of starters, each
    /// paying its own 3 USDC — the fee already prices the anti-spam concern.
    function mintStarter(uint8 line) external returns (uint256 id) {
        if (line >= LINES) revert BadLine();
        if (!_lineSet[line]) revert LineNotSet();
        uint256 carId = _starterLines[line];

        require(usdc.transferFrom(msg.sender, treasury, MINT_FEE), "usdc");

        id = game.initBredPet(msg.sender);
        // Deterministic per (buyer, tokenId, line). tokenId is unique per mint,
        // so two starters of the same line get distinct brains (uniqueness).
        uint32 seed = uint32(uint256(keccak256(abi.encodePacked("Genesis.starter", msg.sender, id, line))));

        // Kind-matched bud of the line — align the child's kind with the star
        // (breedBrains requires it), then self-cross with full inheritance and
        // the measured mutation. Exactly WorldCampaign._bud (WorldCampaign.sol
        // :203) with the starter carId as the sole parent.
        uint8 kind = engine.brainKind(carId);
        engine.setBrainKind(id, kind, seed);
        engine.breedBrains(carId, carId, id, seed, MUTATE_PCT, 100);

        emit StarterMinted(line, id, msg.sender);
    }

    // ----------------------------------------------------------------- views
    /// The three registered line carIds (0 for a never-set slot; consult
    /// linesSet() for authoritative set-ness).
    function starterLines() external view returns (uint256[LINES] memory) {
        return _starterLines;
    }

    /// How many of the three lines are configured — a readiness gauge. The
    /// genesis ceremony is ready when this reaches 3.
    function linesSet() external view returns (uint8) {
        return _setCount;
    }
}
