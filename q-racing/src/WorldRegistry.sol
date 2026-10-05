// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Workshop} from "./Workshop.sol";
import {QRaceEngine} from "./QRaceEngine.sol";
import {TileTable} from "./TileTable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {DailyMazeSpec, DailyMazeLib, DG_NONE, DG_WORLD, DG_BRAIN} from "./DailyMazeSpec.sol";
import {CurriculumGate, ICurriculumArm} from "./CurriculumGate.sol";

// ── ModeSpec value constants (SINGLE SOURCE, file-level) ─────────────────────
// These are file-level so BOTH WorldRegistry (which re-exposes them as public
// constant getters, API unchanged) and ModeSpecLib (the shared validation gate)
// read the SAME values with plain unqualified access — a contract's `public
// constant` is NOT reachable as `WorldRegistry.X` from a library, so hoisting the
// values here is what keeps the two registration surfaces from drifting.
uint8   constant MS_WIN_FINISH_ORDER = 0; // racing (row zero); default/legacy
uint8   constant MS_WIN_ELIMINATION  = 1; // deathmatch: last car alive
uint8   constant MS_WIN_EVENT_COUNT  = 2; // most events at maxTicks (harvest/deliver)
uint8   constant MS_EV_DELIVER       = 3; // EVENT class EV_DELIVER (CARRY v1)
uint8   constant MS_MAX_EVENT_CLASS  = 3; // bound on a declared winEventClass (EV_SMASH..EV_DELIVER)
uint8   constant MS_MAX_CAR_HP       = 128;
int16   constant MS_MAX_EVENT_REWARD = 1024;
uint8   constant MS_MAX_RIPEN_TICKS  = 64;
uint256 constant MS_MAX_CUSTOM_TILE_CLASSES = 4;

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
/// ── No registration fee (OWNER RULING 2026-09-06) ──────────────────────────
///         The flat 5-CDT registration fee is REMOVED (research/l2-rules-as-data.md
///         "OWNER RULINGS (2026-09-06)", ruling 2: no world fees). Creator revenue
///         is a WAGER RAKE instead (~3% of any wager/tournament pot, split evenly
///         world-creator / race-creator; creatorless content routes its share to
///         the protocol RevenueDistributor) — earned by the separate wager-escrow
///         lane, NOT charged here. Anti-squat no longer relies on a fee: the
///         Workshop publish gates ALREADY throttle spam — every rung and the trial
///         must be published BY msg.sender through Workshop, which enforces a
///         daily-publish cap, a size ceiling, and structural + learnability
///         validation per track. A squatter must first pay those gates (real
///         compute + the daily cap) for EVERY track in a world, so registration is
///         gated on genuine authored content, not a token transfer.
///         The `cdt` / `revDistributor` immutables are RETAINED (constructor
///         unchanged) so the deploy scripts keep compiling and so the wager lane
///         has the canonical creatorless-rake sink to read; neither is charged by
///         registration anymore.
///
/// ── Creator ModeSpec (L2 step 4) ───────────────────────────────────────────
///         A world MAY register an immutable, WORLD-LEVEL ModeSpec (registerModeWorld)
///         selecting one of the three shipped win conditions (FINISH_ORDER |
///         ELIMINATION | EVENT_COUNT), car HP, bounded event rewards (smash/hit/
///         harvest), the harvest ripen timer, and the ≤4 custom tile classes the
///         world's tracks use. World-level (not per-rung) is the faithful shape: a
///         world is ONE certification curriculum — every rung trains the same mode
///         the trial certifies, so a per-rung mode would be incoherent (you cannot
///         certify ELIMINATION at a trial whose rungs taught FINISH_ORDER). The
///         spec is validated at registration against the law-of-verbs gate
///         (TileTable.registerableClass: every declared class must bind to a real
///         affordance or be a launch-enabled reserved class) and bounded ranges,
///         then frozen (no setter — registration is once, immutability is by
///         construction, which the wager lane relies on for pot integrity). A world
///         registered via plain registerWorld() has NO ModeSpec (hasMode false):
///         its ModeSpec reads all-zero = FINISH_ORDER racing, byte-exact legacy.
///
/// ── Open-curriculum worlds: the INVERTED GHOST toggle (2026-09-27) ─────────
///         Owner framing: "IG challenges should just be a toggle for worlds — you
///         either submit a ghost or tracks." So a world is ALWAYS (curriculum +
///         trial), and the toggle is WHO supplies the curriculum:
///           - a NORMAL world (registerWorld / registerModeWorld): the creator
///             supplies both the rung tracks and the trial;
///           - an OPEN world (registerOpenWorld / registerOpenModeWorld): the
///             creator supplies ONLY the trial side (trial track + Trial spec +
///             ModeSpec) and leaves the curriculum OPEN (zero rungs). The
///             challenge (GhostSpec: what the trial races against — TIME_BAR
///             live; SCRIPTED / BRAIN gated), its bud-fee-funded pot and its
///             scoring are posted against the open worldId in
///             src/InvertedGhost.sol;
///           - an ENTRY world (registerEntryWorld): anyone supplies a curriculum
///             (their OWN Workshop tracks, same publisherOf gate, or public
///             FamilyTracks draws) AND ITS PROBE GATE (mandatory, armed in
///             the same tx — owner ruling 2026-10-04) against an open world. Entries are track
///             cohorts for beating the IG: they carry NO dailies of their own —
///             the open world's terms + pot serve every entry (dailiesWorld,
///             owner ruling 2026-10-03). The entry INHERITS the parent's trial track, Trial spec and
///             ModeSpec verbatim — it is an ordinary playable world whose trial is
///             the parent's ghost, so winning curricula remain ordinary worlds
///             after the challenge ends.
///         ONE source of truth for "what is a world": every world kind lives in
///         this registry (worldKind(worldId) reads the toggle); consumers
///         (src/CommunityCampaign.sol) resolve an entry's trial via parentWorld.
///         These are ADDITIVE surfaces: normal-world registration, storage layout
///         of the existing fields, and every existing view are unchanged (an open
///         world's worldSpec simply returns an empty rung array).
/// FamilyTracks' draw check (src/FamilyTracks.sol): public family draws may be rungs.
interface IFamilyDraws {
    function isDraw(uint256 trackId) external view returns (bool);
}

