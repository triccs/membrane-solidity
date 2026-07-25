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
    ///         in production the wired `Transmuter`. Registration/deposit stay
    ///         permissionless — only the protocol-owned aggregate seed is gated
    ///         (so the combo-dedupe surface can't be griefed out from under it).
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
    ///         the LQ/transmuter consumer wired in W6. Registration and deposits
    ///         stay permissionless (users self-serve); only the value-moving
    ///         liquidation paths are gated. Zero until W6 ⇒ liquidation reverts.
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
    // =================================================================

    /// @notice Register a profile electing `assets[i] -> tiers[i]` with an
    ///         initial physical/virtual deposit. Resolves displacement per
    ///         elected slot (HP-52b): a full slot displaces its smallest
    ///         incumbent if the newcomer outgrows it, else the newcomer's own
    ///         leg on that slot starts paused. DEDUPE: one profile per combo.
    /// @dev    `assets` MUST be strictly ascending (canonical combo form; also
    ///         forbids a duplicate asset in one combo). `escrow` 0=PHY, 1=VIRT.
    function registerProfile(bytes32[] calldata assets, uint256[] calldata tiers, uint8 escrow, uint256 amount)
        external
        returns (uint256 id)
    {
        uint256 n = assets.length;
        // G13 (dust spam) is contained structurally: the registry DEDUPES combos
        // (a spammer cannot register duplicate strategies) and displacement-by-
        // size evicts the smallest incumbent, so dust cannot hold a slot against
        // any real profile. A nominal non-zero deposit is all that is required.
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
    function deposit(uint256 id, uint256 amount) external {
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
    function seedNative(bytes32 asset, uint256 tier, uint256 amount) external {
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
    function fundPot(uint256 amount) external {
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
    /// @dev    Authorized (`onlyVirtualSeeder`). Bypasses the permissionless
    ///         `registerProfile`/`deposit` path (and its combo-dedupe griefing
    ///         surface) because the seed is protocol-owned. Depth is advertised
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
    ///         consumes the registry's permissionless `seedNative` pool and every
    ///         permissionlessly-`registerProfile`'d cohort, none of which is
    ///         backed by CDT the LQ can actually draw. Consuming only the seed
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
    function reelect(uint256 id, bytes32 asset) external {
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
}
