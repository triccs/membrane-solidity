// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {PetNFT} from "./PetNFT.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title Genesis — the campaign's starter ceremony (owner ruling 2026-09-05)
/// @notice Owner mints the starters. There are THREE starter lines, Pokemon-
///         style: three DISTINCT certified stars with measurably different
///         racing styles (junction sprinter / flow racer / balanced line — the
///         three majors, research/DEV-NOTES.md "STARTERS = MAJORS"). A player
///         mints one line's starter, pays the ruled 3 CDT hatch fee, and
///         receives a fresh PetNFT whose engine brain is a MUTATED BUD of that
///         line — a ~lossless self-cross (mutatePct 15, inheritPct 100, finding
///         #20) so every starter is unique yet inherits the certified stock.
///
/// WHY certified stock (finding #22, research/campaign-launch-runbook.md): a
/// memorizer root cannot bootstrap an evolution tree (0/9 frozen, 0/6 raised).
/// The three starter lines MUST be clones of CERTIFIED stars. That validation
/// is OPERATIONAL, not on-chain: the owner registers the engine carIds of stars
/// produced by the measured protocol (raise -> Trial -> certify in
/// WorldCampaign). The contract trusts the owner's registration — it cannot,
/// and does not, re-derive certification here.
///
/// FEE (owner ruling 2026-09-05): the initial pet mint costs 3 CDT, mirroring
/// PocketGP's hatch fee EXACTLY — a straight transferFrom of CDT from the buyer
/// to the protocol's RevenueDistributor (PocketGP.createPet, PocketGP.sol:418;
/// Breeding.sol:150). Anti-spam + protocol revenue in one act, not a revenue
/// play. CDT is a plain 18-decimal ERC20 (no fee-on-transfer / rebasing) so a
/// straight transferFrom is safe.
///
/// AUTH: Genesis must be (a) a QRaceEngine caller — engine.setCaller — to run
/// setBrainKind + breedBrains, and (b) a PetNFT minter — game.setPetMinter — to
/// mint the starter token. Both are wired in the deploy scripts.
contract Genesis {
    // --- measured / ruled constants ----------------------------------------
    /// The ruled initial pet mint fee: 3 CDT (~$3 at CDT's peg). Constant like
    /// Breeding.BREED_CDT_FEE — a governance ruling, not a live tunable.
    uint256 public constant MINT_FEE = 3e18;
    /// ~lossless self-branch inheritance with uniqueness (finding #20): 28/28
    /// branches stay in the parent's strong band across mutatePct 0..30. Same
    /// value WorldCampaign uses for its buds.
    uint8 public constant MUTATE_PCT = 15;
    uint8 public constant LINES = 3;

    // --- wiring / auth ------------------------------------------------------
    QRaceEngine public immutable engine;
    PetNFT public immutable petNFT;
    /// The ruled 3 CDT fee is a plain transferFrom to the RevenueDistributor —
    /// the exact hatch-fee plumbing PocketGP/Breeding use.
    IERC20 public immutable cdt;
    address public immutable revDistributor;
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

    constructor(QRaceEngine _engine, PetNFT _petNFT, IERC20 _cdt, address _revDistributor) {
        engine = _engine;
        petNFT = _petNFT;
        cdt = _cdt;
        revDistributor = _revDistributor;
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
    /// Mint a starter of `line` (0..2). Collects the ruled 3 CDT fee (the buyer
    /// must approve this contract for MINT_FEE of CDT first), mints a fresh
    /// PetNFT to the caller, and seeds its engine brain as a mutated, kind-
    /// matched BUD of the registered line — the WorldCampaign._bud pattern:
    /// setBrainKind(kind-of-line) + breedBrains(line, line, child, seed, 15, 100).
    ///
    /// MULTIPLE STARTERS PER ADDRESS: allowed. The owner did NOT rule a
    /// one-per-wallet cap, so a wallet may mint any number of starters, each
    /// paying its own 3 CDT — the fee already prices the anti-spam concern.
    function mintStarter(uint8 line) external returns (uint256 id) {
        if (line >= LINES) revert BadLine();
        if (!_lineSet[line]) revert LineNotSet();
        uint256 carId = _starterLines[line];

        // The ruled 3 CDT hatch fee — mirror of PocketGP.createPet (PocketGP.sol
        // :418) and Breeding (Breeding.sol:150): straight transferFrom of CDT to
        // the RevenueDistributor. Joins Membrane's ordinary revenue flow.
        require(cdt.transferFrom(msg.sender, revDistributor, MINT_FEE), "cdt");

        id = petNFT.mint(msg.sender);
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