contract WorldRegistry {
    using TileTable for uint8;
    // --- constants ----------------------------------------------------------
    /// Rung-count bounds: a world needs at least one curriculum rung, and the
    /// evolution-tree curriculum ladder is bounded (movement-curriculum.md M0-M7
    /// pattern; owner-ruled ladders stay short). 12 is a generous ceiling.
    uint256 public constant MIN_RUNGS = 1;
    uint256 public constant MAX_RUNGS = 12;

    // --- ModeSpec win conditions (mirror QRaceEngine's three shipped values) --
    // NB these are LITERALS, not `= MS_...` aliases: an external caller reads them
    // as `WorldRegistry.WIN_EVENT_COUNT` (the app / wager lane / world-builder do),
    // and Solidity only resolves `ContractName.CONSTANT` when the constant folds to
    // a compile-time literal — an alias to a file-level constant does NOT. The
    // file-level MS_* twins carry the SAME values for ModeSpecLib (a library cannot
    // read a contract's constants at all); keep the two in lockstep.
    uint8 public constant WIN_FINISH_ORDER = 0; // == MS_WIN_FINISH_ORDER; racing (row zero); default/legacy
    uint8 public constant WIN_ELIMINATION = 1;  // == MS_WIN_ELIMINATION; deathmatch: last car alive
    uint8 public constant WIN_EVENT_COUNT = 2;  // == MS_WIN_EVENT_COUNT; most events at maxTicks (harvest/deliver)

    // --- ModeSpec EVENT classes (mirror QRaceEngine's EV_* event-class enum) ---
    /// The tallied EVENT_COUNT class (spec.winEventClass) indexes a SEPARATE enum
    /// from the win-condition selectors above: EV_SMASH 0 / EV_HIT 1 / EV_HARVEST 2
    /// / EV_DELIVER 3 (CARRY v1). MAX_EVENT_CLASS is the bound on a declared event
    /// class — it must NOT be conflated with WIN_EVENT_COUNT (a win-condition value
    /// == 2), which would wrongly reject EV_DELIVER. Literals for the same
    /// ContractName.CONSTANT reason as the win conditions above.
    uint8 public constant EV_DELIVER = 3;      // == MS_EV_DELIVER
    uint8 public constant MAX_EVENT_CLASS = 3; // == MS_MAX_EVENT_CLASS

    // --- ModeSpec bounds (the wager-integrity value gate) --------------------
    /// CAR/ENTITY PARAMS: an ELIMINATION world needs a positive starting HP. The
    /// ceiling admits every shipped playable value (small-box duels ran hp 40-64;
    /// deathmatch practice used 100) with generous head-room; the raw field is a
    /// uint8, so this bounds real gameplay, not overflow.
    uint8 public constant MAX_CAR_HP = 128;    // == MS_MAX_CAR_HP
    /// EVENT-REWARD magnitude bound. Rewards are plain int16 point values folded
    /// per-tick into a car's step reward (shipped: crate 8, hit 8, harvest 25);
    /// ±1024 is ~40x the largest shipped value and keeps a summed-over-ticks fold
    /// far from int overflow while leaving creators wide shaping latitude.
    int16 public constant MAX_EVENT_REWARD = 1024; // == MS_MAX_EVENT_REWARD
    /// Harvest TIMER bound (tended -> ripe delay). Shipped Farm2Sim used 2, the
    /// engine default is 3; 64 caps a pathological ripen against typical tick
    /// budgets. 0 is allowed and maps to the engine default.
    uint8 public constant MAX_RIPEN_TICKS = 64; // == MS_MAX_RIPEN_TICKS
    /// Distinct custom tile classes per world (research/l2-rules-as-data.md wager
    /// integrity: "3-4 custom tile classes/world"). Bounds the perceptual load a
    /// single world places on a pet's sense bus.
    uint256 public constant MAX_CUSTOM_TILE_CLASSES = 4; // == MS_MAX_CUSTOM_TILE_CLASSES

    // --- wiring -------------------------------------------------------------
    Workshop public immutable workshop;
    IERC20 public immutable cdt;
    address public immutable revDistributor;
    address public immutable deployer;
    /// FAMILY RUNGS (owner ruling 2026-10-03 B; src/FamilyTracks.sol): a rung
    /// may be a built-in family DRAW instead of the registrant's own Workshop
    /// track — public content (no author), so the publisher gate accepts it.
    /// SET-ONCE by the deployer; until set only Workshop rungs register.
    IFamilyDraws public familyTracks;
    /// SET-ONCE by the deployer: the curriculum-gate arming hook
    /// (CommunityCampaign.armAtRegistration), called inside a world's
    /// registration tx. Until set, entry worlds (gate mandatory) and gated
    /// normal worlds cannot register.
    ICurriculumArm public curriculumArm;

    // --- creator ModeSpec (L2 step 4) ---------------------------------------
    /// The world-level, creator-supplied, immutable game-mode configuration. Maps
    /// 1:1 onto the RaceCfg mode fields QRaceEngine.buildMode consumes (see
    /// ModeCfgLib.applyMode below) so a consumer is a one-line field copy. Every
    /// field zero == FINISH_ORDER racing == byte-exact legacy, which is exactly
    /// what a plain (registerWorld) world stores.
    struct ModeSpec {
        uint8 winCondition;   // WIN_FINISH_ORDER | WIN_ELIMINATION | WIN_EVENT_COUNT
        uint8 carHp;          // ELIMINATION starting HP/car (-> cfg.dmHp)
        int16 smashReward;    // EV_SMASH reward   (-> cfg.crateReward)
        bool  smashTeam;      // EV_SMASH payee TEAM vs ACTOR (-> cfg.crateRewardTeam)
        int16 hitReward;      // EV_HIT reward     (-> cfg.hitReward)
        int16 hitPenalty;     // dodge defensive credit (-> cfg.hitPenalty)
        int16 harvestReward;  // EV_HARVEST reward (-> cfg.harvestReward)
        bool  harvestTeam;    // EV_HARVEST payee TEAM vs ACTOR (-> cfg.harvestRewardTeam)
        uint8 ripenTicks;     // harvest ripen TIMER (-> cfg.ripenTicks; 0 = engine default)
        uint8 winEventClass;  // EVENT_COUNT tallied class (-> cfg.winEventClass)
        bool  winEventTeam;   // EVENT_COUNT team-sum vs per-car (-> cfg.winEventTeam)
        bytes tileClasses;    // the distinct custom tile-class bytes the world uses (<= 4)
        // CARRY v1 (L2 step 4 extension, research/verb-frontier.md): the pickup/
        // deliver verb, mode-gated. Appended at the END so the legacy field layout
        // above is untouched (an all-zero spec still reads FINISH_ORDER racing).
        bool  carryEnabled;   // arms the pickup/drop CONTACT machinery (-> cfg.carryEnabled)
        int16 deliverReward;  // EV_DELIVER reward   (-> cfg.deliverReward; ±MAX_EVENT_REWARD)
        bool  deliverTeam;    // EV_DELIVER payee TEAM vs ACTOR (-> cfg.deliverRewardTeam)
        // RULES PIN (research/rules-modules.md §7.1): the QRaceEngine rules-module
        // version this world's races run under, frozen with the rest of the spec.
        // 0 == version 1 (QRulesV1, today's rules) — every existing world, byte-
        // exact. A pinned version must exist in the engine's registry at
        // registration. Consumers bind the world's buds/clones to it
        // (engine.bindRules) and race them with runRaceRules; entry worlds inherit
        // it with the parent's spec. Appended LAST (layout of the fields above is
        // untouched).
        uint16 rulesVersion;
    }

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
        bool hasMode;           // L2 step 4: true iff registered via registerModeWorld
        ModeSpec mode;          // L2 step 4: the creator game mode (all-zero if !hasMode)
        string name;
        // Inverted-Ghost toggle (appended; see header). openCurriculum: trial-only
        // world, zero rungs, curriculum supplied by entry worlds. parentWorld: for
        // an ENTRY world, the open world whose trial it inherits (0 otherwise).
        bool openCurriculum;
        uint32 parentWorld;
    }

    uint32 public worldCount;
    mapping(uint32 => World) internal worlds;

    // --- community DAILIES terms (owner ruling 2026-09-28) -------------------
    /// Chosen at world CREATION, immutable (registerWorldFull /
    /// registerOpenWorldFull). ENTRY worlds have NO terms of their own (owner
    /// ruling 2026-10-03: entries are track cohorts for beating the IG): an
    /// OPEN world's terms are the CHALLENGE daily, shared by every entry
    /// (dailiesWorld(entry) == the open world; maze required). Consumed by
    /// CommunityLoops (the fee split, the permissionlessly fundable pot, the
    /// daily race payout) and InvertedGhost (every entry's bud fees go to the
    /// IG winner pot while the IG is live, to the open world's challenge-daily
    /// pot once it is won). The pot is funded only by bud fees and deposits —
    /// nothing is ever minted.
    ///   ownerFeeBps accrues to the world's creator (the IG POSTER for an open
    ///               world).
    ///   budFee      per bud, in the fee asset (0 = free buds; deposits only)
    ///   ownerFeeBps the world creator's share of each bud fee (<= 100%)
    ///   payout      per achiever = min(pool * claimBps / BPS, claimCap (0 = no
    ///               absolute cap), day's budget left); the day's budget =
    ///               pool * budgetBps / BPS, fixed at the day's first achiever
    ///               (the 2026-09-27 formula is claimBps 100, claimCap = budFee,
    ///               budgetBps 1_000)
    struct DailiesTerms {
        bool enabled;
        uint8 feeAsset;     // 0 CDT | 1 BYTES
        uint256 budFee;
        uint16 ownerFeeBps;
        uint16 claimBps;    // 1..budgetBps
        uint256 claimCap;
        uint16 budgetBps;   // 1..10_000
        // --- daily RACE (dailies v2, appended 2026-09-28; research/inverted-ghost.md §9)
        //   maze         today's track: a fresh maze per day in the world's style
        //                (WorldDailyMaze; DailyMazeLib-validated, every placed
        //                class DECLARED in the world's ModeSpec.tileClasses);
        //                w == 0 keeps the legacy rung rotation
        //   ghostKind    DG_NONE (solo) | DG_WORLD (IG ENTRY worlds: the open
        //                world's posted BRAIN ghost) | DG_BRAIN (a creator bud snapshot, taken
        //                once via CommunityLoops.snapshotDailyGhost). No SCRIPTED:
        //                scripts are track-specific (DailyMazeLib header)
        //   ghostMultBps the ghost tier = the base formula (slice AND claimCap)
        //                x ghostMultBps / BPS, in total; 10_001..30_000 with a
        //                ghost, 0 without
        DailyMazeSpec maze;
        uint8 ghostKind;
        uint16 ghostMultBps;
        // --- creator options (appended 2026-09-29; research/inverted-ghost.md §9.2)
        //   targetMultBps TIME TARGET: the daily only counts (base tier) if the bud
        //                finishes within targetMultBps x the day's track optimal
        //                time (CampaignLib.optimalTicks); 0 = off, else
        //                10_000..50_000. Racing worlds only (EVENT_COUNT: BadDailies)
        //   lbShareBps / lbTopN  LEADERBOARD add-on (ON TOP of the flat daily,
        //                never replacing it): lbShareBps (1..5_000) of the day's
        //                budget is reserved for the day's top lbTopN (1..10) best
        //                times, pulled after the day closes; both 0 = off
        uint16 targetMultBps;
        uint16 lbShareBps;
        uint8 lbTopN;
    }
    mapping(uint32 => DailiesTerms) internal dailies;

    // --- errors -------------------------------------------------------------
    error BadRungCount(uint256 got);          // outside [MIN_RUNGS, MAX_RUNGS]
    error TrialInRungs();                      // trial track appears among rungs
    error BadTrialSpec();                      // barX10 or dnf is zero
    error NotPublisher(uint256 trackId);       // track not published by msg.sender
    error NoWorld();                           // worldId does not exist
    // --- ModeSpec validation (L2 step 4) ------------------------------------
    error BadWinCondition(uint8 got);          // winCondition outside {0,1,2}
    error BadCarHp(uint8 got);                 // ELIMINATION needs 1..MAX_CAR_HP; else must be 0
    error BadReward(int16 got);                // |reward| exceeds MAX_EVENT_REWARD
    error BadRipenTicks(uint8 got);            // ripenTicks exceeds MAX_RIPEN_TICKS
    error BadEventCount();                     // EVENT_COUNT config inconsistent
    error TooManyTileClasses(uint256 got);     // more than MAX_CUSTOM_TILE_CLASSES declared
    error UnboundTileClass(uint8 b);           // declared class has no affordance binding
    error DuplicateTileClass(uint8 b);         // same class byte declared twice
    error CarryRequired();                     // EV_DELIVER win / deliverReward needs carryEnabled
    // --- Inverted-Ghost toggle ----------------------------------------------
    error NotOpenWorld();                      // registerEntryWorld parent is not an open world
    // --- dailies terms --------------------------------------------------------
    error BadDailies();                        // DailiesTerms out of range (see DailiesTerms)
    error NotDeployer();                       // setFamilyTracks / setCurriculumArm: deployer-only, set-once
    error BadCurriculum();                     // entry without a gate / families without a gate / no arming hook

    // --- events -------------------------------------------------------------
    event WorldRegistered(
        uint32 indexed worldId,
        address indexed creator,
        string name,
        uint256 rungs,
        uint256 trialTrack
    );
    /// L2 step 4: emitted alongside WorldRegistered when a world carries a
    /// creator ModeSpec, so indexers/the wager lane can filter mode worlds.
    event WorldModeRegistered(uint32 indexed worldId, uint8 winCondition, uint256 tileClasses);
    /// Inverted-Ghost toggle: an open (trial-only) world was registered.
    event OpenWorldRegistered(uint32 indexed worldId, address indexed creator, uint256 trialTrack);
    /// Community dailies terms fixed at creation (see DailiesTerms).
    event DailiesSet(uint32 indexed worldId, uint8 feeAsset, uint256 budFee, uint16 ownerFeeBps);
    /// An entry (curriculum) world was registered against open world `openWorldId`.
    event EntryWorldRegistered(uint32 indexed worldId, uint32 indexed openWorldId, address indexed creator, uint256 rungs);

    constructor(Workshop _workshop, IERC20 _cdt, address _revDistributor) {
        workshop = _workshop;
        cdt = _cdt;
        revDistributor = _revDistributor;
        deployer = msg.sender;
    }

    /// Wire the FamilyTracks draw registry (set-once, deployer).
    function setFamilyTracks(IFamilyDraws f) external {
        if (msg.sender != deployer || address(familyTracks) != address(0)) revert NotDeployer();
        familyTracks = f;
    }

    /// Wire the curriculum-gate arming hook (set-once, deployer).
    function setCurriculumArm(ICurriculumArm a) external {
        if (msg.sender != deployer || address(curriculumArm) != address(0)) revert NotDeployer();
        curriculumArm = a;
    }

    /// Arm `worldId`'s probe gate in THIS tx (owner ruling 2026-10-04). An
    /// ungated curriculum (probeRaces 0) must name no families; `required`
    /// (entry worlds) rejects it outright.
    function _arm(uint32 worldId, uint16[] calldata families, CurriculumGate calldata g, bool required) internal {
        if (g.probeRaces == 0) {
            if (required || families.length != 0) revert BadCurriculum();
            return;
        }
        if (address(curriculumArm) == address(0)) revert BadCurriculum();
        curriculumArm.armAtRegistration(worldId, families, g);
    }

    /// The rung PUBLISHER gate: the registrant's own Workshop track, or a public
    /// FamilyTracks draw (no author; owner ruling 2026-10-03 B).
    function _checkRung(uint256 trackId) internal view {
        (address a,, bool found) = workshop.publisherOf(trackId);
        if (found ? a != msg.sender : (address(familyTracks) == address(0) || !familyTracks.isDraw(trackId))) {
            revert NotPublisher(trackId);
        }
    }

    // ------------------------------------------------------------- register
    /// Permissionless RACING world registration (no ModeSpec — FINISH_ORDER, the
    /// legacy default). Integrity gates:
    ///   (a) every rung track and the trial track must be Workshop-published by
    ///       msg.sender (Workshop.publisherOf) — this IS the anti-squat gate now
    ///       (each track already paid the Workshop daily-cap + validation); a
    ///       RUNG may instead be a public FamilyTracks draw (2026-10-03 B);
    ///   (b) the trial track must not appear among the rungs (certification is
    ///       TRANSFER to never-trained content by construction);
    ///   (c) rung count in [MIN_RUNGS, MAX_RUNGS].
    /// No CDT fee is charged (OWNER RULING 2026-09-06). Records the trial track's
    /// publish time for the creator-advantage freshness disclosure.
    function registerWorld(
        uint256[] calldata rungTracks,
        uint256 trialTrack,
        uint32 barX10,
        uint16 dnf,
        uint16 maxTicks,
        string calldata name
    ) external returns (uint32 worldId) {
        // A plain racing world stores an all-zero ModeSpec (== FINISH_ORDER,
        // byte-exact legacy) and hasMode == false.
        ModeSpec memory none;
        return _register(rungTracks, trialTrack, barX10, dnf, maxTicks, name, none, false);
    }

    /// Permissionless world registration WITH a creator ModeSpec (L2 step 4). Same
    /// (a)/(b)/(c) integrity gates as registerWorld, plus the ModeSpec is validated
    /// (see ModeSpecLib.validate: the law-of-verbs tile-class gate + bounded values +
    /// winCondition ∈ {0,1,2}) and frozen immutably against the world. No fee. The
    /// validation lives in ModeSpecLib so WorldCampaign shares the SAME gate (one
    /// source of truth — no drift between the two registration surfaces).
    function registerModeWorld(
        uint256[] calldata rungTracks,
        uint256 trialTrack,
        uint32 barX10,
        uint16 dnf,
        uint16 maxTicks,
        string calldata name,
        ModeSpec calldata spec
    ) external returns (uint32 worldId) {
        ModeSpecLib.validate(spec, maxTicks);
        _checkRules(spec.rulesVersion);
        return _register(rungTracks, trialTrack, barX10, dnf, maxTicks, name, spec, true);
    }

    /// Shared registration core. `hasMode` distinguishes a mode world from a plain
    /// racing world; `spec` is already validated by the caller when hasMode.
    function _register(
        uint256[] calldata rungTracks,
        uint256 trialTrack,
        uint32 barX10,
        uint16 dnf,
        uint16 maxTicks,
        string calldata name,
        ModeSpec memory spec,
        bool hasMode
    ) internal returns (uint32 worldId) {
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
        for (uint256 i; i < rl; i++) _checkRung(rungTracks[i]);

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
        if (hasMode) {
            wl.hasMode = true;
            wl.mode = spec; // frozen: no setter exists, so this is immutable
            emit WorldModeRegistered(worldId, spec.winCondition, spec.tileClasses.length);
        }
        emit WorldRegistered(worldId, msg.sender, name, rl, trialTrack);
    }

    /// A normal world with a ModeSpec (all-zero = FINISH_ORDER racing; carries
    /// the rules pin), its community-dailies terms, both immutable, AND its
    /// OPTIONAL probe-gated curriculum (`families` = per-rung probe sources,
    /// `g` = gate settings; g.probeRaces 0 + no families = ungated), armed in
    /// THIS tx (CommunityCampaign.armAtRegistration; owner ruling 2026-10-04 —
    /// there is no separate arm tx to front-run).
    function registerWorldFull(
        uint256[] calldata rungTracks,
        uint256 trialTrack,
        uint32 barX10,
        uint16 dnf,
        uint16 maxTicks,
        string calldata name,
        ModeSpec calldata spec,
        DailiesTerms calldata d,
        uint16[] calldata families,
        CurriculumGate calldata g
    ) external returns (uint32 worldId) {
        ModeSpecLib.validate(spec, maxTicks);
        _checkRules(spec.rulesVersion);
        worldId = _register(rungTracks, trialTrack, barX10, dnf, maxTicks, name, spec, true);
        _setDailies(worldId, d);
        _arm(worldId, families, g, false);
    }

    /// An open (Inverted-Ghost) world with a ModeSpec and its CHALLENGE DAILY
    /// terms (owner ruling 2026-09-29; research/inverted-ghost.md §9.2): the
    /// open world's daily is shared across the challenge — claimed with a bud
    /// from ANY entry of this world (CommunityLoops.claimChallengeDaily) — and
    /// races a daily maze in the challenge's style (maze REQUIRED: an open
    /// world has no rungs to fall back on). Its pot takes deposits and, once
    /// the IG is WON, every entry bud's fee (budFee: ownerFeeBps to the poster,
    /// the rest to the pot — owner ruling 2026-10-03; while the IG is live
    /// entry bud fees fund the winner pot). Disabled terms = no challenge daily.
    function registerOpenWorldFull(
        uint256 trialTrack,
        uint32 barX10,
        uint16 dnf,
        uint16 maxTicks,
        string calldata name,
        ModeSpec calldata spec,
        DailiesTerms calldata d
    ) external returns (uint32 worldId) {
        ModeSpecLib.validate(spec, maxTicks);
        _checkRules(spec.rulesVersion);
        worldId = _registerOpen(trialTrack, barX10, dnf, maxTicks, name, spec, true);
        _setDailies(worldId, d);
    }

    function _setDailies(uint32 worldId, DailiesTerms calldata d) internal {
        if (!d.enabled) return; // disabled terms are stored as all-zero
        if (
            d.feeAsset > 1 || d.ownerFeeBps > 10_000 || d.budgetBps == 0 || d.budgetBps > 10_000 || d.claimBps == 0
                || d.claimBps > d.budgetBps
        ) revert BadDailies();
        _checkDailyRace(worldId, d);
        dailies[worldId] = d;
        emit DailiesSet(worldId, d.feeAsset, d.budFee, d.ownerFeeBps);
    }

    /// Dailies v2 race terms (see DailiesTerms): ghost kind + tier multiple,
    /// and the maze spec against the world's own ModeSpec (declared classes).
    function _checkDailyRace(uint32 worldId, DailiesTerms calldata d) internal view {
        World storage wl = worlds[worldId];
        if (d.ghostKind > DG_BRAIN) revert BadDailies();
        if (d.ghostKind == DG_NONE ? d.ghostMultBps != 0 : (d.ghostMultBps <= 10_000 || d.ghostMultBps > 30_000)) {
            revert BadDailies();
        }
        // DG_WORLD races the IG's posted ghost: an OPEN world's own (the
        // challenge daily; entries carry no terms since 2026-10-03)
        bool open = wl.openCurriculum;
        if (d.ghostKind == DG_WORLD && !open) revert BadDailies();
        // challenge daily: maze required (no rungs to fall back on). Its bud fee
        // is charged on every entry bud once the IG is won (InvertedGhost.onBud;
        // owner ruling 2026-10-03), the owner share accruing to the poster.
        if (open && d.maze.w == 0) revert BadDailies();
        if (!DailyMazeLib.validate(d.maze, wl.mode.winCondition, wl.mode.winEventClass, wl.mode.carryEnabled, wl.mode.tileClasses, true)) {
            revert BadDailies();
        }
        // creator options: time target (racing worlds only) + leaderboard add-on
        // (both rank finish TIMES: an EVENT_COUNT race runs to maxTicks)
        bool ev = wl.mode.winCondition == MS_WIN_EVENT_COUNT;
        if (d.targetMultBps != 0 && (d.targetMultBps < 10_000 || d.targetMultBps > 50_000 || ev)) revert BadDailies();
        if ((d.lbShareBps == 0) != (d.lbTopN == 0) || d.lbShareBps > 5_000 || d.lbTopN > 10 || (ev && d.lbTopN != 0)) {
            revert BadDailies();
        }
    }

    /// The world whose dailies terms + pot apply to `worldId`: itself, except
    /// an ENTRY world, which resolves to its OPEN world (owner ruling
    /// 2026-10-03: entries are track cohorts for beating the IG and have no
    /// dailies of their own — every entry bud's post-win fee, deposit and
    /// daily claim goes to the IG world's challenge daily). Consumers resolve
    /// through this one function.
    function dailiesWorld(uint32 worldId) public view returns (uint32) {
        World storage wl = worlds[worldId];
        if (!wl.exists) revert NoWorld();
        return wl.parentWorld != 0 ? wl.parentWorld : worldId;
    }

    /// The dailies terms of `worldId` (all-zero / disabled if none).
    function dailiesOf(uint32 worldId) external view returns (DailiesTerms memory) {
        return dailies[dailiesWorld(worldId)];
    }

    // ------------------------------------------- open / entry worlds (IG toggle)
    /// Register an OPEN world: the trial side only (trial track + Trial spec), no
    /// ModeSpec (FINISH_ORDER racing). The curriculum is left open for entry
    /// worlds. Same publisher gate on the trial track and same Trial-spec sanity
    /// as _register; there are no rungs, so no rung-count or trial-in-rungs check
    /// applies here (it is enforced per ENTRY, against the inherited trial).
    function registerOpenWorld(uint256 trialTrack, uint32 barX10, uint16 dnf, uint16 maxTicks, string calldata name)
        external
        returns (uint32 worldId)
    {
        ModeSpec memory none;
        return _registerOpen(trialTrack, barX10, dnf, maxTicks, name, none, false);
    }

    /// registerOpenWorld WITH a creator ModeSpec (validated by the same
    /// ModeSpecLib gate as registerModeWorld). Entries inherit it verbatim.
    function registerOpenModeWorld(
        uint256 trialTrack,
        uint32 barX10,
        uint16 dnf,
        uint16 maxTicks,
        string calldata name,
        ModeSpec calldata spec
    ) external returns (uint32 worldId) {
        ModeSpecLib.validate(spec, maxTicks);
        _checkRules(spec.rulesVersion);
        return _registerOpen(trialTrack, barX10, dnf, maxTicks, name, spec, true);
    }

    function _registerOpen(
        uint256 trialTrack,
        uint32 barX10,
        uint16 dnf,
        uint16 maxTicks,
        string calldata name,
        ModeSpec memory spec,
        bool hasMode
    ) internal returns (uint32 worldId) {
        if (barX10 == 0 || dnf == 0) revert BadTrialSpec();
        (address trialAuthor, uint64 trialPublishedAt, bool trialFound) = workshop.publisherOf(trialTrack);
        if (!trialFound || trialAuthor != msg.sender) revert NotPublisher(trialTrack);

        worldId = ++worldCount;
        World storage wl = worlds[worldId];
        wl.creator = msg.sender;
        wl.trialTrack = trialTrack;
        wl.barX10 = barX10;
        wl.dnf = dnf;
        wl.maxTicks = maxTicks;
        wl.trialPublishedAt = trialPublishedAt;
        wl.registeredAt = uint64(block.timestamp);
        wl.exists = true;
        wl.name = name;
        wl.openCurriculum = true;
        if (hasMode) {
            wl.hasMode = true;
            wl.mode = spec;
            emit WorldModeRegistered(worldId, spec.winCondition, spec.tileClasses.length);
        }
        emit WorldRegistered(worldId, msg.sender, name, 0, trialTrack);
        emit OpenWorldRegistered(worldId, msg.sender, trialTrack);
    }

    /// Register an ENTRY world: msg.sender's curriculum against an open world.
    /// Integrity gates (the normal-world gates, applied against the INHERITED
    /// trial): rung count in [MIN_RUNGS, MAX_RUNGS]; the parent's trial track is
    /// not a rung (TrialInRungs — the curriculum author cannot train on the exact
    /// trial track id); every rung Workshop-published BY msg.sender or a public
    /// FamilyTracks draw (NotPublisher — an entry cannot reuse another
    /// entrant's Workshop tracks by id). Byte-identical
    /// COPIES of the trial or of another entry's tracks (a new id, same content)
    /// are caught at challenge enrolment (InvertedGhost.enroll), which owns the
    /// per-challenge content ledger. The entry inherits trial track, Trial spec,
    /// ModeSpec and the trial publish time from the parent — verbatim, frozen.
    /// It has NO dailies of its own: an entry is a track cohort for beating the
    /// IG, so its dailies world is the open world (dailiesWorld; owner ruling
    /// 2026-10-03 — registerEntryWorldFull and per-entry terms are gone).
    /// THE PROBE GATE IS MANDATORY (owner ruling 2026-10-04): `families` (per-
    /// rung probe sources) and `g` (probeRaces >= 1) are armed in THIS tx
    /// (CommunityCampaign.armAtRegistration), so an ungated entry cannot exist
    /// and nobody can train on the entry before its gate is armed.
    function registerEntryWorld(
        uint32 openWorldId,
        uint256[] calldata rungTracks,
        string calldata name,
        uint16[] calldata families,
        CurriculumGate calldata g
    ) external returns (uint32 worldId) {
        World storage p = worlds[openWorldId];
        if (!p.exists) revert NoWorld();
        if (!p.openCurriculum) revert NotOpenWorld();
        uint256 rl = rungTracks.length;
        if (rl < MIN_RUNGS || rl > MAX_RUNGS) revert BadRungCount(rl);
        uint256 trialTrack = p.trialTrack;
        for (uint256 i; i < rl; i++) {
            if (rungTracks[i] == trialTrack) revert TrialInRungs();
        }
        for (uint256 i; i < rl; i++) _checkRung(rungTracks[i]);

        worldId = ++worldCount;
        World storage wl = worlds[worldId];
        wl.creator = msg.sender;
        wl.rungTracks = rungTracks;
        wl.trialTrack = trialTrack;
        wl.barX10 = p.barX10;
        wl.dnf = p.dnf;
        wl.maxTicks = p.maxTicks;
        wl.trialPublishedAt = p.trialPublishedAt;
        wl.registeredAt = uint64(block.timestamp);
        wl.exists = true;
        wl.name = name;
        wl.parentWorld = openWorldId;
        if (p.hasMode) {
            wl.hasMode = true;
            wl.mode = p.mode;
            emit WorldModeRegistered(worldId, p.mode.winCondition, p.mode.tileClasses.length);
        }
        emit WorldRegistered(worldId, msg.sender, name, rl, trialTrack);
        emit EntryWorldRegistered(worldId, openWorldId, msg.sender, rl);
        _arm(worldId, families, g, true);
    }

    /// A pinned rules version must be registered in the engine (the registry is
    /// append-only, so a version that exists now exists forever). 0/1 = v1.
    function _checkRules(uint16 v) internal view {
        if (v > 1) workshop.engine().rulesModule(v); // reverts UnknownRules
    }

    /// The rules-module version a world's races run under (its ModeSpec pin; 1
    /// for every world that pinned nothing). Entry worlds report the parent's.
    function worldRules(uint32 worldId) external view returns (uint16 v) {
        World storage wl = worlds[worldId];
        if (!wl.exists) revert NoWorld();
        v = wl.mode.rulesVersion;
        if (v == 0) v = 1;
    }

    /// The IG toggle for a world: `openCurriculum` (trial-only world whose ghost
    /// lives in InvertedGhost) and `parentWorld` (for an entry world, the open
    /// world whose trial it inherits; 0 for normal and open worlds).
    function worldKind(uint32 worldId) external view returns (bool openCurriculum, uint32 parentWorld) {
        World storage wl = worlds[worldId];
        if (!wl.exists) revert NoWorld();
        return (wl.openCurriculum, wl.parentWorld);
    }

    // ------------------------------------------------------- mode validation
    /// The wager-integrity + law-of-verbs gate lives in ModeSpecLib.validate (below
    /// this contract), NOT inline here: WorldCampaign registers mode worlds too and
    /// must run the IDENTICAL gate, so the validation is a single shared library
    /// function (one source of truth — no drift between registration surfaces). The
    /// errors it reverts with are declared on THIS contract (above) so the selectors
    /// are stable for callers/tests.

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

    /// The full creator ModeSpec for a world (L2 step 4), for the app and the
    /// wager lane. `hasMode` is false for a plain racing world, in which case the
    /// returned ModeSpec is all-zero == FINISH_ORDER racing (byte-exact legacy) —
    /// safe to apply onto a RaceCfg unconditionally (ModeCfgLib.applyMode).
    function worldModeSpec(uint32 worldId)
        external
        view
        returns (bool hasMode, ModeSpec memory mode)
    {
        World storage wl = worlds[worldId];
        if (!wl.exists) revert NoWorld();
        return (wl.hasMode, wl.mode);
    }
}

