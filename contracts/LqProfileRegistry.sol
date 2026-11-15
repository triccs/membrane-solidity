// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math as OZMath} from "@openzeppelin/contracts/utils/math/Math.sol";

import {MembraneAccessControl} from "./lib/AccessControl.sol";
import {MembraneMath} from "./lib/Math.sol";

// =====================================================================
// PORT-ONLY (N4) — NO RUST ANALOGUE.
// =====================================================================
// This contract exists ONLY on the Solidity side. There is no membrane-core
// (Rust/CosmWasm) counterpart; `drift.yml` forbids `solidity_lift/` in
// membrane-core. It is a faithful port of the formal state machine in
//   specs/quint/solidity_lift/lq_profiles.qnt
// and the deployment-vault honey-pot design rulings
//   docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A9 HP-50 / HP-51 / HP-52 /
//   HP-52b / HP-53 / HP-54 and the §A11 parameter pins.
//
// The within-cohort principal decay reuses the exact Liquity product/sum
// idioms of `contracts/LiqQueue.sol` (SCALE_FACTOR=1e9, productSnapshot /
// sumSnapshot, mulDiv floor-rounding). The registry storage shape is the
// gas-validated "Layout A" of `contracts/test-harness/LqProfileRegistryHarness.sol`
// (see docs/HP54-GAS-REPORT.md), here productionized with the real accounting.
// =====================================================================

/// @title  ILqPot
/// @notice Minimal read of the escrow pot (HP-51) that backs VIRTUAL profile
///         legs — in production the Transmuter's tranche pot. `usableCdt()`
///         is the raw CDT the pot can honour a virtual fill from *right now*;
///         the registry applies the HP-47 usable fraction on top and re-queries
///         it on every fill so a swap-drained pot deflates the bid gracefully.
/// @dev    STANDALONE: this address is settable-but-zero. While unwired
///         (`lqPot == address(0)`) the registry falls back to its own internal
///         `pot` accounting (the Quint `pot` variable). W6 wires the real pot.
interface ILqPot {
    function usableCdt() external view returns (uint256);
}

/// @title  ILqLegStake
/// @notice HP-50 VIRT capital source — the Transmuter tranche position that
///         backs a virtual leg. The registry owns the "believed depth never
///         exceeds the principal" bound, so it reads the principal from here at
///         election time. Wired as `virtualSeeder`.
interface ILqLegStake {
    function userStakeCdt(address user, bytes32 asset, bool junior) external view returns (uint256);
}

/// @title  ILqLegDraw
/// @notice HP-51/C6 — the queue-side shim this registry PULLS real CDT through
///         at fill time. `Transmuter.drawForLiquidation` is gated on
///         `msg.sender == liquidationConsumer` and that wiring is FROZEN at the
///         queue (which is also where the drawn CDT is delivered and burned), so
///         the draw authority could not follow the leg book over here. Wired as
///         `liquidator`.
interface ILqLegDraw {
    function drawForLeg(address user, bytes32 trancheAsset, bool junior, uint256 amount)
        external
        returns (uint256 drawn);
}

