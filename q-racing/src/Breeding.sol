// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {QRaceEngine} from "./QRaceEngine.sol";
import {PocketGP} from "./PocketGP.sol";
import {PetNFT} from "./PetNFT.sol";
import {Bytes} from "./Bytes.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title Breeding — the stud market and retire-to-breed lineage system.
/// @notice Design of record: docs/BREEDING-DESIGN.md (owner decisions locked
///         2026-08-30). ALL breeding state lives here — stud listings,
///         retirement, lineage — PocketGP only reads `retired` at its gates
///         and exposes the one `initBredPet` hatch hook.
///
///         The economics in one paragraph: an owner lists a pet at stud for a
///         self-chosen BYTES fee paid TO the owner (strong brains earn
///         passively, same philosophy as the 70/30 fielding split), while the
///         requester pays a flat USDC charge routed to the q-racing Treasury —
///         anti-spam + protocol revenue in one act, exactly like the hatch fee
///         (PFL comparison: 20% rake on their stud market; breeding fees were a
///         top-3 sink there and grew 6x 2024->2025).
///
///         Retire-to-breed (PFL's verified pattern): the FIRST breeding
///         permanently retires a pet from racing entries (league / wagers /
///         tournaments) but it remains breedable indefinitely — parents keep
///         breeding forever, no breed cap. Population does NOT halve per
///         breed: each breeding is +1 child and each bloodline founder exits
///         the racing pool exactly once. Stud pricing is the ongoing throttle.
contract Breeding {
    // ---- wiring (all immutable; no admin surface to rug) -----------------
    PetNFT public immutable petNFT;
    PocketGP public immutable game;
    QRaceEngine public immutable engine;
    Bytes public immutable token;       // BYTES — stud fees move in this
    IERC20 public immutable usdc;       // fee token (owner ruling 2026-09-27: USDC)
    address public immutable treasury;  // q-racing Treasury (src/Treasury.sol)

    // ---- measured constants (docs/BREEDING-DESIGN.md) --------------------
    /// Flat USDC charge per breeding, routed to the q-racing Treasury exactly
    /// like PocketGP's hatch fee: an ANTI-SPAM cost, not a revenue play.
    /// Without it, self-stud breeding would mint pet NFTs for free. USDC has
    /// 6 decimals (owner ruling 2026-09-27: CDT fees -> same nominal USDC).
    uint256 public constant BREED_FEE = 2e6;   // 2 USDC
    /// Young-brain discount: the child keeps each row of the parents'
    /// crossover with p = 40%. MEASURED (demo/analysis/younglings.js): at 40%
    /// => 0% of children are race-ready at birth (training still matters) and
    /// 63% converge by 80 training races vs a fresh brain's 38% at the same 80
    /// (on a ~160 race budget) — lineage halves the road, training finishes it. Full
    /// inheritance is NOT better: a 100% child's brain is corrupted by the
    /// fresh 90%-eps schedule (88% race-ready degraded to 0-25%), which is why
    /// bred pets also train on the cooled schedule (PocketGP.BRED_TRAIN_EPS).
    uint8 public constant INHERIT_PCT = 40;
    /// Crossover mutation rate — same measured constant the Ghost pack molts
    /// with (demo/analysis/breed.js: 28/28 children of converged parents
    /// stayed converged at 15%).
    uint8 public constant MUTATE_PCT = 15;

    // ---- stud market -----------------------------------------------------
    /// listed-at-stud flag and asking fee (BYTES; 0 is a legal fee — the flag,
    /// not the fee, is what marks a listing).
    mapping(uint256 => bool) public studListed;
    mapping(uint256 => uint256) public studFee;

    // ---- retirement + lineage (single source of truth) -------------------
    /// First breeding sets this forever. PocketGP reads it (healthOfToken ->
    /// RETIRED, league-race gate); Wagers/Tournament inherit the bar through
    /// their healthOfToken == HEALTHY gates. Retired pets CAN still be
    /// scouted/viewed, their brains remain, and they can breed — racing only.
    mapping(uint256 => bool) public retired;

    struct Lineage {
        uint256 stud;
        uint256 dam;
        uint32 generation;   // 0 = founder (hatched); max(parents') + 1 for a child
    }
    mapping(uint256 => Lineage) internal _lineage;

    /// Number of children a pet has sired/borne — the PFL-proven "progeny" value
    /// signal that justifies a rising stud fee. Incremented for BOTH parents on
    /// every breed. Cheap on-chain badge count; the UI enumerates the actual
    /// children by scanning the `Bred` event (stud is indexed topic2, dam is
    /// indexed topic3 — filter eth_getLogs by topic to list a pet's offspring).
    mapping(uint256 => uint32) public childCount;

    event StudListed(uint256 indexed tokenId, uint256 feeBytes);
    event StudDelisted(uint256 indexed tokenId);
    event Bred(uint256 indexed child, uint256 indexed stud, uint256 indexed dam, uint32 generation, uint256 studFeePaid);
    event Retired(uint256 indexed tokenId);

    error NotYours();
    error NotListed();
    error SameToken();
    /// The two parents' brains are different kinds (e.g. a tabular pet and an
    /// NN Genesis starter, or kind 2 x kind 3). A crossover is only defined
    /// within one representation (BrainStore.breedBrains), so the foal could
    /// not be built; refused BEFORE any fee moves.
    error KindMismatch();

    constructor(PetNFT n, PocketGP g, QRaceEngine e, Bytes t, IERC20 u, address tr) {
        petNFT = n; game = g; engine = e; token = t; usdc = u; treasury = tr;
    }

    // ---- stud market -----------------------------------------------------
    /// List a pet you own at stud for a self-chosen BYTES fee (0 allowed).
    /// Listing does NOT retire the pet — only an actual breeding does.
    function listStud(uint256 tokenId, uint256 feeBytes) external {
        if (petNFT.ownerOf(tokenId) != msg.sender) revert NotYours();
        studListed[tokenId] = true;
        studFee[tokenId] = feeBytes;
        emit StudListed(tokenId, feeBytes);
    }

    function delistStud(uint256 tokenId) external {
        if (petNFT.ownerOf(tokenId) != msg.sender) revert NotYours();
        studListed[tokenId] = false;
        delete studFee[tokenId];
        emit StudDelisted(tokenId);
    }

    // ---- breed -----------------------------------------------------------
    /// Breed a child from `studToken` x `damToken`. The caller must own the
    /// dam; the stud must be listed (fee paid to its owner in BYTES) OR also
    /// owned by the caller (self-stud: allowed, no fee, no listing needed).
    /// Charges BREED_FEE in USDC to the Treasury, RETIRES both
    /// parents from racing on their first breeding, mints the child NFT to the
    /// caller via PocketGP.initBredPet (which flags it for the cooled training
    /// schedule), and runs the engine crossover at the measured 40%/15%.
    ///
    /// The stud fee moves by token.burn(caller) + token.mint(studOwner) — a
    /// transfer without allowance plumbing, the same pattern as the Wagers
    /// escrow (BYTES's mint/burn authority substitutes for approve/transferFrom).
    ///
    /// Seeding: single-tx, from the previous blockhash + participants — the
    /// same trust model as createPet, NOT the commit-reveal money races. A
    /// breeder CAN pre-simulate and time the tx for a good roll, but the prize
    /// is bounded: every child is 0% race-ready at birth by design and still
    /// needs its ~80-race training arc, and the USDC + stud fees are paid
    /// regardless. No counterparty money rides on this roll.
    ///
    /// NN PARENTS (audit fix 2026-10-03, research/nn-breeding.md): the foal
    /// takes the parents' brain KIND. Both parents must share one kind
    /// (KindMismatch otherwise, before any fee); for an NN kind the fresh child
    /// is first switched to that kind (setBrainKind — the Genesis / bud idiom),
    /// then breedBrains crosses the NN unit-granularly (whole hidden neurons /
    /// input columns, 15% mutation) and the DUEL brains row-by-row with the 40%
    /// young-brain keep (BrainStore._inheritDuel). The movement-weight crossover
    /// has no row-drop analogue, so INHERIT_PCT shapes only the tabular Q-table
    /// and the duel rows (BrainStore.breedBrains). Tabular parents breed exactly
    /// as before (the child stays kind 0).
    function breed(uint256 studToken, uint256 damToken) external returns (uint256 childToken) {
        if (studToken == damToken) revert SameToken();
        if (petNFT.ownerOf(damToken) != msg.sender) revert NotYours();
        uint8 kind = engine.brainKind(studToken);
        if (kind != engine.brainKind(damToken)) revert KindMismatch();
        address studOwner = petNFT.ownerOf(studToken);

        uint256 fee;
        if (studOwner != msg.sender) {
            if (!studListed[studToken]) revert NotListed();
            fee = studFee[studToken];
            if (fee > 0) {
                token.burn(msg.sender, fee);
                token.mint(studOwner, fee);
            }
        }
        // anti-spam USDC charge, routed to the Treasury like the hatch fee
        require(usdc.transferFrom(msg.sender, treasury, BREED_FEE), "usdc");

        // retire-to-breed: first breeding only; parents keep breeding forever
        // (PFL pattern — retirement gates RACING, never breeding).
        if (!retired[studToken]) { retired[studToken] = true; emit Retired(studToken); }
        if (!retired[damToken])  { retired[damToken] = true;  emit Retired(damToken); }

        // hatch the child (PocketGP mints the NFT + pet state, sets bred flag;
        // born unnamed — the owner names it via game.rename())
        childToken = game.initBredPet(msg.sender);

        // engine crossover, seeded like the game's other single-tx rolls
        uint32 seed;
        unchecked {
            seed = uint32(uint256(keccak256(
                abi.encodePacked(blockhash(block.number - 1), studToken, damToken, childToken, msg.sender)
            )));
        }
        // an NN foal is born the parents' kind (a fresh carId starts tabular)
        if (kind != 0) engine.setBrainKind(childToken, kind, seed);
        engine.breedBrains(studToken, damToken, childToken, seed, MUTATE_PCT, INHERIT_PCT);

        // lineage: generation = max(parents') + 1
        uint32 gs = _lineage[studToken].generation;
        uint32 gd = _lineage[damToken].generation;
        uint32 gen = (gs > gd ? gs : gd) + 1;
        _lineage[childToken] = Lineage({stud: studToken, dam: damToken, generation: gen});

        // progeny badge counters (both parents)
        unchecked { childCount[studToken]++; childCount[damToken]++; }

        emit Bred(childToken, studToken, damToken, gen, fee);
    }

    // ---- views (stage-4 UI) ----------------------------------------------
    /// (stud, dam, generation) of a token. Founders return (0, 0, 0).
    function lineage(uint256 tokenId) external view returns (uint256 stud, uint256 dam, uint32 generation) {
        Lineage storage l = _lineage[tokenId];
        return (l.stud, l.dam, l.generation);
    }
    // Stud ENUMERATION is left to the UI via StudListed/StudDelisted events
    // (paging over tokens) — an on-chain list would need swap-and-pop
    // bookkeeping for zero gameplay benefit.
}