/// @title ModeSpecLib — the ONE creator-ModeSpec validation gate (L2 step 4)
/// @notice The wager-integrity + law-of-verbs gate for a creator ModeSpec, shared
///         by BOTH registration surfaces — WorldRegistry.registerModeWorld (open
///         era) and WorldCampaign.registerWorldMode (owner campaign). Kept as a
///         free internal library so there is a SINGLE source of truth: the two
///         contracts cannot drift on what a legal mode is. Reverts with errors
///         declared on WorldRegistry so selectors stay stable for callers/tests.
library ModeSpecLib {
    /// Reverts on any unplayable-by-construction or out-of-bounds spec. `maxTicks`
    /// is the trial/eval per-race tick budget the world runs at (EVENT_COUNT needs
    /// a finite budget to tally against).
    function validate(WorldRegistry.ModeSpec calldata spec, uint16 maxTicks) internal pure {
        // WIN-CONDITION must be one of the three shipped selectors.
        if (spec.winCondition > MS_WIN_EVENT_COUNT) {
            revert WorldRegistry.BadWinCondition(spec.winCondition);
        }

        // CAR/ENTITY PARAMS: ELIMINATION needs 1..MAX_CAR_HP; every other mode must
        // leave carHp 0 (an HP with no elimination rule is meaningless & would
        // mis-derive the engine's dm branch).
        if (spec.winCondition == MS_WIN_ELIMINATION) {
            if (spec.carHp == 0 || spec.carHp > MS_MAX_CAR_HP) {
                revert WorldRegistry.BadCarHp(spec.carHp);
            }
        } else {
            if (spec.carHp != 0) revert WorldRegistry.BadCarHp(spec.carHp);
        }

        // EVENT-REWARD magnitudes bounded (both signs), CARRY's deliverReward too.
        _boundReward(spec.smashReward);
        _boundReward(spec.hitReward);
        _boundReward(spec.hitPenalty);
        _boundReward(spec.harvestReward);
        _boundReward(spec.deliverReward);

        // Harvest TIMER bounded (0 = engine default, allowed).
        if (spec.ripenTicks > MS_MAX_RIPEN_TICKS) {
            revert WorldRegistry.BadRipenTicks(spec.ripenTicks);
        }

        // WIN-CONDITION extra fields. EVENT_COUNT needs a finite tick budget to
        // tally against and a valid tallied event class — bounded by MAX_EVENT_CLASS
        // (EV_SMASH 0 / EV_HIT 1 / EV_HARVEST 2 / EV_DELIVER 3), NOT WIN_EVENT_COUNT
        // (which is a win-condition value == 2 and would wrongly reject EV_DELIVER).
        // Tallying EV_DELIVER requires the carry mechanic armed. Every other mode
        // must leave the EVENT_COUNT fields inert so the spec reads unambiguously.
        if (spec.winCondition == MS_WIN_EVENT_COUNT) {
            if (maxTicks == 0) revert WorldRegistry.BadEventCount();
            if (spec.winEventClass > MS_MAX_EVENT_CLASS) revert WorldRegistry.BadEventCount();
            if (spec.winEventClass == MS_EV_DELIVER && !spec.carryEnabled) {
                revert WorldRegistry.CarryRequired();
            }
        } else {
            if (spec.winEventClass != 0 || spec.winEventTeam) revert WorldRegistry.BadEventCount();
        }

        // CARRY v1: a deliver reward with no carry mechanic is meaningless — the
        // EV_DELIVER reward row can only fire when carryEnabled arms pickup/drop.
        if (spec.deliverReward != 0 && !spec.carryEnabled) revert WorldRegistry.CarryRequired();

        // TILE CLASSES: bounded count, each affordance-bound or reserved-enabled
        // (the law of verbs as a gate), no duplicates.
        uint256 n = spec.tileClasses.length;
        if (n > MS_MAX_CUSTOM_TILE_CLASSES) revert WorldRegistry.TooManyTileClasses(n);
        for (uint256 i; i < n; i++) {
            uint8 b = uint8(spec.tileClasses[i]);
            if (!TileTable.registerableClass(b)) revert WorldRegistry.UnboundTileClass(b);
            for (uint256 j; j < i; j++) {
                if (uint8(spec.tileClasses[j]) == b) revert WorldRegistry.DuplicateTileClass(b);
            }
        }
    }

    function _boundReward(int16 r) internal pure {
        if (r > MS_MAX_EVENT_REWARD || r < -MS_MAX_EVENT_REWARD) {
            revert WorldRegistry.BadReward(r);
        }
    }
}

