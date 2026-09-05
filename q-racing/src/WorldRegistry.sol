// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Workshop} from "./Workshop.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title WorldRegistry — the permissionless "what is a World" for the open era.
/// @notice The community-owned parallel to WorldCampaign's owner-registered
///         worlds (research/evolution-tree.md, "After the campaign: the open
///         environment"). A World is a Workshop-published BUNDLE of
///         (rung tracks + a trial track + a Trial spec: bar/DNF/tick budget) +
///         a name. Registration mints a `worldId`; staking a pet against that
///         worldId is the evolution-tree branch trigger. Anyone may register —
///         permissionless creation rides the existing Workshop publish gates
///         (Workshop.sol: daily limit, size ceiling, structural + learnability
///         validation are the PROVENANCE layer that already curated the tracks).
///
///         This contract is the REGISTRY ONLY. Consumers come later: it does
///         NOT run raise/Trial flows and is NOT wired to WorldCampaign (campaign
///         worlds stay owner-registered). See "Intended consumer flow" below.
///
/// ── Integrity gate: worlds must be built from the registrant's own tracks ───
///         registerWorld requires every rung track AND the trial track to have
///         been published through the Workshop BY msg.sender. A creator cannot
///         assemble a world out of someone else's published tracks. Publisher
///         attribution is read via Workshop.publisherOf(trackId) — see that
///         function's header for why an additive VIEW (not storage surgery) was
///         the least-invasive route: Workshop.Entry already records `author` per
///         track; only a trackId->author *reader* was missing.
///
/// ── Trial-integrity disclosure (the gameability mitigation available today) ─
///         evolution-tree.md flags the core certification-integrity concern:
///         "the Ghost [Trial] must be a fresh draw from the world's own
///         registered generator, not an authored track the creator's pets
///         pre-trained on — or certification becomes gameable." With no
///         track-generators on-chain yet, a creator CAN publish a fixed trial
///         track, pre-train pets on its (public) layout off-chain, then register
///         the world so their own lineage certifies with an unfair head start.
///
///         A view that detects "has address X trained on this track" is NOT
///         feasible on-chain (training happens inside arbitrary consumer
///         contracts / off-chain sims). So this contract ships the cheap, HONEST
///         version instead:
///           1. it records the trial track's publish time and the registration
///              time, and exposes creatorAdvantageWarning(worldId) — a lazily
///              computed freshness signal that flags TRUE when the trial track
///              was published on an EARLIER day than the registration (i.e. the
///              creator had a >=1-day window to grind the public trial layout
///              before locking the world in). Same-day publication minimizes
///              that window.
///           2. it exposes the trial trackId (worldSpec) so UIs / off-chain
///              tooling can inspect that track's full race history (attempts by
///              the creator's addresses, best times, etc.) and judge advantage
///              directly.
///         This is a DISCLOSURE, not a guarantee — a determined creator can
///         still pre-train same-day. It buys transparency until v2.
///
/// ── v2 integrity design (generator-based, documented, not built here) ───────
///         The real fix is to make the trial a FRESH DRAW the creator cannot
///         have seen: register a track-family GENERATOR (seed -> track params)
///         instead of a fixed trial track, and have the consumer derive the
///         Trial track at certification time from an unpredictable seed
///         (commit-reveal or block-hash / VRF entropy chosen AFTER staking), so
///         the exact certification layout does not exist at registration and
///         cannot be pre-trained. That requires on-chain track generation +
///         an entropy source and is out of scope for the registry; recorded
///         here as the intended successor to the freshness heuristic.
///
/// ── Intended consumer flow (WorldCampaign-style, built later) ──────────────
///         A future community-campaign contract reads worldSpec(worldId) to get
///         the full bundle and runs the exact evolution-tree loop WorldCampaign
///         already implements: stake -> bud (asexual self-cross) -> raise each
///         bud through `rungTracks` (train) -> certify at `trialTrack` with the
///         world's Trial spec (`barX10` / `dnf` / `maxTicks`, which map 1:1 onto
///         WorldCampaign.World.trialBarX10 / trialDnf / trialMaxTicks). The
///         registry deliberately stores the SAME spec fields WorldCampaign
///         consumes so a consumer is a thin adapter. WorldCampaign itself is NOT
///         wired to this registry — its worlds remain owner-registered.
///
/// ── Fee (flat, placeholder) ────────────────────────────────────────────────
///         Registration burns a flat REGISTER_CDT_FEE of CDT to the
///         RevenueDistributor (anti-squat + protocol revenue), mirroring the fee
///         pattern in WorldCampaign (BUD_CDT_FEE) / PocketGP (hatch) / Genesis.
///         The owner's royalty model for community worlds is an OPEN question
///         (evolution-tree.md), so this stays a flat fee for now — a royalty /
///         revenue-share to the world creator is the likely v2 replacement.
contract WorldRegistry {
    // --- constants ----------------------------------------------------------
    /// Rung-count bounds: a world needs at least one curriculum rung, and the
    /// evolution-tree curriculum ladder is bounded (movement-curriculum.md M0-M7
    /// pattern; owner-ruled ladders stay short). 12 is a generous ceiling.
    uint256 public constant MIN_RUNGS = 1;
    uint256 public constant MAX_RUNGS = 12;

    /// Flat anti-squat registration fee (placeholder — royalty model open).
    /// CDT is a plain 18-decimal ERC20 (no fee-on-transfer / rebasing), so a
    /// straight transferFrom to the RevenueDistributor is safe.
    uint256 public constant REGISTER_CDT_FEE = 5e18;

    // --- wiring -------------------------------------------------------------
    Workshop public immutable workshop;
    IERC20 public immutable cdt;
    address public immutable revDistributor;

    // --- worlds -------------------------------------------------------------
    struct World {
        address creator;
        uint256[] rungTracks;   // ordered curriculum rungs (the trained content)
        uint256 trialTrack;     // NEVER in rungTracks — certification is transfer
        uint32 barX10;          // Trial pass bar (mean finish steps * 10)
        uint16 dnf;             // Trial DNF sentinel (must exceed finish-step count)
        uint16 maxTicks;        // Trial per-race tick budget (0 = engine default)
        uint64 trialPublishedAt; // Workshop createdAt of the trial track
        uint64 registeredAt;    // block.timestamp of this registration
        bool exists;
        string name;
    }

    uint32 public worldCount;
    mapping(uint32 => World) internal worlds;

    // --- errors -------------------------------------------------------------
    error BadRungCount(uint256 got);          // outside [MIN_RUNGS, MAX_RUNGS]
    error TrialInRungs();                      // trial track appears among rungs
    error BadTrialSpec();                      // barX10 or dnf is zero
    error NotPublisher(uint256 trackId);       // track not published by msg.sender
    error NoWorld();                           // worldId does not exist

    // --- events -------------------------------------------------------------
    event WorldRegistered(
        uint32 indexed worldId,
        address indexed creator,
        string name,
        uint256 rungs,
        uint256 trialTrack
    );

    constructor(Workshop _workshop, IERC20 _cdt, address _revDistributor) {
        workshop = _workshop;
        cdt = _cdt;
        revDistributor = _revDistributor;
    }

    // ------------------------------------------------------------- register
    /// Permissionless world registration. Integrity gates:
    ///   (a) every rung track and the trial track must be Workshop-published by
    ///       msg.sender (Workshop.publisherOf);
    ///   (b) the trial track must not appear among the rungs (certification is
    ///       TRANSFER to never-trained content by construction);
    ///   (c) rung count in [MIN_RUNGS, MAX_RUNGS];
    ///   (d) a flat REGISTER_CDT_FEE anti-squat fee to the RevenueDistributor.
    /// Records the trial track's publish time for the creator-advantage
    /// freshness disclosure. Cheap, external-call-free checks run first so a
    /// bad-shaped registration never depends on the caller's CDT allowance.
    function registerWorld(
        uint256[] calldata rungTracks,
        uint256 trialTrack,
        uint32 barX10,
        uint16 dnf,
        uint16 maxTicks,
        string calldata name
    ) external returns (uint32 worldId) {
        // (c) bounds first — a mis-sized array reverts with no Workshop lookups.
        uint256 rl = rungTracks.length;
        if (rl < MIN_RUNGS || rl > MAX_RUNGS) revert BadRungCount(rl);
        // (b') Trial spec sanity (mirror WorldCampaign._register): a zero bar or
        // zero DNF sentinel is unusable — finishing would score worse than a DNF.
        if (barX10 == 0 || dnf == 0) revert BadTrialSpec();
        // (b) trial must not be a rung.
        for (uint256 i; i < rl; i++) {
            if (rungTracks[i] == trialTrack) revert TrialInRungs();
        }

        // (a) publisher integrity. Trial first (also captures its publish time
        // for the freshness disclosure), then every rung.
        (address trialAuthor, uint64 trialPublishedAt, bool trialFound) =
            workshop.publisherOf(trialTrack);
        if (!trialFound || trialAuthor != msg.sender) revert NotPublisher(trialTrack);
        for (uint256 i; i < rl; i++) {
            (address a,, bool found) = workshop.publisherOf(rungTracks[i]);
            if (!found || a != msg.sender) revert NotPublisher(rungTracks[i]);
        }

        // (d) anti-squat fee, collected only after the world is proven valid.
        require(cdt.transferFrom(msg.sender, revDistributor, REGISTER_CDT_FEE), "cdt");

        worldId = ++worldCount;
        World storage wl = worlds[worldId];
        wl.creator = msg.sender;
        wl.rungTracks = rungTracks;
        wl.trialTrack = trialTrack;
        wl.barX10 = barX10;
        wl.dnf = dnf;
        wl.maxTicks = maxTicks;
        wl.trialPublishedAt = trialPublishedAt;
        wl.registeredAt = uint64(block.timestamp);
        wl.exists = true;
        wl.name = name;
        emit WorldRegistered(worldId, msg.sender, name, rl, trialTrack);
    }

    // ---------------------------------------------------------------- views
    /// The full world bundle, for WorldCampaign-style consumers to run
    /// raise/Trial flows against community worlds. `barX10`/`dnf`/`maxTicks` map
    /// 1:1 onto WorldCampaign.World.trialBarX10 / trialDnf / trialMaxTicks.
    function worldSpec(uint32 worldId)
        external
        view
        returns (
            address creator,
            uint256[] memory rungTracks,
            uint256 trialTrack,
            uint32 barX10,
            uint16 dnf,
            uint16 maxTicks,
            uint64 registeredAt,
            string memory name
        )
    {
        World storage wl = worlds[worldId];
        if (!wl.exists) revert NoWorld();
        return (
            wl.creator,
            wl.rungTracks,
            wl.trialTrack,
            wl.barX10,
            wl.dnf,
            wl.maxTicks,
            wl.registeredAt,
            wl.name
        );
    }

    /// Trial-integrity DISCLOSURE (lazily computed). `warn` is TRUE when the
    /// trial track was published on an EARLIER day than the world registration,
    /// signalling the creator had at least a full-day window to pre-train pets on
    /// the public trial layout before locking the world in — the certification-
    /// gameability signal available without on-chain generators (see the header
    /// for the v2 generator-based fix). Same-day publication (warn == false)
    /// minimizes, but does not eliminate, that window. The raw timestamps are
    /// returned so UIs can render the exact gap and cross-reference the trial
    /// track's on-chain race history.
    function creatorAdvantageWarning(uint32 worldId)
        external
        view
        returns (bool warn, uint64 trialPublishedAt, uint64 registeredAt)
    {
        World storage wl = worlds[worldId];
        if (!wl.exists) revert NoWorld();
        trialPublishedAt = wl.trialPublishedAt;
        registeredAt = wl.registeredAt;
        // Day buckets match Workshop.today() (block.timestamp / 1 days).
        warn = (trialPublishedAt / 1 days) < (registeredAt / 1 days);
    }

    /// The trial trackId alone, for UIs that only need the history-inspection
    /// handle from the disclosure (see creatorAdvantageWarning).
    function trialTrackOf(uint32 worldId) external view returns (uint256) {
        World storage wl = worlds[worldId];
        if (!wl.exists) revert NoWorld();
        return wl.trialTrack;
    }
}
