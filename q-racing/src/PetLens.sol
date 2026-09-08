// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PocketGP} from "./PocketGP.sol";
import {PetNFT} from "./PetNFT.sol";

/// The token-native read surface consumed by Wagers/Tournament, split OUT of
/// PocketGP purely for EIP-170 headroom. PocketGP sits within a few dozen bytes
/// of the 24,576 runtime limit, so its non-essential views live here.
interface IPetLens {
    /// Scouting consent bound to a specific brain token.
    function scoutableToken(uint256 id) external view returns (bool);
    /// Race-day nerves ("epsilon") for a specific brain token.
    function raceEpsOfToken(uint256 id) external view returns (uint8);
    /// Current owner of a pet token (address(0) if not a live pet).
    function ownerOfToken(uint256 id) external view returns (address);
}

/// @title PetLens — tokenId-native read helpers extracted from PocketGP.
/// @notice Every function here is a PURE re-derivation from PocketGP's PUBLIC
///         surface (`getPetByToken`, the `scoutingOptOut` mapping, `petNFT`) —
///         nothing new had to be exposed on PocketGP to move these out, so the
///         extraction is a strict code-size reduction with identical semantics.
///         The three selectors were previously served by PocketGP itself; the
///         competitive venues (Wagers/Tournament) now read them here instead.
contract PetLens is IPetLens {
    PocketGP public immutable game;
    PetNFT public immutable petNFT;

    // Mirror of PocketGP's mood/eps constants. These are code-level constants in
    // PocketGP (not settable), so mirroring them keeps raceEpsOfToken byte-for-
    // byte identical to the original while spending zero PocketGP headroom. If
    // PocketGP's mood math ever changes, update both together.
    uint64[3] internal SATIATION = [uint64(25 minutes), 60 minutes, 150 minutes];
    uint32[4] internal FOCUS_MULT_PCT = [uint32(100), 70, 50, 30];

    constructor(PocketGP g, PetNFT n) { game = g; petNFT = n; }

    /// exists && not opted out — identical to the removed PocketGP.scoutableToken.
    function scoutableToken(uint256 id) external view returns (bool) {
        return game.getPetByToken(id).exists && !game.scoutingOptOut(id);
    }

    /// exists ? raceEps : 3 — identical to the removed PocketGP.raceEpsOfToken.
    function raceEpsOfToken(uint256 id) external view returns (uint8) {
        PocketGP.Pet memory p = game.getPetByToken(id);
        return p.exists ? _raceEpsPct(p) : 3;
    }

    /// current owner, or address(0) for a non-pet — identical to the removed
    /// PocketGP.ownerOfToken (non-reverting; guards id 0 / never-minted).
    function ownerOfToken(uint256 id) external view returns (address) {
        if (id == 0 || !game.getPetByToken(id).exists) return address(0);
        return petNFT.ownerOf(id);
    }

    /// The UI's rich pet card, token-keyed: the raw Pet record PLUS the
    /// derived mood/eps fields PocketGP.getPet(address) used to serve before
    /// the address-keyed view layer was deleted (EIP-170 + the activePet
    /// removal). BYTES balance is wallet-scoped — read token.balanceOf
    /// directly. Returned as a struct (a flat 15-tuple blows the via_ir
    /// stack); field order matches the old getPet minus `balance`.
    struct Card {
        bool exists;
        string name;
        uint8 paint;
        uint16 paintsOwned;
        uint64 fedTs;
        uint64 satiation;
        uint64 chainNow;
        uint16 streak;
        uint8[3] upgrades;
        uint32 trainRaces;
        uint32 races;
        uint32 wins;
        uint8 moodLvl;
        uint8 raceEpsPct;
        uint8 trainEpsPct;
    }

    function getPetCard(uint256 id) external view returns (Card memory c) {
        PocketGP.Pet memory p = game.getPetByToken(id);
        c.chainNow = uint64(block.timestamp);
        if (!p.exists) return c;
        c.exists = true;
        c.name = p.name;
        c.paint = p.paint;
        c.paintsOwned = p.paintsOwned;
        c.fedTs = p.fedTs;
        c.satiation = SATIATION[p.upgrades[0]];
        c.streak = p.streak;
        c.upgrades = p.upgrades;
        c.trainRaces = p.trainRaces;
        c.races = p.races;
        c.wins = p.wins;
        c.moodLvl = _moodLevel(p);
        c.raceEpsPct = _raceEpsPct(p);
        c.trainEpsPct = _trainEpsPct(p);
    }

    /// What the UI shows a player who is stuck: exactly what is still missing.
    /// Token-keyed like the rest of the gameplay surface. Moved here from
    /// PocketGP (EIP-170) — re-derived from getProgress + getTier + track par.
    function unlockProgress(uint256 id, uint8 tierIdx)
        external view
        returns (bool unlocked, uint16 wins, uint16 winsNeeded, uint16 best, uint16 par)
    {
        if (tierIdx == 0) return (true, 0, 0, 0, 0);
        uint8 prev = tierIdx - 1;
        (uint16[8] memory tro, uint16[8] memory bestSteps) = game.getProgress(id);
        wins = tro[prev];
        winsNeeded = game.WINS_TO_ADVANCE();
        unlocked = wins >= winsNeeded;
        best = bestSteps[prev];
        (uint256 trackId,,,,) = game.getTier(prev);
        (,, par,,,) = game.tracks().getTrack(trackId);
    }

    // ---- mirror of PocketGP._moodLevel / _raceEpsPct / _trainEpsPct ------
    function _moodLevel(PocketGP.Pet memory p) internal view returns (uint8 lvl) {
        uint64 satiation = SATIATION[p.upgrades[0]];
        uint64 since = uint64(block.timestamp) - p.fedTs;
        if (since < satiation) lvl = p.streak >= 2 ? 4 : 3;
        else if (since < 2 * satiation) lvl = 2;
        else lvl = 1;
    }

    function _raceEpsPct(PocketGP.Pet memory p) internal view returns (uint8) {
        uint8 lvl = _moodLevel(p);
        uint32 base = lvl == 4 ? 2 : lvl == 3 ? 3 : lvl == 2 ? 7 : 12;
        uint32 eps = base * FOCUS_MULT_PCT[p.upgrades[1]] / 100;
        if (lvl == 1) eps += 4;
        if (eps > 20) eps = 20;
        return uint8(eps);
    }

    /// Mirror of PocketGP._trainEpsPct (incl. BRED_TRAIN_EPS = 20): bred pets
    /// train on the flat cooled schedule; fresh pets ramp 90% -> 15%.
    function _trainEpsPct(PocketGP.Pet memory p) internal pure returns (uint8) {
        if (p.bred) return 20;
        uint256 drop = uint256(p.trainRaces) * 4 / 10;
        return uint8(drop >= 75 ? 15 : 90 - drop);
    }
}
