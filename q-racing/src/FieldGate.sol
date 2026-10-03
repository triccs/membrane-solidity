// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// The fielding authority WagerEscrow consults before it freezes a brain into
/// a pot (src/WagerEscrow.sol). `resolve` returns the engine carId the caller
/// may field for `ref`, or reverts.
interface IFieldGate {
    function resolve(address player, uint256 ref) external view returns (uint256 car);
}

/// PocketGP's token-keyed health grade (0 UNRATED / non-pet, 1 DUD, 2 MARGINAL,
/// 3 HEALTHY, 4 RETIRED) — the gate Wagers/Tournament already apply.
interface IFGHealth {
    function healthOfToken(uint256 id) external view returns (uint8);
}

/// PetLens.ownerOfToken: the pet's current owner, address(0) for a non-pet
/// (never reverts — id 0, never-minted ids and engine-only brains read 0).
interface IFGOwner {
    function ownerOfToken(uint256 id) external view returns (address);
}

/// WorldCampaign / CommunityCampaign bud reader (the same shape on both).
interface IFGBuds {
    function budInfo(address player, uint32 worldId, uint8 slot)
        external
        view
        returns (bool exists, bool certified, uint32 races, uint32 trials, uint256 carId);
}

/// @title FieldGate — who may field which brain in a WagerEscrow pot
/// @notice Audit fix (research/design-vs-implementation.md item 1, 2026-10-03):
///         WagerEscrow used to accept ANY engine carId from ANY caller, so a
///         player could clone a Genesis founder line, a GhostPack boss, a daily
///         ghost, another player's certified bud or a RETIRED stud into a pot.
///         That broke the PLAYABLE-BUT-INERT ruling (docs/BREEDING-DESIGN.md:
///         retired studs are barred from wagers and tournaments) and bypassed
///         the scouting-consent economy Wagers/Tournament enforce.
///
///         The rule now: a player fields only what they OWN.
///           - their own PetNFT pet (PetLens.ownerOfToken == player) that is
///             HEALTHY (PocketGP.healthOfToken == 3: a RETIRED stud grades 4,
///             a never-raced pet 0, a dud 1 — all refused, exactly the
///             Wagers/Tournament gate);
///           - one of their own WorldCampaign buds;
///           - one of their own CommunityCampaign buds.
///         Anything else — starter-line founders, GhostPack members, daily
///         ghosts, IG ghosts, scripted cars, frozen clones, another wallet's
///         pet or bud — has no owner the caller can prove, so it is refused.
///         Fielding SOMEONE ELSE's pet with consent (the 70/30 scouting split)
///         stays a Wagers/Tournament feature; the escrow has no split, so it
///         takes owner-fielded entries only.
///
///         A bud is named by (world, slot) and resolved against the CALLER
///         (the WorldLoops `budInfo(msg.sender, ...)` idiom): bud carIds are
///         keccak("WC.bud" | "CC.bud", player, world, slot), so naming the slot
///         against msg.sender both authenticates the caller and locates THEIR
///         bud — no reverse map, no campaign storage.
///
/// REF LAYOUT (one uint256, so the escrow's selectors are unchanged):
///     bits 255..248  source: 0 PetNFT pet, 1 WorldCampaign bud, 2 CommunityCampaign bud
///     source 0: the remaining bits are the PetNFT tokenId (ref == tokenId)
///     source 1/2: bits 39..8 worldId (uint32), bits 7..0 slot; every other bit 0
///
/// No owner, no setters: every source is immutable, so nobody can widen the
/// gate after deploy.
contract FieldGate is IFieldGate {
    uint8 public constant SRC_PET = 0;
    uint8 public constant SRC_CAMPAIGN_BUD = 1;
    uint8 public constant SRC_COMMUNITY_BUD = 2;
    uint8 internal constant HEALTHY = 3;

    IFGHealth public immutable game;
    IFGOwner public immutable lens;
    IFGBuds public immutable campaign;
    IFGBuds public immutable community;

    error BadRef();
    error NotYours();
    error NotRaceReady();
    error NoBud();

    constructor(IFGHealth _game, IFGOwner _lens, IFGBuds _campaign, IFGBuds _community) {
        game = _game;
        lens = _lens;
        campaign = _campaign;
        community = _community;
    }

    /// The engine carId `player` may field for `ref`, or revert:
    /// NotYours (not the caller's pet, or not a pet at all), NotRaceReady (a
    /// pet that is not HEALTHY: retired, unrated, marginal or a dud), NoBud (no
    /// live bud in that slot), BadRef (unknown source or stray bits).
    function resolve(address player, uint256 ref) external view returns (uint256 car) {
        uint256 src = ref >> 248;
        if (src == SRC_PET) {
            if (lens.ownerOfToken(ref) != player) revert NotYours();
            if (game.healthOfToken(ref) != HEALTHY) revert NotRaceReady();
            return ref;
        }
        if (src > SRC_COMMUNITY_BUD || (ref >> 40) & ((uint256(1) << 208) - 1) != 0) revert BadRef();
        bool exists;
        (exists,,,, car) = (src == SRC_CAMPAIGN_BUD ? campaign : community).budInfo(player, uint32(ref >> 8), uint8(ref));
        if (!exists) revert NoBud();
    }

    // ---- ref builders (UI / scripts / tests) ---------------------------------
    function petRef(uint256 tokenId) external pure returns (uint256) {
        if (tokenId >> 248 != 0) revert BadRef();
        return tokenId;
    }

    function budRef(uint32 worldId, uint8 slot) external pure returns (uint256) {
        return (uint256(SRC_CAMPAIGN_BUD) << 248) | (uint256(worldId) << 8) | slot;
    }

    function communityBudRef(uint32 worldId, uint8 slot) external pure returns (uint256) {
        return (uint256(SRC_COMMUNITY_BUD) << 248) | (uint256(worldId) << 8) | slot;
    }
}