/// @title ModeCfgLib — map a registered WorldRegistry.ModeSpec onto a RaceCfg
/// @notice The one-line plumbing a race RUNNER uses to apply a world's creator
///         ModeSpec to the QRaceEngine.RaceCfg it is about to run (L2 step 4).
///         Every field is a direct 1:1 copy onto the RaceCfg mode fields that
///         QRaceEngine.buildMode consumes, so the mapping is total and additive:
///         applying an all-zero ModeSpec (a plain racing world) is a no-op that
///         leaves the cfg byte-exact legacy. Kept as a free library so the runner
///         contracts (WorldLoops / WorldCampaign / a future community campaign),
///         which this lane does not own, integrate with a single call:
///
///             (bool hasMode, WorldRegistry.ModeSpec memory m) = reg.worldModeSpec(worldId);
///             cfg = ModeCfgLib.applyMode(cfg, m); // safe even when !hasMode
///
///         winCondition maps to the engine's (dmHp, winCond) pair exactly as
///         QRaceEngine.buildMode expects: ELIMINATION is DERIVED from dmHp>0 (so
///         it sets dmHp and leaves winCond 0=auto), EVENT_COUNT sets winCond=2.
library ModeCfgLib {
    function applyMode(QRaceEngine.RaceCfg memory cfg, WorldRegistry.ModeSpec memory m)
        internal
        pure
        returns (QRaceEngine.RaceCfg memory)
    {
        // WIN-CONDITION -> the engine's dmHp/winCond derivation.
        if (m.winCondition == 1 /* ELIMINATION */) {
            cfg.dmHp = m.carHp;      // dmHp>0 makes buildMode derive ELIMINATION
        } else if (m.winCondition == 2 /* EVENT_COUNT */) {
            cfg.winCond = 2;
            cfg.winEventClass = m.winEventClass;
            cfg.winEventTeam = m.winEventTeam;
        }
        // EVENT-REWARD rows.
        cfg.crateReward = m.smashReward;
        cfg.crateRewardTeam = m.smashTeam;
        cfg.hitReward = m.hitReward;
        cfg.hitPenalty = m.hitPenalty;
        cfg.harvestReward = m.harvestReward;
        cfg.harvestRewardTeam = m.harvestTeam;
        // Harvest TIMER (0 -> engine DEFAULT_RIPEN_TICKS in buildMode).
        cfg.ripenTicks = m.ripenTicks;
        // CARRY v1 (L2 step 4): mechanic gate + EV_DELIVER reward row. An all-zero
        // spec leaves cfg.carryEnabled false / deliverReward 0 -> byte-exact no-op.
        cfg.carryEnabled = m.carryEnabled;
        cfg.deliverReward = m.deliverReward;
        cfg.deliverRewardTeam = m.deliverTeam;
        return cfg;
    }
}