/// @title  LqProfileRegistry  (PORT-ONLY — no Rust analogue, N4)
/// @notice The LiquidationQueue cross-asset PROFILE system. A "slot" is an
///         (asset, tier) pair. Two participant classes share a slot:
///
///         * NATIVE single-leg pool (HP-53): a plain bidder aggregate on ONE
///           slot — uncapped, registry-exempt, displacement-exempt, ONE
///           product/sum update per event. A native bidder can never be
///           evicted. Mirrors LiqQueue's per-slot P/S machinery.
///
///         * PROFILE cohorts (HP-50/52): a shared principal committed IN FULL
///           to every active (asset,tier) leg it elects. A liquidation on ONE
///           leg depletes the shared principal, which must eagerly shrink the
///           profile's depth on ALL its OTHER active legs (HP-50's hard core:
///           cross-set eager depletion). Per-slot registry bounded by the code
///           constant C=32 (HP-52b / HP-54); displacement-by-size evicts the
///           smallest incumbent; the registry dedupes one profile per combo.
///
/// @dev    THE LOAD-BEARING INVARIANT (HP-50): the queue must NEVER believe it
///         has more consumable CDT than exists. Understatement is safe (bids
///         under-fill); overstatement is queue insolvency. Enforced along two
///         seams (see test/LqProfile/LqProfileRegistryInvariants.t.sol):
///           (a) DEPTH seam  — `beliefOf(slot) <= trueContribOf(slot)`; the
///               eager cross-leg update keeps them equal.
///           (b) CDT   seam  — cumulative fills never exceed the CDT that ever
///               existed; the HP-51 virtual-pot clamp keeps `pot >= 0`.
contract LqProfileRegistry is MembraneAccessControl {
    // -----------------------------------------------------------------
    // Constants
    // -----------------------------------------------------------------

    /// @notice Per-slot registry cap. CODE CONSTANT (HP-52b / HP-54, §A11 pin
    ///         CONFIRMED 32). NOT governance-settable — the gas report fixes it.
    uint256 public constant C = 32;

    /// @notice Liquity scale-bump divisor / threshold, identical to
    ///         `LiqQueue.SCALE_FACTOR` (LiqQueue.sol:119). Below this the
    ///         cohort product is bumped by one scale to preserve precision.
    uint256 public constant SCALE_FACTOR = 1_000_000_000; // 1e9

    /// @notice Genesis product value (1e18), identical to `LiqQueue`'s initial
    ///         `productSnapshot = DECIMAL_FRACTIONAL` (MembraneMath.DECIMAL_FRACTIONAL).
    uint256 internal constant PRODUCT_UNIT = MembraneMath.DECIMAL_FRACTIONAL; // 1e18

    /// @notice HP-47 usable fraction of the pot for virtual fills (lq_profiles.qnt:72-73
    ///         pins 80/100). A CODE CONSTANT: the conservative valuation
    ///         `pot × 80%` keeps the never-overstate direction by construction.
    uint256 public constant USABLE_NUM = 80;
    uint256 public constant USABLE_DEN = 100;

    // -----------------------------------------------------------------
    // Types
    // -----------------------------------------------------------------

    /// @notice Native single-leg aggregate pool (HP-53). Reuses the LiqQueue
    ///         P/S shape (LiqQueue.sol PremiumSlot: productSnapshot / sumSnapshot
    ///         / totalBidAmount). ONE update per event, uncapped.
    struct NativePool {
        uint256 productSnapshot; // P
        uint256 sumSnapshot; // S (notional collateral claim; W6 wires payout)
        uint256 totalBidAmount; // aggregate native committed depth
        uint256 currentScale;
        uint256 currentEpoch;
    }

    /// @notice A profile cohort (lq_profiles.qnt:83-87). `principal` is the
    ///         shared aggregate committed in full to every active leg — the
    ///         Quint `profPrincipal`. The productSnapshot/sumSnapshot distribute
    ///         that aggregate across the cohort's MEMBERS via exact Liquity math
    ///         (so a per-member fill needs no O(members) write).
    struct Profile {
        uint256 principal; // shared aggregate (Quint profPrincipal[p])
        uint8 escrow; // 0 = PHY, 1 = VIRT (HP-51)
        bool exists;
        uint256 productSnapshot; // cohort P (Liquity)
        uint256 sumSnapshot; // cohort S
        uint256 currentScale;
        uint256 currentEpoch;
        bytes32[] legs; // elected assets (tier via legTier)
    }

    /// @notice A cohort member's principal claim, recovered live from the
    ///         cohort product (port of LiqQueue `_calculateRemainingBid`,
    ///         LiqQueue.sol:977-999). `deposit` is the principal contributed at
    ///         entry; live principal = deposit × P_now / P_entry (floor).
    struct Member {
        uint256 profileId;
        uint256 deposit;
        uint256 productSnapshot; // P at entry
        uint256 scaleSnapshot;
        uint256 epochSnapshot;
    }

    // -----------------------------------------------------------------
    // State
    // -----------------------------------------------------------------

    // --- profile registry (ground truth) ---
    mapping(uint256 => Profile) internal profiles; // id -> profile
    mapping(uint256 => mapping(bytes32 => uint256)) internal legTier; // id,asset -> tier
    mapping(uint256 => mapping(bytes32 => bool)) internal legActive; // id,asset -> elected & !paused
    mapping(uint256 => mapping(bytes32 => bool)) internal legElected; // id,asset -> in combo
    mapping(bytes32 => bool) internal usedCombo; // dedupe (HP-52b)
    uint256 public profileCount;

    Member[] internal members;

    // --- per-slot aggregates (Layout A) ---
    mapping(bytes32 => NativePool) internal native; // slot -> native pool
    mapping(bytes32 => uint256) internal slotProfileTotal; // slot -> Σ active profile principals ("belief" profile seam)
    mapping(bytes32 => uint256[]) internal slotRegistry; // slot -> active profile ids (≤ C)

    // --- virtual escrow backing (HP-51) ---
    address public lqPot; // external pot (settable-but-zero; W6)
    uint256 public pot; // internal pot accounting (Quint `pot`)

    /// @notice W6 Stage 2a — the sole authorized seeder of the transmuter's
    ///         AGGREGATE virtual-bid depth (`seedVirtual`). SET-ONCE, owner-set;
    ///         in production the wired `Transmuter`.
    /// @dev    SCA-L11 (2026-09-19) corrected this NatSpec. It used to read
    ///         "Registration/deposit stay permissionless — only the
    ///         protocol-owned aggregate seed is gated"; that was the defect,
    ///         not the design. The permissionless registration surface shares
    ///         `slotRegistry` with the seed leg, so leaving it open left an
    ///         arbitrary writer of the seed's seat. All five standalone
    ///         entrypoints are now `onlyLiquidator` — see the SCA-L11 GATE
    ///         block above `registerProfile`.
    address public virtualSeeder;

    /// @notice slot -> (aggregate VIRT profile id + 1). The single per-(asset,tier)
    ///         VIRTUAL profile the transmuter maintains for ALL its depositors'
    ///         LQ elections (F2: aggregate, no per-user profiles). 0 ⇒ none yet.
    mapping(bytes32 => uint256) internal seedIdPlus1;

    /// @notice W6 F1 — cumulative CDT delivered by virtual fills in EXTERNAL-POT
    ///         mode (the real CDT lives in the transmuter and is moved by the
    ///         consumer's `drawForLiquidation`, so the internal `pot`/`potDrawn`
    ///         accounting is NOT touched). Kept on a dedicated counter so the
    ///         standalone internal-pot invariants stay exactly as-is.
    uint256 public extPotDrawn;

    /// @notice The sole caller authorized to drive liquidation events (G10) —
    ///         the LQ/transmuter consumer wired in W6. Zero until W6 ⇒ every
    ///         gated path reverts (fail-closed).
    /// @dev    SCA-L11 (2026-09-19) widened this principal from "the
    ///         value-moving liquidation paths" to EVERY mutator on this
    ///         contract that is not `seedVirtual`: the five standalone
    ///         registry entrypoints are now `onlyLiquidator` too. In the
    ///         deployed wiring `liquidator` is the `LiqQueue`, whose
    ///         `ILqVirtualDepth` view of this contract does not declare those
    ///         five selectors — so the surface is unreachable in production and
    ///         `_placeSeedLeg` is the only writer of `slotRegistry`. The
    ///         standalone/invariant fixtures point `liquidator` at their own
    ///         handler, which is how the never-overstate fuzz keeps full reach.
    address public liquidator;

    // --- conservation counters (the CDT seam) ---
    uint256 public physIn; // cumulative physical CDT deposited
    uint256 public potFunded; // cumulative CDT funded into the pot
    uint256 public physConsumed; // cumulative physical CDT paid out
    uint256 public potDrawn; // cumulative pot CDT paid out (virtual)
    uint256 public cdtFilled; // cumulative CDT delivered by all fills

    // -----------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------

    event PotWired(address indexed pot);
    event LiquidatorSet(address indexed liquidator);
    event VirtualSeederSet(address indexed seeder);
    event VirtualSeeded(bytes32 indexed slot, uint256 indexed id, uint256 principal);
    event ProfileRegistered(uint256 indexed id, uint8 escrow, uint256 amount);
    event ProfileDeposit(uint256 indexed id, uint256 amount);
    event NativeSeeded(bytes32 indexed slot, uint256 amount);
    event PotFunded(uint256 amount);
    event NativeLiquidated(bytes32 indexed slot, uint256 consumed);
    event ProfileLiquidated(uint256 indexed id, bytes32 indexed asset, uint256 consumed);
    event LegDisplaced(uint256 indexed incumbent, bytes32 indexed asset, uint256 indexed byNewcomer);
    event LegReelected(uint256 indexed id, bytes32 indexed asset);

    // -----------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------

    error BadInput();
    error DuplicateCombo();
    error UnknownProfile();
    error LegNotElected();
    error LegPaused();
    error LegNotPaused();
    error NoRoom();
    error NothingToConsume();
    error UnknownConfigField(bytes32 fieldId);
    error NotLiquidator();
    error NotVirtualSeeder();
    error SeederAlreadyWired();

    // -----------------------------------------------------------------
    // Construction / wiring
    // -----------------------------------------------------------------

    constructor(address owner_, address governance_) {
        _initAccessControl(owner_, governance_);
    }

    /// @notice One-shot cross-organ wiring (Phase O convention). Sets the
    ///         escrow pot that backs virtual legs; may be `address(0)` to run
    ///         standalone on the internal `pot` accounting.
    function initialize(address pot_) external onlyOwner {
        if (_initialized) revert AlreadyInitialized();
        lqPot = pot_;
        _initialized = true;
        emit PotWired(pot_);
        emit Initialized(msg.sender);
    }

    /// @notice Owner-set the sole liquidation caller (G10). Settable so the W6
    ///         consumer can be (re)wired; zero disables liquidation.
    function setLiquidator(address liquidator_) external onlyOwner {
        liquidator = liquidator_;
        emit LiquidatorSet(liquidator_);
    }

    modifier onlyLiquidator() {
        if (liquidator == address(0) || msg.sender != liquidator) revert NotLiquidator();
        _;
    }

    /// @notice Owner-set the sole virtual-seed caller (W6 Stage 2a). SET-ONCE
    ///         (house sink convention): the protocol-owned aggregate seed must
    ///         bind to exactly one Transmuter; re-pointing reverts.
    function setVirtualSeeder(address seeder_) external onlyOwner {
        if (seeder_ == address(0)) revert BadInput();
        if (virtualSeeder != address(0)) revert SeederAlreadyWired();
        virtualSeeder = seeder_;
        emit VirtualSeederSet(seeder_);
    }

    modifier onlyVirtualSeeder() {
        if (virtualSeeder == address(0) || msg.sender != virtualSeeder) revert NotVirtualSeeder();
        _;
    }

    /// @dev No timelocked config fields in v1 — C and the usable fraction are
    ///      code constants (HP-54 / HP-47). Present only to satisfy the
    ///      abstract base.
    function _applyConfigChange(bytes32 fieldId, bytes memory) internal pure override {
        revert UnknownConfigField(fieldId);
    }

    // =================================================================
    // Registration — RegisterProfile (lq_profiles.qnt:164-216)
    //
    // SCA-L11 GATE (2026-09-19, change-control N12). Everything in this
    // section and in "Native pool + pot funding" below is the STANDALONE
    // registry surface this contract was born with (`82905694`): it pulls no
    // token, `amount` is a self-declared number and `Profile`/`Member` carry
    // no owner field. When the PRODUCTION leg book (`legElect` …,
    // `onlyLiquidator`) was merged into the SAME contract (`ed6b06a6`) the two
    // surfaces began sharing `slotRegistry` / `slotProfileTotal` /
    // `legActive` — and with them the `C = 32` cap and the displacement-by-
    // size rule. An unfunded address could therefore fill a slot with 32 fake
    // profiles and EVICT (or pre-empt) the Transmuter-owned aggregate seed
    // leg that `_placeSeedLeg` puts on that same registry, zeroing
    // `_seedDepthOf` → `_legDepth`(VIRT) → `legDepthAt`/`legSupply`, i.e. the
    // virtual liquidation depth `LiqQueue` reads during a real fill.
    // Permanently: `slotRegistry` is never popped and `reelect` refuses while
    // the slot is full. Proven by `test/regression/N12LqProfileSeedEviction.t.sol`.
    //
    // THE FIX is to delete the ungated write path into `slotRegistry` rather
    // than to give the seed a reserved seat: production NEVER calls any of
    // these five — `LiqQueue` reaches this contract only through the leg-book
    // side (`legElect`/`legRetract`/`legPrincipalMove`/`legSupply`/
    // `legDepthAt`/`legConsume`/`legCredit`/`legClaim`/`legClaimBid`/
    // `biddingPrincipalOf`/`biddingEscrowTotalOf`/`potUsable`) and the
    // Transmuter only through `seedVirtual`. Behind `onlyLiquidator` the
    // surface is dead from block 0 (the wired liquidator is the queue, whose
    // `ILqVirtualDepth` interface does not even declare these selectors), and
    // `_placeSeedLeg` becomes the ONLY writer of `slotRegistry` in a deployed
    // system — one entry per slot (`seedIdPlus1` is per-slot and the lazy
    // create runs once), so `reg.length` is 0 or 1, never `C`, and the seed
    // can no longer be displaced or born paused by anybody.
    //
    // `onlyLiquidator` and NOT `onlyVirtualSeeder`: the seeder wire is
    // SET-ONCE to the Transmuter, which provably never calls these; and NOT
    // `onlyOwner`: owner is renounced after the launch window, which would
    // leave the surface live for exactly the period the protocol is most
    // fragile. `onlyLiquidator` also fails closed while unwired
    // (`liquidator == address(0)` reverts).
    // =================================================================

    /// @notice Register a profile electing `assets[i] -> tiers[i]` with an
    ///         initial physical/virtual deposit. Resolves displacement per
    ///         elected slot (HP-52b): a full slot displaces its smallest
    ///         incumbent if the newcomer outgrows it, else the newcomer's own
    ///         leg on that slot starts paused. DEDUPE: one profile per combo.
    /// @dev    `assets` MUST be strictly ascending (canonical combo form; also
    ///         forbids a duplicate asset in one combo). `escrow` 0=PHY, 1=VIRT.
    /// @dev    SCA-L11: `onlyLiquidator`. THIS is the function that created the
    ///         defect — its per-leg branch below (`reg.length < C` / displace
    ///         `_smallest`) is byte-for-byte the rule `_placeSeedLeg` uses, on
    ///         the same `slotRegistry[slot]`, so an arbitrary caller here was
    ///         an arbitrary writer of the production seed's seat. Kept (not
    ///         deleted) because it is the Solidity image of
    ///         `lq_profiles.qnt` RegisterProfile and the invariant suite's
    ///         never-overstate fuzz drives displacement through it; deleting it
    ///         would strand `usedCombo` / `_smallest` / `members` and make
    ///         `test/LqProfile/LqProfileRegistryInvariants.t.sol` fuzz a
    ///         structure production no longer contains.
    function registerProfile(bytes32[] calldata assets, uint256[] calldata tiers, uint8 escrow, uint256 amount)
        external
        onlyLiquidator
        returns (uint256 id)
    {
        uint256 n = assets.length;
        // G13 (dust spam) is contained structurally: the registry DEDUPES combos
        // (a spammer cannot register duplicate strategies) and displacement-by-
        // size evicts the smallest incumbent, so dust cannot hold a slot against
        // any real profile. A nominal non-zero deposit is all that is required.
        // SCA-L11 note: that containment argument was about DUST, and it does
        // NOT extend to size-eviction by a self-declared large `amount` — which
        // is why this function is now gated rather than left permissionless.
        if (n == 0 || n != tiers.length || amount == 0 || escrow > 1) revert BadInput();

        bytes32 comboHash = keccak256(abi.encode(assets, tiers));
        if (usedCombo[comboHash]) revert DuplicateCombo();
        usedCombo[comboHash] = true;

        id = profileCount++;
        Profile storage p = profiles[id];
        p.principal = amount;
        p.escrow = escrow;
        p.exists = true;
        p.productSnapshot = PRODUCT_UNIT;
        // The initial deposit is physical CDT in-flow for a PHY profile
        // (lq_profiles.qnt RegisterProfile: physIn' = physIn + amt when PHY).
        // Omitting this under-counts physIn and lets physConsumed exceed it.
        if (escrow == 0) physIn += amount;

        // The initial deposit is the cohort's first member.
        members.push(
            Member({profileId: id, deposit: amount, productSnapshot: PRODUCT_UNIT, scaleSnapshot: 0, epochSnapshot: 0})
        );

        for (uint256 i = 0; i < n; ++i) {
            bytes32 a = assets[i];
            uint256 t = tiers[i];
            if (i > 0 && a <= assets[i - 1]) revert BadInput(); // strictly ascending
            p.legs.push(a);
            legElected[id][a] = true;
            legTier[id][a] = t;

            bytes32 slot = _slot(a, t);
            uint256[] storage reg = slotRegistry[slot];
            if (reg.length < C) {
                // Room: newcomer takes the slot (active leg).
                reg.push(id);
                legActive[id][a] = true;
                slotProfileTotal[slot] += amount;
            } else {
                // Full slot: contend against the smallest incumbent.
                (uint256 smIdx, uint256 smPrin, uint256 smId) = _smallest(reg);
                if (amount > smPrin) {
                    // Newcomer outgrows the incumbent: pause the incumbent's
                    // leg here (drop its depth), swap the newcomer in.
                    legActive[smId][a] = false;
                    slotProfileTotal[slot] -= smPrin;
                    reg[smIdx] = id;
                    legActive[id][a] = true;
                    slotProfileTotal[slot] += amount;
                    emit LegDisplaced(smId, a, id);
                } else {
                    // Newcomer cannot win: its own leg starts paused (elected
                    // but inactive; contributes zero depth).
                    legActive[id][a] = false;
                }
            }
        }
        emit ProfileRegistered(id, escrow, amount);
    }

    /// @notice Top up a profile's shared principal (lq_profiles.qnt:219-243);
    ///         patches belief on every active leg. The top-up joins the cohort
    ///         at the CURRENT product (so it is not diluted by prior losses).
    /// @dev    SCA-L11: `onlyLiquidator`. `Profile` carries NO owner field, so
    ///         this topped up ANY id from ANY address; the top-up raises
    ///         `slotProfileTotal` on every active leg and therefore raises the
    ///         principal `_smallest` compares against, which is the lever that
    ///         decides who holds a slot seat. Gated rather than deleted: it is
    ///         `lq_profiles.qnt` Deposit and is the only way the invariant
    ///         suite grows a cohort after registration (the `members` /
    ///         product-snapshot path).
    function deposit(uint256 id, uint256 amount) external onlyLiquidator {
        Profile storage p = profiles[id];
        if (!p.exists) revert UnknownProfile();
        if (amount == 0) revert BadInput();

        p.principal += amount;
        if (p.escrow == 0) physIn += amount;

        members.push(
            Member({
                profileId: id,
                deposit: amount,
                productSnapshot: p.productSnapshot,
                scaleSnapshot: p.currentScale,
                epochSnapshot: p.currentEpoch
            })
        );

        bytes32[] storage legs = p.legs;
        uint256 len = legs.length;
        for (uint256 i = 0; i < len; ++i) {
            bytes32 a = legs[i];
            if (legActive[id][a]) slotProfileTotal[_slot(a, legTier[id][a])] += amount;
        }
        emit ProfileDeposit(id, amount);
    }

    // =================================================================
    // Native pool + pot funding
    // =================================================================

    /// @notice Native single-leg bid (HP-53), physical CDT into one slot's
    ///         aggregate (lq_profiles.qnt:246-263).
    /// @dev    SCA-L11: `onlyLiquidator`. It does not touch `slotRegistry`, so
    ///         it is not part of the eviction chain — but it credits `physIn`
    ///         and `native[slot].totalBidAmount` from a self-declared `amount`
    ///         with no token arriving, i.e. it writes UNBACKED physical depth
    ///         that `liquidationEvent` will then "consume" and count into
    ///         `cdtFilled`. Gated with the rest so the contract has no
    ///         unauthenticated ledger write left at all; kept rather than
    ///         deleted because `liquidateNative` / `nativeTotalOf` /
    ///         `inv_native_counted` are otherwise unreachable and the native
    ///         pool is a modelled HP-53 structure.
    function seedNative(bytes32 asset, uint256 tier, uint256 amount) external onlyLiquidator {
        if (amount == 0) revert BadInput();
        bytes32 slot = _slot(asset, tier);
        NativePool storage np = native[slot];
        if (np.productSnapshot == 0) np.productSnapshot = PRODUCT_UNIT; // lazy init
        np.totalBidAmount += amount;
        physIn += amount;
        emit NativeSeeded(slot, amount);
    }

    /// @notice Fund the internal escrow pot that backs virtual legs
    ///         (lq_profiles.qnt:266-281). Standalone only — W6 wires the real
    ///         pot via `initialize`.
    /// @dev    SCA-L11: `onlyLiquidator`. Inert in the DEPLOYED system either
    ///         way — `initialize(tranchePotAdapter)` puts the registry in F1
    ///         external-pot mode and `_potUsable` then reads the adapter, not
    ///         `pot` — so gating it changes no production number. It is gated
    ///         for the same reason as `seedNative` (no unauthenticated ledger
    ///         write should survive this fix) and kept rather than deleted
    ///         because `_consumeProfile`'s internal-pot branch (`pot -= c`,
    ///         taken only while `lqPot == address(0)`) and the
    ///         `invariant_pot_solvent` / `invariant_conservation` predicates
    ///         have no other funding source.
    function fundPot(uint256 amount) external onlyLiquidator {
        if (amount == 0) revert BadInput();
        pot += amount;
        potFunded += amount;
        emit PotFunded(amount);
    }

    // =================================================================
    // W6 Stage 2a — aggregate virtual-bid seed (transmuter-owned)
    // =================================================================

    /// @notice Adjust the transmuter's AGGREGATE virtual-bid depth for a slot.
    ///         `delta` (signed) is applied to the SINGLE per-(asset,tier) VIRTUAL
    ///         profile the transmuter maintains for ALL its tranche depositors'
    ///         LQ elections — F2: the transmuter's position is aggregate
    ///         (pot/share-rate), NOT per-user profiles. Positive on
    ///         `Transmuter.toggleLqBid`, negative on `untoggleLqBid`.
    /// @dev    Authorized (`onlyVirtualSeeder`). Bypasses the standalone
    ///         `registerProfile`/`deposit` path (and its combo-dedupe griefing
    ///         surface) because the seed is protocol-owned. Since SCA-L11 that
    ///         path is `onlyLiquidator` too, so `_placeSeedLeg` below is the
    ///         only writer of `slotRegistry` in a deployed system. Depth is advertised
    ///         conservatively: every fill re-clamps to `usableCdt × 80%` (HP-51,
    ///         `_potUsable`), so the never-overstate seam holds for ANY `delta`.
    ///         A negative `delta` larger than the live principal (e.g. after a
    ///         consumption already shrank it) clamps to zero — the depth ledger
    ///         only ever understates.
    function seedVirtual(bytes32 asset, uint256 tier, int256 delta) external onlyVirtualSeeder {
        _seedVirtual(asset, tier, delta);
    }

    /// @notice HP-50 — the SAME aggregate seed adjustment, callable by the wired
    ///         `liquidator` (the LiquidationQueue). Needed because the queue is
    ///         where the per-user legs live: when a fill on `(WETH, t1)` consumes
    ///         a depositor's shared principal, the queue must EAGERLY shrink that
    ///         depositor's believed depth on `(WBTC, t2)`, `(ATOM, t1)`, … which
    ///         means adjusting the OTHER slots' aggregate seeds inside the same
    ///         transaction. Same never-overstate direction as `seedVirtual`: a
    ///         negative `delta` larger than the live principal clamps to zero.
    /// @dev    Auth is `onlyLiquidator` rather than `onlyVirtualSeeder` on
    ///         purpose — the queue, not the transmuter, owns the cross-leg patch.
    function adjustSeed(bytes32 asset, uint256 tier, int256 delta) external onlyLiquidator {
        _seedVirtual(asset, tier, delta);
    }

    function _seedVirtual(bytes32 asset, uint256 tier, int256 delta) internal {
        if (delta == 0) return;
        bytes32 slot = _slot(asset, tier);
        uint256 idp = seedIdPlus1[slot];

        if (idp == 0) {
            // Lazy-create the slot's aggregate VIRT profile on first positive seed.
            if (delta < 0) return; // nothing elected yet — nothing to retract
            uint256 amount = uint256(delta);
            uint256 id = profileCount++;
            Profile storage np = profiles[id];
            np.principal = amount;
            np.escrow = 1; // VIRT (HP-51): external-pot backed, NO physIn inflow.
            np.exists = true;
            np.productSnapshot = PRODUCT_UNIT;
            np.legs.push(asset);
            legElected[id][asset] = true;
            legTier[id][asset] = tier;
            _placeSeedLeg(id, asset, slot, amount);
            seedIdPlus1[slot] = id + 1;
            emit VirtualSeeded(slot, id, np.principal);
            return;
        }

        uint256 sid = idp - 1;
        Profile storage sp = profiles[sid];
        uint256 cur = sp.principal;
        if (delta > 0) {
            uint256 d = uint256(delta);
            sp.principal = cur + d;
            // Grow the advertised depth only while the leg is active (unpaused).
            if (legActive[sid][asset]) slotProfileTotal[slot] += d;
        } else {
            uint256 d = uint256(-delta);
            if (d > cur) d = cur; // clamp: a prior fill may have shrunk it
            sp.principal = cur - d;
            if (legActive[sid][asset]) {
                uint256 spt = slotProfileTotal[slot];
                slotProfileTotal[slot] = spt > d ? spt - d : 0;
            }
        }
        emit VirtualSeeded(slot, sid, sp.principal);
    }

    /// @dev Place a freshly-created seed leg on its slot registry, honouring the
    ///      C-cap via displacement-by-size (mirrors `registerProfile`'s per-leg
    ///      branch). A seed that can't out-size the smallest incumbent starts
    ///      paused (elected, zero depth) — the conservative direction.
    function _placeSeedLeg(uint256 id, bytes32 asset, bytes32 slot, uint256 amount) internal {
        uint256[] storage reg = slotRegistry[slot];
        if (reg.length < C) {
            reg.push(id);
            legActive[id][asset] = true;
            slotProfileTotal[slot] += amount;
        } else {
            (uint256 smIdx, uint256 smPrin, uint256 smId) = _smallest(reg);
            if (amount > smPrin) {
                legActive[smId][asset] = false;
                slotProfileTotal[slot] -= smPrin;
                reg[smIdx] = id;
                legActive[id][asset] = true;
                slotProfileTotal[slot] += amount;
                emit LegDisplaced(smId, asset, id);
            } else {
                legActive[id][asset] = false;
            }
        }
    }

    // =================================================================
    // Liquidation — the never-overstate core
    // =================================================================

    /// @notice Liquidation consuming from a NATIVE aggregate — ONE product/sum
    ///         update (HP-53, lq_profiles.qnt:284-305). Understatement-safe:
    ///         `c = min(amount, total)`.
    function liquidateNative(bytes32 asset, uint256 tier, uint256 amount) external onlyLiquidator returns (uint256 c) {
        if (amount == 0) revert BadInput();
        bytes32 slot = _slot(asset, tier);
        NativePool storage np = native[slot];
        uint256 total = np.totalBidAmount;
        c = amount < total ? amount : total;
        if (c == 0) revert NothingToConsume();

        // Notional collateral-claim accrual (S += c·P/total), mirroring
        // LiqQueue `_partialDraw` (LiqQueue.sol:1154). W6 wires the payout.
        np.sumSnapshot += OZMath.mulDiv(c, np.productSnapshot, total);
        (uint256 pP, uint256 pS, bool drained) = _applyDecay(np.productSnapshot, np.currentScale, total, c);
        np.productSnapshot = pP;
        np.currentScale = pS;
        if (drained) np.currentEpoch += 1;
        np.totalBidAmount = total - c;

        physConsumed += c;
        cdtFilled += c;
        emit NativeLiquidated(slot, c);
    }

    /// @notice Liquidation consuming from a PROFILE's leg — the cross-asset
    ///         core (lq_profiles.qnt:312-344). Consuming the shared principal
    ///         by `c` eagerly shrinks the profile's depth on EVERY active leg.
    ///         A VIRTUAL leg is clamped to `pot × usableFraction` (HP-51), so a
    ///         drained pot deflates the fill and `pot` never goes negative.
    function liquidateProfile(uint256 id, bytes32 asset, uint256 amount) external onlyLiquidator returns (uint256 c) {
        Profile storage p = profiles[id];
        if (!p.exists) revert UnknownProfile();
        if (amount == 0) revert BadInput();
        if (!legElected[id][asset]) revert LegNotElected();
        if (!legActive[id][asset]) revert LegPaused();

        uint256 prin = p.principal;
        uint256 cWant = amount < prin ? amount : prin;
        if (p.escrow == 1) {
            uint256 pu = _potUsable();
            c = cWant < pu ? cWant : pu;
        } else {
            c = cWant;
        }
        if (c == 0) revert NothingToConsume();

        _consumeProfile(id, c);
        emit ProfileLiquidated(id, asset, c);
    }

    /// @notice The HP-52 batched event on a slot: ONE native update + a
    ///         pro-rata sweep of every ≤C registered profile on the slot, each
    ///         eager-cross-updating its other legs. This is the production
    ///         per-liquidation event whose gas Layout A validated (HP-54).
    /// @return consumed total CDT consumed across native + profiles.
    function liquidationEvent(bytes32 asset, uint256 tier, uint256 amount)
        external
        onlyLiquidator
        returns (uint256 consumed)
    {
        if (amount == 0) revert BadInput();
        bytes32 slot = _slot(asset, tier);

        // (1) native aggregate — one update.
        NativePool storage np = native[slot];
        uint256 total = np.totalBidAmount;
        uint256 nc = amount < total ? amount : total;
        if (nc > 0) {
            np.sumSnapshot += OZMath.mulDiv(nc, np.productSnapshot, total);
            (uint256 pP, uint256 pS, bool drained) = _applyDecay(np.productSnapshot, np.currentScale, total, nc);
            np.productSnapshot = pP;
            np.currentScale = pS;
            if (drained) np.currentEpoch += 1;
            np.totalBidAmount = total - nc;
            physConsumed += nc;
            cdtFilled += nc;
            consumed += nc;
            emit NativeLiquidated(slot, nc);
        }

        // (2)+(3) pro-rata profile sweep + eager cross-leg patch.
        uint256 slotTot = slotProfileTotal[slot];
        if (slotTot == 0) return consumed;
        uint256 amt = amount < slotTot ? amount : slotTot; // can't consume more than slot depth
        uint256[] storage reg = slotRegistry[slot];
        uint256 rn = reg.length;
        for (uint256 i = 0; i < rn; ++i) {
            uint256 id = reg[i];
            uint256 prin = profiles[id].principal;
            uint256 share = OZMath.mulDiv(amt, prin, slotTot); // floor, understatement-safe
            if (share > prin) share = prin; // defensive clamp
            uint256 c = share;
            if (profiles[id].escrow == 1) {
                uint256 pu = _potUsable(); // re-queried per fill (HP-51)
                c = share < pu ? share : pu;
            }
            if (c == 0) continue;
            _consumeProfile(id, c);
            consumed += c;
            emit ProfileLiquidated(id, asset, c);
        }
    }

    /// @notice W6 Stage 3 (HP-49) — consume the slot's SINGLE transmuter-owned
    ///         aggregate VIRTUAL seed (`seedVirtual`), and nothing else. This is
    ///         the primitive the **LiquidationQueue** calls from inside its own
    ///         slot walk when it fills the transmuter's virtual bid at the
    ///         depositor's elected premium.
    /// @dev    Deliberately NOT `liquidationEvent`: that batched sweep also
    ///         consumes the registry's standalone `seedNative` pool and every
    ///         `registerProfile`'d cohort, none of which is
    ///         backed by CDT the LQ can actually draw (SCA-L11 gated both to
    ///         `onlyLiquidator`, which removes the ARBITRARY writer but not the
    ///         unbacked-ledger property that makes this distinction necessary).
    ///         Consuming only the seed
    ///         profile keeps `consumed` == "CDT the transmuter pot will honour".
    ///         The HP-51 never-overstate clamp (`_potUsable`, pot × 80%) is
    ///         re-queried HERE, at fill time, so a pot drained between
    ///         advertisement and fill deflates the fill (partial, never phantom).
    ///         Returns 0 (rather than reverting) on every "nothing to consume"
    ///         path so the LQ's slot walk can skip empty slots without reverting
    ///         an otherwise-good liquidation.
    function liquidateVirtual(bytes32 asset, uint256 tier, uint256 amount)
        external
        onlyLiquidator
        returns (uint256 c)
    {
        return _liquidateVirtual(asset, tier, amount);
    }

    function _liquidateVirtual(bytes32 asset, uint256 tier, uint256 amount) internal returns (uint256 c) {
        if (amount == 0) return 0;
        bytes32 slot = _slot(asset, tier);
        uint256 idp = seedIdPlus1[slot];
        if (idp == 0) return 0;
        uint256 id = idp - 1;
        if (!legActive[id][asset]) return 0;

        uint256 prin = profiles[id].principal;
        c = amount < prin ? amount : prin;
        // HP-51: re-clamp to the live usable pot (never-overstate seam).
        uint256 pu = _potUsable();
        if (c > pu) c = pu;
        if (c == 0) return 0;

        _consumeProfile(id, c);
        emit ProfileLiquidated(id, asset, c);
    }

    /// @notice Lazy re-entry of a paused leg from its frozen snapshot (HP-52b,
    ///         lq_profiles.qnt:349-372) once room reopens on the slot. The
    ///         principal was frozen intact, so its FULL current depth is
    ///         restored.
    /// @dev    SCA-L11: `onlyLiquidator`. This is the second ungated WRITER of
    ///         `slotRegistry` (`reg.push(id)` below) and it also flips
    ///         `legActive`, so an arbitrary caller could consume the last free
    ///         seat on a slot with a profile of its choice and raise
    ///         `slotProfileTotal` by that profile's whole principal.
    ///         DEAD IN PRODUCTION once the other four are gated: `_placeSeedLeg`
    ///         is then the only remaining writer, it runs once per slot, so
    ///         `reg.length ∈ {0,1}`, the seed always takes the free branch and
    ///         no leg is ever paused — there is nothing to re-elect. Kept
    ///         rather than deleted only because it is `lq_profiles.qnt`
    ///         Reelect and the invariant handler drives the displacement /
    ///         re-entry cycle through it.
    function reelect(uint256 id, bytes32 asset) external onlyLiquidator {
        Profile storage p = profiles[id];
        if (!p.exists) revert UnknownProfile();
        if (!legElected[id][asset]) revert LegNotElected();
        if (legActive[id][asset]) revert LegNotPaused();

        bytes32 slot = _slot(asset, legTier[id][asset]);
        uint256[] storage reg = slotRegistry[slot];
        if (reg.length >= C) revert NoRoom();

        legActive[id][asset] = true;
        reg.push(id);
        slotProfileTotal[slot] += p.principal;
        emit LegReelected(id, asset);
    }

    // -----------------------------------------------------------------
    // Internal — profile consumption core (shared by atomic + batched)
    // -----------------------------------------------------------------

    /// @dev Reduce profile `id`'s shared principal by `c` (c <= principal),
    ///      decaying the cohort product/sum (exact Liquity), then eagerly
    ///      patch `slotProfileTotal` on EVERY active leg by `c`, and settle the
    ///      CDT seam by escrow class. Mirrors lq_profiles.qnt:320-343.
    function _consumeProfile(uint256 id, uint256 c) internal {
        Profile storage p = profiles[id];
        uint256 prin = p.principal;

        // Within-cohort Liquity accrual + decay (members share this product).
        p.sumSnapshot += OZMath.mulDiv(c, p.productSnapshot, prin);
        (uint256 pP, uint256 pS, bool drained) = _applyDecay(p.productSnapshot, p.currentScale, prin, c);
        p.productSnapshot = pP;
        p.currentScale = pS;
        if (drained) p.currentEpoch += 1;
        p.principal = prin - c;

        // EAGER CROSS-LEG UPDATE (HP-52): every active leg's slot total shrinks
        // by c — the depth on OTHER assets falls in lockstep with the principal.
        bytes32[] storage legs = p.legs;
        uint256 len = legs.length;
        for (uint256 j = 0; j < len; ++j) {
            bytes32 a = legs[j];
            if (legActive[id][a]) slotProfileTotal[_slot(a, legTier[id][a])] -= c;
        }

        // CDT seam.
        if (p.escrow == 1) {
            if (lqPot != address(0)) {
                // F1 EXTERNAL-POT MODE: the real CDT lives in the transmuter and
                // is moved out-of-band by the consumer (`drawForLiquidation`)
                // against the SAME `usableCdt` view that clamped this fill — so
                // the registry keeps NO internal-pot decrement here. Tracked on a
                // dedicated counter so the standalone internal-pot invariants are
                // untouched. Conservation generalises to
                // `cdtFilled == physConsumed + potDrawn + extPotDrawn`.
                extPotDrawn += c;
            } else {
                pot -= c; // clamp guarantees c <= pot·frac <= pot
                potDrawn += c;
            }
        } else {
            physConsumed += c;
        }
        cdtFilled += c;
    }

    /// @dev Liquity product decay `P_new = P · (before-c)/before`, with the
    ///      SCALE_FACTOR bump (LiqQueue.sol:1194-1215). Full drain resets the
    ///      product and bumps the epoch (members below are wiped).
    function _applyDecay(uint256 product, uint256 scale, uint256 before, uint256 c)
        internal
        pure
        returns (uint256 newProduct, uint256 newScale, bool drained)
    {
        uint256 remaining = before - c;
        if (remaining == 0) {
            return (PRODUCT_UNIT, 0, true);
        }
        newProduct = OZMath.mulDiv(product, remaining, before);
        newScale = scale;
        if (newProduct < SCALE_FACTOR) {
            newScale = scale + 1;
            newProduct = OZMath.mulDiv(product * SCALE_FACTOR, remaining, before);
            if (newProduct == 0) newProduct = 1; // floor-on-floor safety (LiqQueue.sol:1208-1214)
        }
    }

    /// @dev Smallest-principal incumbent in a slot registry (displacement
    ///      target, HP-52b; lq_profiles.qnt:128-130).
    function _smallest(uint256[] storage reg) internal view returns (uint256 idx, uint256 prin, uint256 id) {
        uint256 n = reg.length;
        prin = type(uint256).max;
        for (uint256 i = 0; i < n; ++i) {
            uint256 pp = profiles[reg[i]].principal;
            if (pp < prin) {
                prin = pp;
                idx = i;
                id = reg[i];
            }
        }
    }

    /// @dev Conservative usable pot depth for a virtual fill (HP-51):
    ///      `min(available) × usableFraction`, re-queried each call. While the
    ///      external pot is unwired, `available` is the internal `pot`.
    function _potUsable() internal view returns (uint256) {
        address ext = lqPot;
        if (ext != address(0)) {
            // F1 EXTERNAL-POT MODE (W6): once the external pot is wired it IS the
            // sole backing for virtual fills — the real CDT sits in the transmuter
            // and is moved by the consumer's `drawForLiquidation`, so the internal
            // `pot` var is bypassed (it is never funded in this mode). A fill of
            // `c` virtual CDT is valid iff `c <= usableCdt × 80%`, re-queried live,
            // which is the never-overstate guarantee (a swap-drained pot deflates
            // the fill; understatement is the safe direction).
            return OZMath.mulDiv(ILqPot(ext).usableCdt(), USABLE_NUM, USABLE_DEN);
        }
        // STANDALONE INTERNAL-POT MODE: fills draw against the funded internal var.
        return OZMath.mulDiv(pot, USABLE_NUM, USABLE_DEN);
    }

    function _slot(bytes32 asset, uint256 tier) internal pure returns (bytes32) {
        return keccak256(abi.encode(asset, tier));
    }

    // =================================================================
    // Views (invariant + unit-test surface)
    // =================================================================

    /// @notice The queue's stored belief about consumable depth at a slot:
    ///         native aggregate + Σ active profile principals. The eager
    ///         cross-leg update keeps this equal to `trueContribOf`.
    function beliefOf(bytes32 asset, uint256 tier) external view returns (uint256) {
        bytes32 slot = _slot(asset, tier);
        return native[slot].totalBidAmount + slotProfileTotal[slot];
    }

    /// @notice Ground-truth committed depth at a slot: native aggregate + Σ
    ///         active (non-paused) profile principals electing it. The
    ///         never-overstate invariant is `beliefOf <= trueContribOf`.
    function trueContribOf(bytes32 asset, uint256 tier) public view returns (uint256 depth) {
        bytes32 slot = _slot(asset, tier);
        depth = native[slot].totalBidAmount;
        uint256 count = profileCount;
        for (uint256 id = 0; id < count; ++id) {
            if (!profiles[id].exists) continue;
            if (legActive[id][asset] && legTier[id][asset] == tier) {
                depth += profiles[id].principal;
            }
        }
    }

    /// @notice W6 Stage 3 — the transmuter's AGGREGATE virtual seed principal on
    ///         `(asset, tier)`, UNCLAMPED (the notional election). 0 when no seed
    ///         exists or its leg is displaced/paused. The consumable number is
    ///         `min(Σ seedDepthOf over the asset's tiers, potUsable())` — the
    ///         pot is shared across tiers, so the caller applies ONE global
    ///         `potUsable` budget across its walk (see `LiqQueue.liquidate`).
    function seedDepthOf(bytes32 asset, uint256 tier) external view returns (uint256) {
        return _seedDepthOf(asset, tier);
    }

    function _seedDepthOf(bytes32 asset, uint256 tier) internal view returns (uint256) {
        bytes32 slot = _slot(asset, tier);
        uint256 idp = seedIdPlus1[slot];
        if (idp == 0) return 0;
        uint256 id = idp - 1;
        if (!legActive[id][asset]) return 0;
        return profiles[id].principal;
    }

    /// @notice W6 Stage 3 — the HP-51 never-overstate ceiling on ALL virtual
    ///         fills right now: `usableCdt × 80%` (external-pot mode) or
    ///         `pot × 80%` (standalone). Re-queried live by every consumer.
    function potUsable() external view returns (uint256) {
        return _potUsable();
    }

    function slotProfileTotalOf(bytes32 asset, uint256 tier) external view returns (uint256) {
        return slotProfileTotal[_slot(asset, tier)];
    }

    function nativeTotalOf(bytes32 asset, uint256 tier) external view returns (uint256) {
        return native[_slot(asset, tier)].totalBidAmount;
    }

    function slotRegistryLength(bytes32 asset, uint256 tier) external view returns (uint256) {
        return slotRegistry[_slot(asset, tier)].length;
    }

    /// @notice Count of active profile legs on a slot (registry-exempt native
    ///         excluded) — the HP-52b cap target (`<= C`).
    function activeLegCount(bytes32 asset, uint256 tier) external view returns (uint256 n) {
        bytes32 slot = _slot(asset, tier);
        uint256[] storage reg = slotRegistry[slot];
        n = reg.length;
    }

    function getProfile(uint256 id)
        external
        view
        returns (uint256 principal, uint8 escrow, bool exists, uint256 legCount, uint256 productSnapshot)
    {
        Profile storage p = profiles[id];
        return (p.principal, p.escrow, p.exists, p.legs.length, p.productSnapshot);
    }

    function getProfileLeg(uint256 id, uint256 i) external view returns (bytes32 asset, uint256 tier, bool active) {
        bytes32 a = profiles[id].legs[i];
        return (a, legTier[id][a], legActive[id][a]);
    }

    function memberCount() external view returns (uint256) {
        return members.length;
    }

    /// @notice A cohort member's LIVE principal recovered from the current
    ///         cohort product (port of LiqQueue `_calculateRemainingBid`,
    ///         LiqQueue.sol:977-999). Σ live members <= profile principal
    ///         (per-member floor rounding) — understatement-safe.
    function memberLivePrincipal(uint256 memberId) public view returns (uint256) {
        Member storage m = members[memberId];
        Profile storage p = profiles[m.profileId];
        if (m.productSnapshot == 0) return 0;
        if (p.currentEpoch != m.epochSnapshot) return 0; // cohort was fully drained since entry
        uint256 scaleDiff = p.currentScale - m.scaleSnapshot;
        if (scaleDiff == 0) {
            return OZMath.mulDiv(m.deposit, p.productSnapshot, m.productSnapshot);
        } else if (scaleDiff == 1) {
            return OZMath.mulDiv(m.deposit, p.productSnapshot, m.productSnapshot) / SCALE_FACTOR;
        }
        return 0; // >= 2 scale bumps: precision rot (LiqQueue parity)
    }

    function memberProfileId(uint256 memberId) external view returns (uint256) {
        return members[memberId].profileId;
    }

    // =================================================================
    // HP-50 — THE PER-USER LEG BOOK.
    //
    // MOVED HERE FROM `LiqQueue` (2026-07-25). The queue was 24,362 B with 214 B
    // of EIP-170 headroom, and only fit because of an anti-inline guard in
    // `_move` that leaned on the Yul full-inliner never inlining a recursive
    // function — optimizer behaviour, not a language guarantee. This book
    // measured 7,672 B of that. It belongs here anyway: this contract was
    // designed for profiles/legs/eager cross-leg depletion, and while the book
    // lived in the queue the two capital sources were ASYMMETRIC (the PHY side
    // lived in the queue; the VIRT side was mirrored over here through
    // `adjustSeed`, and the two beliefs had to be kept in lockstep by hand).
    // They now reach ONE book through ONE set of calls.
    //
    // THE GUARANTEES ARE UNCHANGED (they are the whole point of HP-50):
    //   * ONE principal is committed IN FULL to EVERY elected leg — never split.
    //   * A fill on any leg EAGERLY shrinks believed depth on ALL that
    //     principal's other legs (`_depleteOtherLegs`).
    //   * Σ(fills across all legs of a principal) <= that principal.
    //   * Believed depth on any leg <= remaining principal (never-overstate).
    //   * Per-user collateral attribution, claimed through the queue's ordinary
    //     `claimLiquidations`.
    //   * Pro-rata within a premium slot across escrowed + VIRT + PHY. No
    //     priority, no junior/senior: the premium ladder is the only ordering.
    //
    // Proof sketch (inductive, maintained by construction): let `P` be the live
    // principal and `d_i` the believed depth of leg `i`. Election enforces
    // `d_i <= P`. A fill of `X` on leg `j` requires `X <= d_j <= P`; afterwards
    // `P' = P-X` and EVERY `d_i' = sat(d_i - X) <= P - X = P'`. So the bound is
    // an inductive invariant, `P` never goes negative, and the cumulative fill
    // is bounded by the initial principal.
    //
    // TWO CAPITAL SOURCES, IDENTICAL PRINCIPAL ACCOUNTING, DIFFERENT ESCROW
    // LOCATION (HP-53):
    //   * VIRT — the principal is a Transmuter tranche position
    //     `(trancheAsset, junior)`. It stays in the Transmuter and is drawn at
    //     fill through the queue's `drawForLeg` shim, which burns that
    //     depositor's shares for exactly the CDT that left (the C6 fix).
    //   * PHY  — the principal is CDT the depositor pushed into
    //     `LiquidationEscrow`. At fill there is no external draw: the ledger
    //     debit here is the whole spend and the queue burns the CDT.
    //
    // WHY THE LEG BIDS ARE LEANER THAN `LiqQueue.Bid`: leg bids were always
    // seated in SHADOW slots whose Liquity P/S accumulators were deliberately
    // left at genesis (P = 1e18, S = 0), because a leg is settled by DIRECT
    // per-bid writes — the CDT for each bid comes off a different principal and
    // a draw can come up short. At genesis P/S every compute-on-read helper
    // degrades to the identity, so the snapshot fields were provably dead
    // weight. They are not carried over.
    // =================================================================

    /// @notice Shadow slot index for the transmuter-backed (VIRT) leg.
    uint256 public constant VIRTUAL_SLOT_BASE = 1_000_000;

    /// @notice Shadow slot index for the direct-depositor (PHY) leg. Far above
    ///         `VIRTUAL_SLOT_BASE` so the legs of a premium can never collide.
    uint256 public constant PHY_SLOT_BASE = 2_000_000;

    /// @notice Per-slot cap on DISTINCT leg bidders. The leg is settled by an
    ///         O(n) walk at fill time (unavoidable — per-user draws), so the
    ///         walk must be bounded. Mirrors the per-slot registry cap `C`.
    uint256 public constant MAX_LEG_BIDS_PER_SLOT = 32;

    /// @notice Per-principal cap on elected legs. The eager cross-leg patch is
    ///         an O(legs) walk executed per filled bid, so it must be bounded.
    uint256 public constant MAX_LEGS_PER_PRINCIPAL = 8;

    // -----------------------------------------------------------------
    // Q68 (R55) — WORK WEIGHTS of the leg fill. A pro-rata fill touches EVERY
    // leg bid it includes, whatever the CDT amount, and the eager cross-leg
    // patch then touches every OTHER leg of the same principal. The gas is
    // therefore per OBJECT, not per CDT. One work point is about 1,000 gas.
    // The weights are the measured marginal gas of one liquidation through
    // the real engine, rounded up (membrane-board RESULT Q68):
    //   a slot that fills at least one leg      ~184k  (two registry calls,
    //                                                   the draw record)
    //   a VIRT leg / a PHY leg                  ~172k / ~111k
    //   each OTHER leg of the leg's principal   up to ~79k / ~75k (its shrink,
    //                                           and its close with a
    //                                           swap-and-pop in a full slot)
    // The queue passes a work allowance into `legConsume`; a slot whose legs
    // do not all fit is filled over its FIRST legs only and reports `more`.
    // -----------------------------------------------------------------
    uint256 internal constant W_LEGSLOT = 190;
    uint256 internal constant W_VIRT = 180;
    uint256 internal constant W_VIRT_X = 80;
    uint256 internal constant W_PHY = 116;
    uint256 internal constant W_PHY_X = 76;

    /// @dev Q68 — the leg bids of one kind at one slot that fit a work allowance.
    struct _Chunk {
        uint256 depth; // believed depth of the included legs, clamped (seed, budget)
        uint256 sum; // Σ amount of the included legs, unclamped (pro-rata base)
        uint256 m; // how many legs are included: bids[0 .. m)
        uint256 used; // work points the included legs cost
        bool more; // true iff at least one leg did not fit
    }

    /// @notice Leg bid ids live in a DISJOINT id space from the queue's own
    ///         escrowed bid ids, which start at 1 and increment once per
    ///         `submitBid`. `claimLiquidations` tells the two apart by asking
    ///         its own index first and falling through to this book, so the
    ///         spaces must never collide — 2**128 is unreachable for a counter
    ///         that costs a transaction per increment.
    uint256 public constant LEG_BID_ID_BASE = 1 << 128;

    /// @notice ONE principal's bid in ONE shadow slot.
    struct LegBid {
        address user;
        bool junior;
        uint256 id;
        uint256 amount; // believed depth
        uint256 pending; // un-claimed collateral won
        bytes32 trancheAsset; // VIRT only; `bytes32(0)` for PHY
    }

    /// @notice One shadow slot: the leg bids at one `(asset, base + premium)`.
    struct LegSlot {
        uint256 totalBidAmount;
        LegBid[] bids;
    }

    /// @notice O(1) leg-bid lookup.
    struct LegLoc {
        uint256 slotIdx; // `base + premium`
        uint256 indexPlusOne; // 0 ⇒ absent
        bool exists;
    }

    /// @notice One elected leg of a shared principal: the queue slot it backs.
    struct PrincipalLeg {
        bytes32 asset;
        uint256 premium;
    }

    /// @notice `asset` → `base + premium` → the leg bids seated there.
    mapping(bytes32 => mapping(uint256 => LegSlot)) internal legSlots;

    /// @notice Q68 — NON-EMPTY-SLOT BITMAP of the leg book. Bit `p` of
    ///         `legMask[asset]` is set while premium slot `p` holds a VIRT or a
    ///         PHY leg bid. Exact: set in `_seatLeg`, cleared in `_removeLegBid`
    ///         when both shadow slots are empty. The queue walks set bits only.
    mapping(bytes32 => uint256) public legMask;

    /// @notice `asset` → leg bid id → its location.
    mapping(bytes32 => mapping(uint256 => LegLoc)) internal legIndex;

    /// @notice `sourceKey` → the legs that principal has elected
    ///         (<= `MAX_LEGS_PER_PRINCIPAL`). A "source" is the principal's
    ///         identity: `(depositor, trancheAsset, junior)` for VIRT,
    ///         `(depositor, PHY)` for the direct-depositor pool.
    mapping(bytes32 => PrincipalLeg[]) internal principalLegs;

    /// @notice `legKey(sourceKey, asset, premium)` → leg bid id + 1.
    mapping(bytes32 => uint256) internal legBidIdPlus1;

    /// @notice Direct-depositor (PHY) shared principal. The CDT itself is
    ///         custodied by `LiquidationEscrow`; this is the accounting copy the
    ///         fill walk budgets against.
    mapping(address => uint256) public biddingPrincipal;

    /// @notice Σ of every unconsumed `biddingPrincipal`.
    uint256 public biddingEscrowTotal;

    /// @notice `asset` → depositor → collateral won by legs that have since
    ///         closed. Drained by the queue's ordinary `claimLiquidations`.
    mapping(bytes32 => mapping(address => uint256)) public legClaimable;

    /// @notice Monotone leg-bid id counter (offset by `LEG_BID_ID_BASE`).
    uint256 internal legBidSeq;

    // -- the per-slot draw record, handed from `legConsume` to `legCredit` ----
    // The two calls are one indivisible step of the queue's slot walk: the
    // collateral a leg won cannot be computed until the queue has priced the
    // slot off the CDT this book actually delivered. In the pre-move code the
    // record was a `memory` array threaded through the walk struct; across the
    // contract seam it has to survive one external call, so it is written here
    // and cleared by the paired `legCredit`.
    //
    // GAS (N2/C4): the record lives in EIP-1153 TRANSIENT storage. It is opened
    // by `legConsume` and closed by the paired `legCredit` within ONE call chain
    // from `LiqQueue.liquidate` — `LiqQueue._consumeSlotLegs` calls `legConsume`
    // (`LiqQueue.sol:2386`) and the SAME loop iteration calls `legCredit`
    // (`LiqQueue.sol:1549`) — so the session can never span transactions, and
    // `legCredit` already reverts `NoOpenDraw()` on any mismatch. Nothing reads
    // these five: they are `internal` (no auto-getter), no view returns them,
    // and no other contract, lens, script or test names them.
    //
    // `transient` is VALUE-TYPES-ONLY in solc 0.8.28, so the two draw ARRAYS
    // keep a manual transient layout: the length in a transient variable here,
    // the elements at `_DRAW_{V,P}_BASE + i` through `_drawGet`/`_drawSet`.
    uint256 internal transient _drawVLen;
    uint256 internal transient _drawPLen;
    bytes32 internal transient _drawAsset;
    uint256 internal transient _drawPremium;
    bool internal transient _drawOpen;

    /// @dev Transient element bases for the two draw arrays. Keccak-derived, so
    ///      they are disjoint from the compiler-assigned transient slots
    ///      (0,1,2,…) of the five variables above.
    uint256 private constant _DRAW_V_BASE = uint256(keccak256("membrane.LqProfileRegistry.draw.v"));
    uint256 private constant _DRAW_P_BASE = uint256(keccak256("membrane.LqProfileRegistry.draw.p"));

    /// @dev Element read of a manual transient array. Every index this contract
    ///      reads is provably in range (`_creditLeg` iterates `i < len`), so the
    ///      absence of solc's array bounds check is not observable.
    function _drawGet(uint256 base, uint256 i) private view returns (uint256 v) {
        assembly ("memory-safe") {
            v := tload(add(base, i))
        }
    }

    /// @dev Element write of a manual transient array. Indices are in range for
    ///      the same reason (`_fillLeg` writes `i < n`, the length it just set).
    function _drawSet(uint256 base, uint256 i, uint256 v) private {
        assembly ("memory-safe") {
            tstore(add(base, i), v)
        }
    }

    // -----------------------------------------------------------------
    // Leg errors. Selectors are deliberately IDENTICAL to the ones `LiqQueue`
    // declares: a revert raised in here bubbles through the queue's forwarder
    // unchanged, so `LiqQueue.LegExceedsPrincipal.selector` still matches.
    // -----------------------------------------------------------------
    error ZeroAmount();
    error PremiumAboveMax(uint256 premium, uint256 max);
    error BidTooSmall(uint256 amount, uint256 minimumBid);
    error VirtualSlotFull(bytes32 asset, uint256 premium);
    error TooManyLegs(uint256 cap);
    error LegExceedsPrincipal(uint256 requested, uint256 principal);
    error BidNotFound(uint256 bidId);
    error NotBidOwner(address caller, address owner);
    error NoOpenDraw();

    event LegSeated(bytes32 indexed asset, uint256 indexed bidId, address indexed user, uint256 premium, uint256 amount);
    event LegShrunk(bytes32 indexed asset, uint256 indexed bidId, address indexed user, uint256 amount);
    event LegFilled(
        bytes32 indexed asset, uint256 indexed premium, address indexed depositor, bool junior, uint256 drawn, uint256 collateral
    );
    event LegClaimAccrued(bytes32 indexed asset, address indexed bidder, uint256 indexed bidId, uint256 amount);
    event BiddingPrincipalMoved(address indexed depositor, uint256 amount, bool up, uint256 principal);

    // =================================================================
    // Leg book — election / retraction
    // =================================================================

    /// @dev HP-53 — THE ONE election path, shared by BOTH capital sources.
    ///      Principal accounting is IDENTICAL; only where the capital lives and
    ///      which shadow `base` the leg is seated in differ. The bound is PER
    ///      LEG, deliberately NOT summed across legs: the principal is committed
    ///      IN FULL to every leg it elects, which is the point of HP-50.
    function legElect(
        bytes32 asset,
        uint256 premium,
        uint256 amount,
        address depositor,
        bool junior,
        bytes32 trancheAsset,
        bool phy,
        uint256 maxPremium,
        uint256 minimumBid
    ) external onlyLiquidator returns (uint256 bidId) {
        if (amount == 0) revert ZeroAmount();
        if (depositor == address(0)) revert ZeroAddress();
        bytes32 src = _srcKey(depositor, trancheAsset, junior, phy);
        uint256 principal =
            phy ? biddingPrincipal[depositor] : ILqLegStake(virtualSeeder).userStakeCdt(depositor, trancheAsset, junior);
        uint256 newLeg = _legAmountOf(src, asset, premium) + amount;
        if (newLeg > principal) revert LegExceedsPrincipal(newLeg, principal);

        bidId = _seatLeg(
            asset,
            premium,
            amount,
            depositor,
            junior,
            trancheAsset,
            src,
            phy ? PHY_SLOT_BASE : VIRTUAL_SLOT_BASE,
            maxPremium,
            minimumBid
        );
        // VIRT only: the aggregate seed ledger + HP-51 pot clamp stay in
        // lockstep. PHY capital is not pot-backed — the escrow IS the truth.
        // This used to be an EXTERNAL `adjustSeed` call from the queue; it is
        // now an internal write in the same contract, which is exactly the
        // VIRT/PHY asymmetry the move was meant to close.
        if (!phy) _seedVirtual(asset, premium, int256(amount));
    }

    /// @dev The mirror of `legElect`. Shrinks ONE leg only; the shared principal
    ///      is untouched and keeps backing the principal's other legs.
    function legRetract(
        bytes32 asset,
        uint256 premium,
        address depositor,
        bool junior,
        bytes32 trancheAsset,
        uint256 amount,
        bool phy
    ) external onlyLiquidator returns (uint256 retracted) {
        bytes32 src = _srcKey(depositor, trancheAsset, junior, phy);
        retracted = _shrinkLeg(src, asset, premium, amount, phy ? PHY_SLOT_BASE : VIRTUAL_SLOT_BASE);
        if (retracted == 0) return 0;
        if (!phy) _seedVirtual(asset, premium, -int256(retracted));
        emit LegShrunk(asset, _legBidId(src, asset, premium), depositor, retracted);
    }

    /// @dev Move the PHY shared principal. `!up` shrinks BELIEVED DEPTH ON EVERY
    ///      ACTIVE LEG FIRST (`bytes32(0)` = "no leg is the filled leg", so all
    ///      are patched) and only then lets the caller release the CDT — no leg
    ///      is ever left believing capital that has already walked out of the
    ///      door. That ordering is load-bearing and is why the check and the
    ///      depletion both live on THIS side of the call.
    function legPrincipalMove(address who, uint256 amount, bool up)
        external
        onlyLiquidator
        returns (uint256 principal)
    {
        if (amount == 0) revert ZeroAmount();
        principal = biddingPrincipal[who];
        if (up) {
            principal += amount;
            biddingEscrowTotal += amount;
        } else {
            if (amount > principal) revert LegExceedsPrincipal(amount, principal);
            _depleteOtherLegs(
                _srcKey(who, bytes32(0), false, true), bytes32(0), type(uint256).max, amount, PHY_SLOT_BASE
            );
            principal -= amount;
            biddingEscrowTotal -= amount;
        }
        biddingPrincipal[who] = principal;
        emit BiddingPrincipalMoved(who, amount, up, principal);
    }

    // -----------------------------------------------------------------
    // Leg book — internals
    // -----------------------------------------------------------------

    /// @dev A principal's identity. VIRT principals are `(depositor,
    ///      trancheAsset, junior)` tranche positions; the PHY principal is the
    ///      depositor's single escrow pool.
    function _srcKey(address u, bytes32 trancheAsset, bool junior, bool phy) internal pure returns (bytes32) {
        return phy ? keccak256(abi.encode(u, uint8(1))) : keccak256(abi.encode(u, trancheAsset, junior));
    }

    function _legKey(bytes32 src, bytes32 asset, uint256 premium) internal pure returns (bytes32) {
        return keccak256(abi.encode(src, asset, premium));
    }

    function _legBidId(bytes32 src, bytes32 asset, uint256 premium) internal view returns (uint256) {
        uint256 idp = legBidIdPlus1[_legKey(src, asset, premium)];
        return idp == 0 ? 0 : idp - 1;
    }

    /// @dev The principal's CURRENT believed depth on one leg (0 if unelected).
    function _legAmountOf(bytes32 src, bytes32 asset, uint256 premium) internal view returns (uint256) {
        uint256 idp = legBidIdPlus1[_legKey(src, asset, premium)];
        if (idp == 0) return 0;
        LegLoc memory loc = legIndex[asset][idp - 1];
        if (!loc.exists) return 0;
        return legSlots[asset][loc.slotIdx].bids[loc.indexPlusOne - 1].amount;
    }

    /// @dev Create or grow a principal's leg in a shadow slot. Identical for
    ///      VIRT and PHY — only `base` differs.
    function _seatLeg(
        bytes32 asset,
        uint256 premium,
        uint256 amount,
        address depositor,
        bool junior,
        bytes32 trancheAsset,
        bytes32 src,
        uint256 base,
        uint256 maxPremium,
        uint256 minimumBid
    ) internal returns (uint256 bidId) {
        if (premium > maxPremium) revert PremiumAboveMax(premium, maxPremium);

        LegSlot storage vs = legSlots[asset][base + premium];
        bytes32 lk = _legKey(src, asset, premium);
        uint256 idp = legBidIdPlus1[lk];
        if (idp != 0) {
            bidId = idp - 1;
            LegLoc memory loc = legIndex[asset][bidId];
            vs.bids[loc.indexPlusOne - 1].amount += amount;
        } else {
            // Dust floor on a NEW bidder (top-ups are exempt, exactly as
            // `submitBid` floors only the initial escrow). Without it, 32
            // dust-stake addresses could squat the slot's bounded walk and lock
            // real depositors out — the same DoS `minimumBid` closes for
            // escrowed bids (LQ-D-08 / Finding #16).
            if (amount < minimumBid) revert BidTooSmall(amount, minimumBid);
            if (vs.bids.length >= MAX_LEG_BIDS_PER_SLOT) revert VirtualSlotFull(asset, premium);
            PrincipalLeg[] storage legs = principalLegs[src];
            if (legs.length >= MAX_LEGS_PER_PRINCIPAL) revert TooManyLegs(MAX_LEGS_PER_PRINCIPAL);

            bidId = LEG_BID_ID_BASE + legBidSeq;
            legBidSeq = legBidSeq + 1;

            LegBid memory b;
            b.user = depositor;
            b.id = bidId;
            b.amount = amount;
            b.junior = junior;
            b.trancheAsset = trancheAsset;
            vs.bids.push(b);
            legIndex[asset][bidId] =
                LegLoc({slotIdx: base + premium, indexPlusOne: vs.bids.length, exists: true});
            legBidIdPlus1[lk] = bidId + 1;
            legs.push(PrincipalLeg({asset: asset, premium: premium}));
        }
        vs.totalBidAmount += amount;
        legMask[asset] |= uint256(1) << premium;
        emit LegSeated(asset, bidId, depositor, premium, amount);
    }

    /// @dev Shrink one leg's believed depth; retire the bid when it hits zero.
    function _shrinkLeg(bytes32 src, bytes32 asset, uint256 premium, uint256 amount, uint256 base)
        internal
        returns (uint256 retracted)
    {
        bytes32 lk = _legKey(src, asset, premium);
        uint256 idp = legBidIdPlus1[lk];
        if (idp == 0 || amount == 0) return 0;
        uint256 bidId = idp - 1;
        LegLoc memory loc = legIndex[asset][bidId];
        if (!loc.exists) return 0;

        LegSlot storage vs = legSlots[asset][base + premium];
        uint256 idx = loc.indexPlusOne - 1;
        LegBid storage b = vs.bids[idx];

        retracted = amount > b.amount ? b.amount : amount;
        if (retracted == 0) return 0;
        b.amount -= retracted;
        vs.totalBidAmount -= retracted;
        if (b.amount == 0) _closeLeg(asset, premium, vs, idx, bidId, src, base);
    }

    /// @dev THE HP-50 CORE — EAGER CROSS-LEG DEPLETION. `amount` of the shared
    ///      principal has just been consumed (or withdrawn) on
    ///      `(filledAsset, filledPremium)`; every OTHER leg of the SAME
    ///      principal must IMMEDIATELY stop believing it still has that CDT.
    ///      Saturating subtraction keeps every leg at `<= remaining principal`,
    ///      which is exactly the inductive step that bounds
    ///      `Σ fills across all legs <= the principal`.
    ///
    ///      Iterated tail→head because `_closeLeg` swap-and-pops the leg list,
    ///      so a removal can never disturb an unvisited index.
    function _depleteOtherLegs(
        bytes32 src,
        bytes32 filledAsset,
        uint256 filledPremium,
        uint256 amount,
        uint256 base
    ) internal {
        if (amount == 0) return;
        PrincipalLeg[] storage legs = principalLegs[src];
        for (uint256 i = legs.length; i > 0; --i) {
            PrincipalLeg memory L = legs[i - 1];
            if (L.asset == filledAsset && L.premium == filledPremium) continue;
            uint256 cut = _shrinkLeg(src, L.asset, L.premium, amount, base);
            // The aggregate seed ledger's per-slot belief must fall in lockstep
            // with the leg book's, or the `min(shadow, seed)` cross-check in
            // `_legDepth` would go stale.
            if (cut > 0 && base == VIRTUAL_SLOT_BASE) {
                _seedVirtual(L.asset, L.premium, -int256(cut));
            }
        }
    }

    /// @dev Retire an exhausted leg bid: migrate any un-claimed collateral into
    ///      the depositor's `legClaimable` aggregate (drained by the queue's
    ///      `claimLiquidations`), then pop the record so the bounded fill walk
    ///      stays short.
    function _closeLeg(
        bytes32 asset,
        uint256 premium,
        LegSlot storage vs,
        uint256 idx,
        uint256 bidId,
        bytes32 src,
        uint256 base
    ) internal {
        LegBid storage b = vs.bids[idx];
        address depositor = b.user;
        uint256 owed = b.pending;
        if (owed > 0) {
            legClaimable[asset][depositor] += owed;
            emit LegClaimAccrued(asset, depositor, bidId, owed);
        }
        delete legBidIdPlus1[_legKey(src, asset, premium)];
        _dropLeg(src, asset, premium);
        _removeLegBid(asset, bidId, base + premium, idx);
    }

    /// @dev Swap-and-pop a leg out of the principal's leg list.
    function _dropLeg(bytes32 src, bytes32 asset, uint256 premium) internal {
        PrincipalLeg[] storage legs = principalLegs[src];
        uint256 n = legs.length;
        for (uint256 i = 0; i < n; ++i) {
            if (legs[i].asset == asset && legs[i].premium == premium) {
                if (i != n - 1) legs[i] = legs[n - 1];
                legs.pop();
                return;
            }
        }
    }

    /// @dev O(1) leg-bid removal via swap-and-pop. Re-keys the moved bid.
    function _removeLegBid(bytes32 asset, uint256 bidId, uint256 slotIdx, uint256 idx) internal {
        LegBid[] storage list = legSlots[asset][slotIdx].bids;
        uint256 last = list.length - 1;
        if (idx != last) {
            LegBid memory tail = list[last];
            list[idx] = tail;
            legIndex[asset][tail.id].indexPlusOne = idx + 1;
        }
        list.pop();
        delete legIndex[asset][bidId];
        // Q68: clear the slot's bit when its LAST leg bid of either kind left.
        if (last == 0) {
            uint256 premium = slotIdx % VIRTUAL_SLOT_BASE;
            uint256 sibling = (slotIdx >= PHY_SLOT_BASE ? VIRTUAL_SLOT_BASE : PHY_SLOT_BASE) + premium;
            if (legSlots[asset][sibling].bids.length == 0) legMask[asset] &= ~(uint256(1) << premium);
        }
    }

    // =================================================================
    // Leg book — depth
    // =================================================================

    /// @dev Believed depth of ONE leg at ONE slot.
    ///      VIRT is cross-checked against the aggregate seed ledger (`min` of
    ///      the two — the safe direction if they ever drift) and clamped by the
    ///      walk's remaining global pot budget. PHY needs no pot clamp: the CDT
    ///      is really escrowed, so the shadow slot's own total IS the ground
    ///      truth (floored at election by `biddingPrincipal`, eagerly shrunk by
    ///      every cross-leg fill), bounded only by Σ unconsumed principal.
    ///      Understatement is the safe direction — a slot never gets to believe
    ///      CDT another slot, or another ASSET's slot, already spent.
    function _legDepth(bytes32 asset, uint256 premium, uint256 base, uint256 budget)
        internal
        view
        returns (uint256 d)
    {
        if (budget == 0) return 0;
        d = legSlots[asset][base + premium].totalBidAmount;
        if (base == VIRTUAL_SLOT_BASE) {
            uint256 seed = _seedDepthOf(asset, premium);
            if (seed < d) d = seed;
        }
        if (d > budget) d = budget;
    }

    /// @dev Σ believed depth of ONE leg across an asset's tiers, under that
    ///      leg's single global budget. One principal backs every tier of every
    ///      asset at once, so the sum of per-tier elections is a NOTIONAL number
    ///      and MUST NOT be advertised as consumable.
    function _legSupplyOne(bytes32 asset, uint256 maxPremium, uint256 base, uint256 budget)
        internal
        view
        returns (uint256 total)
    {
        if (budget == 0) return 0;
        bool virt = base == VIRTUAL_SLOT_BASE;
        // Q68: only the slots that hold a leg bid, lowest first.
        for (uint256 m = legMask[asset] & ((uint256(2) << maxPremium) - 1); m != 0; m &= m - 1) {
            uint256 p = OZMath.log2(m & (~m + 1));
            uint256 d = legSlots[asset][base + p].totalBidAmount;
            if (virt) {
                uint256 seed = _seedDepthOf(asset, p);
                if (seed < d) d = seed;
            }
            total += d;
            if (total >= budget) return budget;
        }
    }

    function legSupply(bytes32 asset, uint256 maxPremium, uint256 potBudget, uint256 phyBudget)
        external
        view
        returns (uint256 vTotal, uint256 pTotal)
    {
        vTotal = _legSupplyOne(asset, maxPremium, VIRTUAL_SLOT_BASE, potBudget);
        pTotal = _legSupplyOne(asset, maxPremium, PHY_SLOT_BASE, phyBudget);
    }

    function legDepthAt(bytes32 asset, uint256 premium, uint256 potBudget, uint256 phyBudget)
        external
        view
        returns (uint256 vDepth, uint256 pDepth)
    {
        vDepth = _legDepth(asset, premium, VIRTUAL_SLOT_BASE, potBudget);
        pDepth = _legDepth(asset, premium, PHY_SLOT_BASE, phyBudget);
    }

    /// @dev Q68 — pick the leading leg bids of ONE kind at ONE slot that fit
    ///      `work`. Cost of a leg = base + extra × (other legs of its principal),
    ///      which is the measured shape of `_fillLeg` + `_depleteOtherLegs`.
    ///      Depth is clamped exactly as `_legDepth` clamps it. A zero `budget`
    ///      means the kind cannot fill at all, so nothing is included or charged.
    function _legChunk(bytes32 asset, uint256 premium, uint256 base, uint256 budget, uint256 work)
        internal
        view
        returns (_Chunk memory k)
    {
        if (budget == 0) return k;
        bool virt = base == VIRTUAL_SLOT_BASE;
        LegBid[] storage bids = legSlots[asset][base + premium].bids;
        uint256 n = bids.length;
        for (; k.m < n; ++k.m) {
            LegBid storage b = bids[k.m];
            bytes32 src = virt ? _srcKey(b.user, b.trancheAsset, b.junior, false) : _srcKey(b.user, bytes32(0), false, true);
            uint256 others = principalLegs[src].length;
            if (others != 0) others -= 1;
            uint256 c = virt ? W_VIRT + W_VIRT_X * others : W_PHY + W_PHY_X * others;
            if (k.used + c > work) {
                k.more = true;
                break;
            }
            k.used += c;
            k.sum += b.amount;
        }
        k.depth = k.sum;
        if (virt) {
            uint256 seed = _seedDepthOf(asset, premium);
            if (seed < k.depth) k.depth = seed;
        }
        if (k.depth > budget) k.depth = budget;
    }

    /// @notice Q68 — what `legConsume` would believe at one slot under a work
    ///         allowance: the two leg depths, the work they cost, and whether a
    ///         leg was left out. Read by the queue's `liquidationReach`.
    function legPlan(bytes32 asset, uint256 premium, uint256 potBudget, uint256 phyBudget, uint256 work)
        external
        view
        returns (uint256 vDepth, uint256 pDepth, uint256 used, bool more)
    {
        (_Chunk memory v, _Chunk memory ph, uint256 u) = _legChunks(asset, premium, potBudget, phyBudget, work);
        return (v.depth, ph.depth, u, v.more || ph.more);
    }

    /// @dev Q68 — both kinds at one slot. VIRT is planned first, PHY gets what
    ///      is left. `W_LEGSLOT` is held back first and charged when a leg fits.
    function _legChunks(bytes32 asset, uint256 premium, uint256 potBudget, uint256 phyBudget, uint256 work)
        internal
        view
        returns (_Chunk memory v, _Chunk memory ph, uint256 used)
    {
        uint256 w = work > W_LEGSLOT ? work - W_LEGSLOT : 0;
        v = _legChunk(asset, premium, VIRTUAL_SLOT_BASE, potBudget, w);
        ph = _legChunk(asset, premium, PHY_SLOT_BASE, phyBudget, w - v.used);
        used = v.used + ph.used;
        if (v.m + ph.m != 0) used += W_LEGSLOT;
    }

    // =================================================================
    // Leg book — the fill
    // =================================================================

    /// @notice HP-50 — split ONE premium slot's consumption across the three
    ///         capital sources sharing it and fill the two legs. Strictly
    ///         pro-rata by depth: there is NO priority between an escrowed bid,
    ///         a transmuter-backed leg and a direct-depositor leg, and no
    ///         junior/senior ordering (owner: "from the user perspective its all
    ///         prorata"). Rounding is floored on the two legs, which is the
    ///         pro-protocol direction; any residue the escrowed leg cannot
    ///         absorb is handed back to whichever leg still has headroom, and
    ///         anything nobody can absorb simply shrinks the consumption.
    /// @param  escrowedTotal the queue's OWN escrowed depth at this slot — the
    ///         one input to the split this book cannot see for itself.
    function legConsume(
        bytes32 asset,
        uint256 premium,
        uint256 escrowedTotal,
        uint256 cdtBudget,
        uint256 potBudget,
        uint256 phyBudget,
        uint256 work
    )
        external
        onlyLiquidator
        returns (
            uint256 consume,
            uint256 nPart,
            uint256 vFilled,
            uint256 pFilled,
            uint256 vRequested,
            uint256 used,
            bool more
        )
    {
        // Open the draw record for the paired `legCredit`. Zeroing the two
        // lengths is exactly what `delete _drawV` / `delete _drawP` did: the
        // arrays become empty and their old elements unreachable.
        _drawVLen = 0;
        _drawPLen = 0;
        _drawAsset = asset;
        _drawPremium = premium;
        _drawOpen = true;

        // Q68: only the legs that fit `work` take part in this call. VIRT is
        // planned first, PHY gets what is left. A leg left out reports `more`,
        // and the queue stops its walk at this slot.
        _Chunk memory kv;
        _Chunk memory kp;
        (kv, kp, used) = _legChunks(asset, premium, potBudget, phyBudget, work);
        more = kv.more || kp.more;
        uint256 vDepth = kv.depth;
        uint256 pDepth = kp.depth;
        uint256 slotDepth = escrowedTotal + vDepth + pDepth;
        if (slotDepth == 0) return (0, 0, 0, 0, 0, used, more);

        uint256 c = slotDepth < cdtBudget ? slotDepth : cdtBudget;
        uint256 vPart = vDepth == 0 ? 0 : OZMath.mulDiv(c, vDepth, slotDepth);
        uint256 pPart = pDepth == 0 ? 0 : OZMath.mulDiv(c, pDepth, slotDepth);
        nPart = c - vPart - pPart;
        if (nPart > escrowedTotal) {
            // Floor-rounding residue: hand it to a leg with headroom.
            uint256 excess = nPart - escrowedTotal;
            nPart = escrowedTotal;
            uint256 head = vDepth - vPart;
            uint256 add = excess < head ? excess : head;
            vPart += add;
            excess -= add;
            head = pDepth - pPart;
            add = excess < head ? excess : head;
            pPart += add;
            excess -= add;
            c -= excess; // nobody can absorb it — consume less
        }
        vRequested = vPart;

        // Fill the two legs; a shortfall shrinks the consumption.
        if (vPart != 0) {
            vFilled = _fillLeg(asset, premium, vPart, VIRTUAL_SLOT_BASE, kv.m, kv.sum);
            if (vFilled < vPart) c -= (vPart - vFilled);
        }
        if (pPart != 0) {
            pFilled = _fillLeg(asset, premium, pPart, PHY_SLOT_BASE, kp.m, kp.sum);
            if (pFilled < pPart) c -= (pPart - pFilled);
        }
        consume = c;
    }

    /// @dev Consume `want` of one leg's depth and source the real CDT.
    ///
    ///      TWO independent deflations, both in the never-overstate direction:
    ///        (1) VIRT re-clamps to the LIVE `pot × 80%`, so a pot drained
    ///            between advertisement and fill shrinks the grant;
    ///        (2) each depositor's own draw is clamped to THEIR remaining stake
    ///            (VIRT) or principal (PHY), so a depositor who exited since
    ///            electing simply under-delivers. Never a phantom fill.
    ///
    ///      Split within the slot is PRO-RATA by bid size. The requested share
    ///      is removed from the bid whether or not the draw honoured it in full:
    ///      capacity that cannot be delivered was never real, and dropping it
    ///      keeps belief and ledger in lockstep.
    ///
    ///      HP-50: after each per-bid consumption the SAME principal's depth on
    ///      EVERY OTHER LEG is eagerly shrunk by the consumed amount. That is
    ///      the cross-asset core: a WETH fill immediately reduces what the WBTC
    ///      and ATOM queues believe the same capital can honour.
    ///      Q68: the fill runs over the first `n` leg bids only (the chunk the
    ///      work allowance admitted), pro-rata over THEIR sum `vTotal`. With
    ///      every leg admitted this is the whole slot, exactly as before.
    function _fillLeg(bytes32 asset, uint256 premium, uint256 want, uint256 base, uint256 n, uint256 vTotal)
        internal
        returns (uint256 filled)
    {
        bool virt = base == VIRTUAL_SLOT_BASE;
        LegSlot storage vs = legSlots[asset][base + premium];

        // Same effect as the old `drawn.push(0)` x n against a freshly
        // `delete`d storage array: length n, every element zero. Set BEFORE the
        // early return, exactly as the push loop was, so a zero-depth leg still
        // leaves a length-n all-zero record for `_creditLeg` to walk.
        uint256 drawBase = virt ? _DRAW_V_BASE : _DRAW_P_BASE;
        if (virt) _drawVLen = n;
        else _drawPLen = n;
        for (uint256 i = 0; i < n; ++i) {
            _drawSet(drawBase, i, 0);
        }
        if (vTotal == 0 || n == 0) return 0;

        uint256 granted = virt ? _liquidateVirtual(asset, premium, want) : want;
        // Defensive: never believe the ledger over-reported past what we asked.
        if (granted > want) granted = want;
        if (granted > vTotal) granted = vTotal;
        if (granted == 0) return 0;

        uint256 remaining = granted;
        for (uint256 i = 0; i < n && remaining > 0; ++i) {
            LegBid storage b = vs.bids[i];
            uint256 share = i + 1 == n ? remaining : OZMath.mulDiv(granted, b.amount, vTotal);
            if (share > b.amount) share = b.amount;
            if (share > remaining) share = remaining;
            if (share == 0) continue;

            address u = b.user;
            bytes32 src;
            uint256 got;
            if (virt) {
                bytes32 tAsset = b.trancheAsset;
                bool jr = b.junior;
                src = _srcKey(u, tAsset, jr, false);
                // HP-51/C6: the CDT comes OFF THE DEPOSITOR'S TRANCHE POSITION —
                // `(trancheAsset, junior)`, DECOUPLED from `asset` — through the
                // queue's shim, because the Transmuter's draw authority is
                // frozen at the queue.
                got = ILqLegDraw(liquidator).drawForLeg(u, tAsset, jr, share);
                if (got > share) got = share; // defensive: never over-credit
            } else {
                src = _srcKey(u, bytes32(0), false, true);
                // PHY: the principal is already escrowed, so there is no
                // external draw — the ledger debit here is the whole spend, and
                // the matching custody debit happens once, in the queue's burn.
                uint256 principal = biddingPrincipal[u];
                got = share > principal ? principal : share;
                biddingPrincipal[u] = principal - got;
                biddingEscrowTotal -= got;
            }
            b.amount -= share;
            remaining -= share;
            _drawSet(drawBase, i, got);
            filled += got;

            // THE HP-50 EAGER CROSS-LEG PATCH. Deplete by `share` (what this leg
            // stopped believing), which is >= `got`, so the other legs can only
            // ever UNDERSTATE — the safe direction.
            _depleteOtherLegs(src, asset, premium, share, base);
        }
        vs.totalBidAmount -= (granted - remaining);
    }

    /// @notice Attribute a filled slot's collateral back to the depositors that
    ///         funded it, in EXACTLY the proportion their capital delivered CDT
    ///         — i.e. at the same collateral-per-CDT rate every escrowed bid in
    ///         the slot receives. Credited to each depositor's own leg record,
    ///         so the queue's `claimLiquidations` pays THEM.
    function legCredit(bytes32 asset, uint256 premium, uint256 vColl, uint256 pColl) external onlyLiquidator {
        if (!_drawOpen || asset != _drawAsset || premium != _drawPremium) revert NoOpenDraw();
        _creditLeg(asset, premium, vColl, VIRTUAL_SLOT_BASE);
        _creditLeg(asset, premium, pColl, PHY_SLOT_BASE);
        _drawVLen = 0;
        _drawPLen = 0;
        _drawOpen = false;
    }

    /// @dev Iterated tail→head so the swap-and-pop never disturbs an unvisited
    ///      index. Floor rounding leaves at most `n` wei of dust unattributed —
    ///      never over-attributed.
    function _creditLeg(bytes32 asset, uint256 premium, uint256 coll, uint256 base) internal {
        bool virt = base == VIRTUAL_SLOT_BASE;
        uint256 drawBase = virt ? _DRAW_V_BASE : _DRAW_P_BASE;
        uint256 n = virt ? _drawVLen : _drawPLen;
        uint256 filled;
        for (uint256 i = 0; i < n; ++i) {
            filled += _drawGet(drawBase, i);
        }
        if (filled == 0) return;

        LegSlot storage vs = legSlots[asset][base + premium];
        for (uint256 i = n; i > 0; --i) {
            uint256 idx = i - 1;
            LegBid storage b = vs.bids[idx];
            uint256 got = _drawGet(drawBase, idx);
            uint256 c = (got == 0 || coll == 0) ? 0 : OZMath.mulDiv(coll, got, filled);
            if (c > 0) b.pending += c;
            if (got > 0) {
                emit LegFilled(asset, premium, b.user, b.junior, got, c);
            }
            if (b.amount == 0) {
                bytes32 src = virt
                    ? _srcKey(b.user, b.trancheAsset, b.junior, false)
                    : _srcKey(b.user, bytes32(0), false, true);
                _closeLeg(asset, premium, vs, idx, b.id, src, base);
            }
        }
    }

    // =================================================================
    // Leg book — claim
    // =================================================================

    /// @notice Drain and zero a depositor's accrued winnings from CLOSED legs.
    ///         Called from the queue's ordinary `claimLiquidations`, which is
    ///         what makes "the depositor claims through the ordinary path" true.
    function legClaim(bytes32 asset, address who) external onlyLiquidator returns (uint256 owed) {
        owed = legClaimable[asset][who];
        if (owed > 0) legClaimable[asset][who] = 0;
    }

    /// @notice Claim ONE live leg bid's accrued collateral.
    function legClaimBid(bytes32 asset, uint256 bidId, address claimant)
        external
        onlyLiquidator
        returns (uint256 owed)
    {
        LegLoc memory loc = legIndex[asset][bidId];
        if (!loc.exists) revert BidNotFound(bidId);
        LegBid storage b = legSlots[asset][loc.slotIdx].bids[loc.indexPlusOne - 1];
        if (b.user != claimant) revert NotBidOwner(claimant, b.user);
        owed = b.pending;
        if (owed > 0) b.pending = 0;
    }

    // =================================================================
    // Leg book — views
    // =================================================================

    function biddingPrincipalOf(address who) external view returns (uint256) {
        return biddingPrincipal[who];
    }

    function biddingEscrowTotalOf() external view returns (uint256) {
        return biddingEscrowTotal;
    }

    /// @notice A principal's live leg: its bid id and remaining believed depth.
    function legBidOf(address depositor, bytes32 trancheAsset, bool junior, bool phy, bytes32 asset, uint256 premium)
        external
        view
        returns (uint256 bidId, uint256 amount)
    {
        bytes32 src = _srcKey(depositor, trancheAsset, junior, phy);
        uint256 idp = legBidIdPlus1[_legKey(src, asset, premium)];
        if (idp == 0) return (0, 0);
        bidId = idp - 1;
        LegLoc memory loc = legIndex[asset][bidId];
        if (!loc.exists) return (bidId, 0);
        amount = legSlots[asset][loc.slotIdx].bids[loc.indexPlusOne - 1].amount;
    }

    /// @notice Distinct principals holding a leg at one slot.
    function legBidCount(bytes32 asset, uint256 premium, bool phy) external view returns (uint256) {
        return legSlots[asset][(phy ? PHY_SLOT_BASE : VIRTUAL_SLOT_BASE) + premium].bids.length;
    }

    /// @notice Un-claimed collateral accrued to ONE leg bid.
    function legPending(bytes32 asset, uint256 bidId) external view returns (uint256) {
        LegLoc memory loc = legIndex[asset][bidId];
        if (!loc.exists) return 0;
        return legSlots[asset][loc.slotIdx].bids[loc.indexPlusOne - 1].pending;
    }

    /// @notice One leg bid by position — the leg-side twin of
    ///         `LiqQueue.getActiveBid`, for tests and tooling.
    function legBidAt(bytes32 asset, uint256 premium, bool phy, uint256 idx)
        external
        view
        returns (address user, uint256 id, uint256 amount, uint256 pending, bool junior, bytes32 trancheAsset)
    {
        LegBid storage b = legSlots[asset][(phy ? PHY_SLOT_BASE : VIRTUAL_SLOT_BASE) + premium].bids[idx];
        return (b.user, b.id, b.amount, b.pending, b.junior, b.trancheAsset);
    }

    /// @notice Believed leg depth seated at one shadow slot, UNCLAMPED.
    function legSlotTotal(bytes32 asset, uint256 premium, bool phy) external view returns (uint256) {
        return legSlots[asset][(phy ? PHY_SLOT_BASE : VIRTUAL_SLOT_BASE) + premium].totalBidAmount;
    }

    /// @notice How many legs a principal currently has elected.
    function legCountOf(address depositor, bytes32 trancheAsset, bool junior, bool phy)
        external
        view
        returns (uint256)
    {
        return principalLegs[_srcKey(depositor, trancheAsset, junior, phy)].length;
    }
}
