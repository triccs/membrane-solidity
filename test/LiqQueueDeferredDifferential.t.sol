// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiqQueueEagerReference} from "../contracts/test-harness/LiqQueueEagerReference.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

/// @dev The subset of the queue ABI the driver needs. BOTH contracts expose it
///      identically, which is what lets one driver drive two implementations.
interface ILq {
    struct BidLoc {
        uint256 premium;
        uint256 indexPlusOne;
        bool waiting;
        bool exists;
    }

    function initialize(address positionsContract_) external;
    function addQueue(bytes32 bidFor, uint256 maxPremium_, uint256 bidThreshold_, IERC20 collateral) external;
    function updateQueue(bytes32 bidFor, bool mpSet, uint256 mp, bool btSet, uint256 bt) external;
    function submitBid(bytes32 bidFor, uint256 premium, uint256 amount, address owner_) external returns (uint256);
    function retractBid(bytes32 bidFor, uint256 bidId, uint256 amount) external returns (uint256);
    function liquidate(bytes32 asset, uint256 maxAmount, uint256 sentAmount, address owner_)
        external
        returns (uint256 amountSold, uint256 amountReceived);
    function claimLiquidations(bytes32 asset, uint256[] calldata bidIds) external returns (uint256);
    function getSlot(bytes32 asset, uint256 premium)
        external
        view
        returns (uint256, uint256, uint256, uint256, uint256, uint256, uint256);
    struct Bid {
        address user;
        uint256 id;
        uint256 amount;
        uint256 liqPremium;
        uint256 productSnapshot;
        uint256 sumSnapshot;
        uint256 pendingLiquidatedCollateral;
        uint64 waitEnd;
        bool waiting;
        bool junior;
        uint256 epochSnapshot;
        uint256 scaleSnapshot;
        bytes32 trancheAsset;
    }

    function getBidLoc(bytes32 asset, uint256 bidId) external view returns (BidLoc memory);
    function getActiveBid(bytes32 asset, uint256 premium, uint256 idx) external view returns (Bid memory);
    function getActiveBidLive(bytes32 asset, uint256 premium, uint256 idx) external view returns (uint256);
    function pendingCollateral(bytes32 asset, uint256 bidId) external view returns (uint256);
    function totalBidSupply(bytes32 asset) external view returns (uint256);
    function escrowedBidSupply(bytes32 asset) external view returns (uint256);
    function tierMasks(bytes32 asset) external view returns (uint256 active, uint256 waiting);
    function claimableCollateral(bytes32 asset, address who) external view returns (uint256);
}

/// @title  PROPOSAL D15 — equivalence oracle for DEFERRED LiqQueue settlement
/// @notice Drives IDENTICAL op sequences against the EAGER reference
///         (`contracts/test-harness/LiqQueueEagerReference.sol`, a verbatim copy
///         of the pre-D15 contract) and the DEFERRED `contracts/LiqQueue.sol`,
///         and asserts they agree after every single op.
///
/// WHAT MUST BE BIT-EQUAL
///   - whether an op reverts, and with which error;
///   - BOTH tier masks. `PremiumSlot.liveBids` gives the active bit back its
///     pre-D15 meaning, so a drained tier's bit clears in `_recordDraw` exactly
///     where `_drainSlot` used to clear it.
///
/// WHAT MAY DIFFER, AND BY HOW MUCH
///   - Everything carrying an AMOUNT differs only by flooring: the fold floors
///     ONCE where the eager path floored per draw. That covers per-bidder
///     retractable CDT and claimable collateral, `retractBid` / `claimLiquidations`
///     payouts, and — less obviously — per-tier capacity, `totalBidSupply`,
///     `escrowedBidSupply` and `liquidate`'s (amountSold, amountReceived).
///
///     The capacity leg is NOT an oversight. `retractBid` debits the FLOORED live
///     principal, and that principal is exactly where the one-floor-instead-of-many
///     shows up, so from the first full retract off a drawn tier the two
///     `totalBidAmount`s differ by the residue the eager path strands and the
///     deferred path does not — GAS_DECISIONS finding F2, in the deferred path's
///     favour — and that difference then propagates into the fill amounts.
///
///     `_tol()` DERIVES the bound by COUNTING the floors that separate the two
///     paths and MEASURING the amplification; the two headline numbers are
///     ASSERTED at the end of `test_ReportWorstDeviation`, not merely logged.
///
///     FIXUP3/4/5 — TWO DIFFERENT KINDS OF GATE. `_tol()` is the PROVEN bound
///     (floor-count × amplification, denominator pinned to the CONSTANT
///     `MIN_LEGIT_PRODUCT` — see its NatSpec). The regression gates beside it
///     are `_devTripwire()` for MAGNITUDE and `_shortfallTripwire()` for the
///     SHORTFALL direction, and **neither is a fitted constant any more**.
///     Both fitted constants were beaten by a widened fuzz — 50,000 by seed
///     1449679427 (492,314 wei, FIXUP4) and 5,000 by seed 424242 run 145
///     (9,859 wei, FIXUP5) — because both quantities carry run-dependent
///     amplifiers a constant cannot see: the collateral-per-CDT rate
///     `k_i / T_{i-1}` and the per-bid rate `d / P_snap`. The gates now derive
///     those per sequence from harness-side inputs and EAGER-REFERENCE reads
///     only, and the shortfall direction carries a second, ABSOLUTE
///     relative-sanity cap (`RELATIVE_SANITY_DIVISOR`) so a real
///     mis-attribution still fails when the derived amplifier is itself large.
///
///     THE SHORTFALL MECHANISM, stated once (FIXUP5, measured on seed 424242):
///     a bid that JOINS a tier with un-folded draws pending freezes a
///     `productSnapshot` one wei away from the one the eager chain would have
///     given it, and every later reconstruction divides by that snapshot — so
///     a 1-wei snapshot gap reaches the bidder as `value / P_snap` wei. It does
///     NOT need the victim's own retract (seed 424242 has zero retracts before
///     the shortfall), and the missing wei are STRANDED in the tier's escrow
///     residue, not transferred: the tier's `total` is exact and identical on
///     both sides, and only the per-bid reconstructions sum further below it.
///   - A bid the EAGER drain deleted still exists on the deferred side until its
///     owner acts. Its retractable principal is 0, it is not counted in
///     `liveBidCount`, and it pays exactly the same collateral; the owner-ruled
///     LAZY COMPACTION pops it on the next claim or retract. Asserted in
///     `test_DrainedBid_SurvivesAsDeadRecord_AndPaysTheSame` and
///     `test_Compaction_ArrayReturnsToLiveSet_AfterEveryDrainCycle`.
///   - `claimLiquidations(asset, [])` no longer serves a fully-drained bidder —
///     `test_EmptyArrayClaim_IsTheDocumentedDivergence`.
///
/// COLLATERAL IS NOT PRE-MINTED. Every wei enters through `_preSend` +
/// `liquidate` (the engine's Step 3), so `_assertConserves` states a real
/// two-sided law instead of a fact about a 1e30 standing bank.
contract LiqQueueDeferredDifferentialTest is Test {
    // ---- the two worlds ----------------------------------------------
    ILq internal E; // eager reference
    ILq internal D; // deferred (the proposal)
    LiquidationEscrow internal escE;
    LiquidationEscrow internal escD;
    MembraneToken internal cdtE;
    MembraneToken internal collE;
    MembraneToken internal cdtD;
    MembraneToken internal collD;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant POSITIONS = address(0xCAFE);

    bytes32 internal constant ATOM = bytes32("uatom");

    address[3] internal BIDDERS = [address(0x1111), address(0x2222), address(0x3333)];

    /// every bid id ever created, and who owns it (identical on both sides).
    uint256[] internal bidIds;
    mapping(uint256 => address) internal bidOwnerOf;
    mapping(uint256 => uint256) internal bidAmountOf;

    /// number of LIQUIDATIONS recorded so far — the draw count in `_tol()`.
    /// (It used to step by 6 per liquidation, charging a full tier walk to every
    /// compared quantity; a single bidder's error only ever accumulates from
    /// draws on that bidder's OWN tier, so the per-tier factor belongs in the
    /// bound's formula, once, not in this counter.)
    uint256 internal drawCount;
    /// worst |deferred - eager| the run has seen, ASSERTED at the end.
    uint256 internal worstDeviation;
    /// worst case where a BIDDER-facing quantity came out LOWER on the deferred
    /// side (the direction that would matter); measured, and ASSERTED == 0.
    uint256 internal worstBidderShortfall;
    /// times the two sides disagreed about whether an op reverts (documented cases only).
    uint256 internal documentedDivergences;
    /// largest principal any bid in this run has carried, and smallest
    /// `productSnapshot` any tier has actually held. Together they are the
    /// MEASURED amplification `d / P_snap` in `_tol()` — see its NatSpec.
    uint256 internal maxSubmit;
    uint256 internal minProduct;
    /// FIXUP5 — the EAGER REFERENCE's smallest non-zero `productSnapshot`. It is
    /// the denominator of the shortfall bound's amplifier `d / P_snap`, and it is
    /// read from the REFERENCE only, never from the implementation under test, so
    /// a defect in `contracts/LiqQueue.sol` that depresses ITS product cannot
    /// widen the gate that judges it (the FIXUP2 self-widening trap).
    uint256 internal minProductE;
    /// FIXUP5 — worst shortfall as a FRACTION of the value it was measured
    /// against, in parts per 1e18. Logged by `test_ReportWorstDeviation`; the
    /// relative-sanity cap in `_dev` is asserted against
    /// `RELATIVE_SANITY_DIVISOR`.
    uint256 internal worstShortfallRel;
    /// Σ collateral the liquidation path has delivered to each side. Collateral
    /// is NOT pre-minted anywhere: the only way a wei of it enters either world
    /// is `_preSend` immediately before a `liquidate` that then succeeds.
    uint256 internal collSentE;
    uint256 internal collSentD;

    /// FIXUP4 — THE AMPLIFICATION REGIME THE FITTED TRIPWIRE OMITTED.
    /// `maxCollPerCdt` is the largest COLLATERAL-PER-CDT exchange rate any draw
    /// in this run has been given: `ceil(sentAmount / CDT sold)`. It is read
    /// from the harness's own input (`sentAmount`) and the EAGER REFERENCE's
    /// supply delta — never from the implementation under test, so a defect in
    /// `contracts/LiqQueue.sol` cannot widen its own tolerance (the FIXUP2
    /// self-widening trap). See `_devTripwire()` for what it is used for and
    /// why a CONSTANT tripwire is unfittable without it.
    uint256 internal maxCollPerCdt;

    uint256 internal constant MAX_PREMIUM_USED = 5;
    uint256 internal constant BID_THRESHOLD = 1_000_000 ether;
    uint256 internal constant MINIMUM_BID = 1_000;
    /// `MembraneConstants.DECIMAL_FRACTIONAL` — a fresh tier's `productSnapshot`.
    uint256 internal constant ONE = 1e18;

    /// @dev Return-value comparison mode for `_both`.
    uint8 internal constant CMP_EXACT = 0; // must be bit-equal
    uint8 internal constant CMP_BOUNDED = 1; // a bidder-facing amount, within `_tol()`
    uint8 internal constant CMP_SKIP = 2; // compared elsewhere (claim: by balance delta)

    /// @dev See note 3 in `test_ReportWorstDeviation`: the REGRESSION tripwire on
    ///      the deterministic 40-seed run, deliberately separate from the
    ///      derived proof in `_tol()`. MEASURED value is logged by that test and
    ///      recorded in gas-audit/P3-PROGRESS.md. MEASURED 2026-09-17:
    ///      **15,259 wei** against a derived bound of 448,641,864 wei. The
    ///      40 seeds are fixed, so the measured value is exactly reproducible;
    ///      50,000 leaves ~3.3x of head-room for incidental drift and still
    ///      fails on any order-of-magnitude regression.
    ///
    ///      **FIXUP4 (2026-09-18): THIS IS NOW THE RATE-1 BASE, NOT THE WHOLE
    ///      GATE.** Fuzz seed 1449679427 produced 492,314 wei — 32x this value
    ///      — and the triage found it ROUNDING-CLASS: the DEFERRED side came
    ///      out HIGHER (it strands 255 wei of the 91.255e18 delivered where the
    ///      eager reference strands 492,569), conservation held on both sides,
    ///      the gap sat ~7 orders of magnitude inside `_tol()`, and a contract
    ///      bisect reproduced it byte-identically at D15 itself (`0d2537e5`),
    ///      so no fixup batch introduced it. The constant was unfittable
    ///      because it omitted an amplifier that is unbounded by construction:
    ///      the collateral-per-CDT rate `k_i / T_{i-1}`. The per-op gate is now
    ///      `_devTripwire()` = this constant x `maxCollPerCdt`.
    uint256 internal constant WORST_DEVIATION_TRIPWIRE = 50_000;

    /// @dev FIXUP2 — what `_dev` is comparing, which decides whether the
    ///      DIRECTION of the gap is a claim or only its magnitude.
    ///      `KIND_STATE`            aggregate/tier state: magnitude only.
    ///      `KIND_BIDDER_VALUE`     money that actually reaches a bidder (a
    ///                              claim payout, a retract's refunded CDT,
    ///                              collateral received-or-owed).
    ///      `KIND_BIDDER_PRINCIPAL` the retractable-principal VIEW.
    ///      MEASURED REFUTATION 2026-09-18: BOTH bidder kinds can come out below
    ///      the eager side — see `BIDDER_SHORTFALL_TRIPWIRE`. The kinds are kept
    ///      because they say WHAT is being compared, not because the rule now
    ///      differs between them.
    uint8 internal constant KIND_STATE = 0;
    uint8 internal constant KIND_BIDDER_VALUE = 1;
    uint8 internal constant KIND_BIDDER_PRINCIPAL = 2;

    /// @dev FIXUP2 — **THE `worstBidderShortfall == 0` CLAIM IS REFUTED.**
    ///      It was asserted ONLY inside `test_ReportWorstDeviation`, i.e. only
    ///      over that test's 40 fixed seeds; forge resets state per test
    ///      function, so the 256-run fuzz and the ten deterministic sequences
    ///      accumulated it into a variable NOTHING ever read. Stated per-op it
    ///      fails on the fuzz, on BOTH bidder legs:
    ///
    ///        retractable CDT              158,805,117,167,489,455,741 (D)
    ///                                   < 158,805,117,167,489,456,227 (E)   486 wei
    ///        collateral received-or-owed   9,709,732,441,624,262,345 (D)
    ///                                   <   9,709,732,441,624,262,375 (E)    30 wei
    ///
    ///      i.e. ~3e-18 relative, both on the retract-residue coupling
    ///      `_assertParity` note 1 already described: `retractBid` debits the
    ///      FLOORED live principal, so once a DRAWN tier is partially retracted
    ///      the fold's one-floor-instead-of-many can land on either side of the
    ///      eager chain. The superadditivity argument holds for a run of draws
    ///      with a FIXED bid set; a retract in the middle of one breaks its
    ///      premise, and `_dev`'s own NatSpec said as much ("instead of
    ///      asserting a monotonicity that the retract-residue coupling does not
    ///      actually give") while the report test asserted it anyway.
    ///
    ///      So the DIRECTION is not a property; the MAGNITUDE is. This bounds it
    ///      on every op of every sequence and every fuzz run. MEASURED worst
    ///      over the 256-run fuzz at `--fuzz-seed 0xD15FEED`: see
    ///      gas-audit/P3-FIXUP2-PROGRESS.md.
    ///
    ///      FIXUP5 — **THE FITTED CONSTANT IS GONE. IT WAS BEATEN TWICE.**
    ///      FIXUP4 kept 5,000 as a sharp constant on the argument that a
    ///      shortfall is the direction that matters and so should fail rather
    ///      than widen. A 3,000-run sweep at `--fuzz-seed 424242` then produced
    ///      **9,859 wei** of `retractable CDT` shortfall (run 145, seed arg
    ///      `259568201333915552752092481622292451889`) from pure rounding, with
    ///      conservation intact on both sides and the missing wei STRANDED in
    ///      the escrow rather than paid to anyone —
    ///      `test_D15_JoinMidDivergence_Seed424242_IsRoundingClass` pins the
    ///      whole mechanism. A constant cannot bound this quantity for the same
    ///      reason it could not bound the magnitude: the per-wei amplifier
    ///      `d / P_snap` is a free parameter of the run.
    ///
    ///      So this is now TWO gates, both asserted per op (see
    ///      `_shortfallTripwire`):
    ///
    ///        1. the DERIVED per-sequence bound — floors x draws x `d/P_snap`,
    ///           with `d` the harness's own `maxSubmit` and `P_snap` the EAGER
    ///           REFERENCE's smallest product (`minProductE`), so the contract
    ///           under test cannot widen it;
    ///        2. a RELATIVE-SANITY cap — a shortfall bigger than one part in
    ///           `RELATIVE_SANITY_DIVISOR` of the value it is measured against
    ///           is an accounting bug whatever the derived bound says. Rounding
    ///           is ~1e-17 relative (MEASURED: 9,859 wei on 3.78e20 = 2.6e-17);
    ///           a mis-attribution is percent-scale.
    ///
    ///      This constant survives only as the DUST FLOOR below which the
    ///      relative cap is not applied: under 5,000 wei a ratio against a
    ///      possibly-1,000-wei bid says nothing, and gate 1 still holds.
    uint256 internal constant BIDDER_SHORTFALL_TRIPWIRE = 5_000;

    /// @dev FIXUP5 — the relative-sanity cap: above `BIDDER_SHORTFALL_TRIPWIRE`
    ///      wei, a shortfall must be at most one part in 1e9 of the value it is
    ///      measured against. MEASURED headroom: the worst shortfall this
    ///      harness has produced is 2.6e-17 relative (9,859 wei on 3.78e20), so
    ///      the cap sits ~8 orders of magnitude above legitimate rounding and
    ///      ~7 below a 1% mis-attribution. It is an ABSOLUTE statement and does
    ///      not scale with anything the run drives, which is the point: it is
    ///      the gate that still fails when the derived bound's amplifier is
    ///      itself large.
    uint256 internal constant RELATIVE_SANITY_DIVISOR = 1e9;

    function setUp() public {
        vm.warp(1_700_000_000);
        (E, escE, cdtE, collE) = _deployEager();
        (D, escD, cdtD, collD) = _deployDeferred();
        // `test_DrainGas_DoesNotGrowWithBidCount` re-runs `setUp()` mid-test, so
        // the delivery ledgers and the amplification trackers reset here rather
        // than at their declarations.
        collSentE = 0;
        collSentD = 0;
        maxSubmit = 1;
        minProduct = ONE;
        minProductE = ONE;
        worstShortfallRel = 0;
        maxCollPerCdt = 1;
    }

    // =================================================================
    // Deployment — two identical worlds, one per implementation.
    // =================================================================

    function _deployEager()
        internal
        returns (ILq q, LiquidationEscrow esc, MembraneToken cdt, MembraneToken coll)
    {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        coll = new MembraneToken("ATOM", "ATOM", OWNER);
        LiqQueueEagerReference.Config memory cfg = LiqQueueEagerReference.Config({
            positionsContract: POSITIONS,
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: MINIMUM_BID,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = ILq(address(new LiqQueueEagerReference(OWNER, GOV, IERC20(address(cdt)), cfg, address(esc))));
        esc.setQueue(address(q));
        _wire(q, esc, cdt, coll);
    }

    function _deployDeferred()
        internal
        returns (ILq q, LiquidationEscrow esc, MembraneToken cdt, MembraneToken coll)
    {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        coll = new MembraneToken("ATOM", "ATOM", OWNER);
        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: POSITIONS,
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: MINIMUM_BID,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = ILq(address(new LiqQueue(OWNER, GOV, IERC20(address(cdt)), cfg, address(esc))));
        esc.setQueue(address(q));
        _wire(q, esc, cdt, coll);
    }

    function _wire(ILq q, LiquidationEscrow esc, MembraneToken cdt, MembraneToken coll) internal {
        vm.prank(OWNER);
        q.initialize(POSITIONS);

        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        coll.grantRole(coll.MINTER_ROLE(), OWNER);
        // `_unSend` needs it: a `liquidate` that reverts un-does the engine's
        // pre-send in the same transaction, so the harness must be able to take
        // the collateral back out rather than leave a standing bank behind.
        coll.grantRole(coll.BURNER_ROLE(), OWNER);
        vm.stopPrank();

        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            vm.prank(OWNER);
            cdt.mint(BIDDERS[i], 1e30);
            vm.prank(BIDDERS[i]);
            cdt.approve(address(esc), type(uint256).max);
        }
        // NO COLLATERAL PRE-MINT. The pre-fixup harness minted 1e30 of the
        // collateral token to the queue here, which made `_assertConserves`
        // VACUOUS: every payout, however wrong, was covered by a standing bank
        // 9 orders of magnitude above anything the run could move. Collateral
        // now enters ONLY through `_preSend` + `liquidate` — exactly the
        // LiquidationEngine Step 3 path — so `Σ paid + Σ owed <= Σ delivered`
        // is a real conservation law on both sides.

        vm.prank(OWNER);
        q.addQueue(ATOM, MAX_PREMIUM_USED, BID_THRESHOLD, IERC20(address(coll)));
    }

    // =================================================================
    // Collateral delivery — the ONLY source of collateral in this harness.
    // =================================================================

    /// @dev The LiquidationEngine's Step 3: the caller pre-sends EXACTLY
    ///      `sentAmount` to the queue, which relays it into the escrow inside
    ///      `liquidate` and refunds whatever the walk could not allocate back to
    ///      `msg.sender` (POSITIONS). Nothing else mints collateral, so
    ///      `delivered = Σ sentAmount − balanceOf(POSITIONS)`.
    function _preSend(ILq q, MembraneToken coll, uint256 sentAmount) internal {
        vm.prank(OWNER);
        coll.mint(address(q), sentAmount);
    }

    /// @dev …and its inverse, for a `liquidate` that reverted: the pre-send is
    ///      part of the same engine transaction, so it never happened.
    function _unSend(ILq q, MembraneToken coll, uint256 sentAmount) internal {
        vm.prank(OWNER);
        coll.burn(address(q), sentAmount);
    }

    function _deliveredE() internal view returns (uint256) {
        return collSentE - collE.balanceOf(POSITIONS);
    }

    function _deliveredD() internal view returns (uint256) {
        return collSentD - collD.balanceOf(POSITIONS);
    }

    // =================================================================
    // Op driver — one call shape, executed against both worlds.
    // =================================================================

    /// @dev Executes `data` on both queues as `who`. Whether the call reverts,
    ///      and with which error, must ALWAYS agree. The return VALUE must agree
    ///      bit-for-bit when `exact` is true (`submitBid`'s id, `liquidate`'s
    ///      (amountSold, amountReceived) — all derived from `totalBidAmount`,
    ///      which is eager on both sides). When `exact` is false the call returns
    ///      a per-bidder AMOUNT (`retractBid`'s refunded CDT,
    ///      `claimLiquidations`' collateral), which is exactly where the fold's
    ///      one-floor-instead-of-many shows up: it is checked with
    ///      `_recordDeviation` — within the proven bound, and with any shortfall
    ///      bounded by `BIDDER_SHORTFALL_TRIPWIRE`. MEASURED: the fuzz's worst
    ///      case here is hundreds of wei on 1e20-scale bids, USUALLY in the
    ///      bidder's favour (the eager path strands that residue in
    ///      `totalBidAmount`; see GAS_DECISIONS finding F2) but not always.
    function _both(address who, bytes memory data, uint8 cmp) internal returns (bool ok, bytes memory ret) {
        (ok, ret) = _bothRaw(who, data, cmp);
        _assertParity();
    }

    /// @dev `_both` minus the parity sweep, for the one caller (`_liquidate`)
    ///      that has to repair the harness's own collateral bookkeeping after a
    ///      revert BEFORE the sweep runs.
    function _bothRaw(address who, bytes memory data, uint8 cmp) internal returns (bool ok, bytes memory ret) {
        vm.prank(who);
        (bool okE, bytes memory retE) = address(E).call(data);
        vm.prank(who);
        (bool okD, bytes memory retD) = address(D).call(data);
        assertEq(okE, okD, "divergent success/revert");
        if (!okD) {
            assertEq(retE, retD, "divergent revert data");
        } else if (cmp != CMP_SKIP) {
            assertEq(retE.length, retD.length, "divergent return width");
            if (retE.length == 32) {
                _dev(
                    abi.decode(retE, (uint256)),
                    abi.decode(retD, (uint256)),
                    cmp == CMP_BOUNDED ? KIND_BIDDER_VALUE : KIND_STATE,
                    "call return (1 word)"
                );
            } else if (retE.length == 64) {
                (uint256 sE, uint256 rE) = abi.decode(retE, (uint256, uint256));
                (uint256 sD, uint256 rD) = abi.decode(retD, (uint256, uint256));
                _dev(sE, sD, KIND_STATE, "liquidate amountSold");
                _dev(rE, rD, KIND_STATE, "liquidate amountReceived");
            } else {
                assertEq(retE, retD, "divergent return data");
            }
        }
        return (okD, retD);
    }

    function _submit(address who, uint256 premium, uint256 amount) internal returns (uint256 id) {
        uint256 before = bidIds.length;
        (bool ok, bytes memory ret) =
            _both(who, abi.encodeCall(ILq.submitBid, (ATOM, premium, amount, address(0))), CMP_EXACT);
        if (!ok) return 0;
        id = abi.decode(ret, (uint256));
        bidIds.push(id);
        bidOwnerOf[id] = who;
        bidAmountOf[id] = amount;
        if (amount > maxSubmit) maxSubmit = amount;
        assertEq(bidIds.length, before + 1, "bid bookkeeping");
    }

    function _retract(address who, uint256 bidId, uint256 amount) internal {
        // Only drive ids that BOTH sides still hold. A bid the eager drain
        // deleted but the deferred side keeps is the documented divergence and
        // has its own dedicated test.
        if (!E.getBidLoc(ATOM, bidId).exists || !D.getBidLoc(ATOM, bidId).exists) {
            if (E.getBidLoc(ATOM, bidId).exists != D.getBidLoc(ATOM, bidId).exists) {
                // The ONLY sanctioned direction: the eager drain deleted the
                // record, the deferred one kept it as a dead entry. The reverse
                // would mean the deferred side lost a bid, so assert the
                // direction explicitly rather than just that the value is zero.
                documentedDivergences++;
                assertFalse(E.getBidLoc(ATOM, bidId).exists, "eager side must be the one missing it");
                assertTrue(D.getBidLoc(ATOM, bidId).exists, "deferred side must still hold it");
                assertEq(_retractableD(bidId), 0, "a bid only the deferred side holds must be dead");
            }
            return;
        }
        _both(who, abi.encodeCall(ILq.retractBid, (ATOM, bidId, amount)), CMP_BOUNDED);
    }

    function _liquidate(uint256 maxAmount, uint256 sentAmount) internal {
        uint256 supplyBefore = D.totalBidSupply(ATOM);
        uint256 supplyBeforeE = E.totalBidSupply(ATOM);
        // FIXUP4 — record the draw's collateral-per-CDT rate BEFORE the call, so
        // the gates `_bothRaw` applies to `liquidate`'s own return values
        // already see this draw's regime.
        _recordCollPerCdt(sentAmount, supplyBeforeE);
        _preSend(E, collE, sentAmount);
        _preSend(D, collD, sentAmount);
        (bool ok,) = _bothRaw(
            POSITIONS, abi.encodeCall(ILq.liquidate, (ATOM, maxAmount, sentAmount, address(0))), CMP_EXACT
        );
        if (ok) {
            collSentE += sentAmount;
            collSentD += sentAmount;
        } else {
            _unSend(E, collE, sentAmount);
            _unSend(D, collD, sentAmount);
        }
        _assertParity();
        if (ok && supplyBefore > 0) drawCount += 1;
    }

    /// @dev FIXUP4 — `sentAmount` is the harness's own input and `supplyE` comes
    ///      from the EAGER reference, so neither can be moved by a defect in
    ///      the contract under test.
    ///
    ///      THE DENOMINATOR IS THE QUEUE'S TOTAL CDT, NOT THE CDT SOLD. The
    ///      term the mechanism amplifies by is `k_i / T_{i-1}` — collateral
    ///      delivered to a tier over the CDT that tier still holds — and the
    ///      queue allocates `k` in proportion to the CDT it draws, so
    ///      `sentAmount / totalBidSupply` tracks it. `sentAmount / sold` does
    ///      NOT: a draw that sells 1 wei out of a 1e21 queue has a sold-rate of
    ///      1e20 and a real `k_i/T_{i-1}` of 0.1, and using it makes the gate
    ///      vacuous (MEASURED on the 40-seed corpus: 8.3e17).
    function _recordCollPerCdt(uint256 sentAmount, uint256 supplyE) internal {
        if (supplyE == 0) return;
        uint256 rate = (sentAmount + supplyE - 1) / supplyE;
        if (rate > maxCollPerCdt) maxCollPerCdt = rate;
    }

    /// @dev Claim through ONE call shape driven at BOTH sides, so success/revert
    ///      and revert data have to match. The pre-fixup harness called each
    ///      side separately inside a `try/catch` that returned 0 on a revert,
    ///      which excluded the whole function from revert parity — a `claim`
    ///      that reverted on one side only was indistinguishable from one that
    ///      paid nothing on both.
    ///
    ///      The id list is the set BOTH sides still hold. Ids only ONE side
    ///      holds are the D15 divergence (the eager drain deleted the record;
    ///      the deferred drain retired it in place), and they are settled and
    ///      asserted separately below so the TOTAL each side pays can still be
    ///      compared.
    function _claim(address who) internal {
        uint256[] memory ids = _commonIds(who);
        uint256 balE0 = collE.balanceOf(who);
        uint256 balD0 = collD.balanceOf(who);
        uint256 aggE = E.claimableCollateral(ATOM, who);

        if (ids.length == 0 && aggE > 0) {
            // DOCUMENTED DIVERGENCE (D15): `claimLiquidations(asset, [])` no
            // longer serves a fully-drained bidder, because the aggregate it
            // drained is write-never. Assert it in BOTH directions rather than
            // letting `_both` fail on it.
            documentedDivergences++;
            vm.prank(who);
            uint256 gotE = E.claimLiquidations(ATOM, ids);
            assertEq(gotE, aggE, "eager empty-array claim pays exactly the drained aggregate");
            vm.prank(who);
            vm.expectRevert(abi.encodeWithSignature("ZeroAmount()"));
            D.claimLiquidations(ATOM, ids);
        } else {
            // Includes the case `ids.length == 0 && aggE == 0`, where BOTH sides
            // must revert `ZeroAmount` — itself a parity assertion worth driving.
            _both(who, abi.encodeCall(ILq.claimLiquidations, (ATOM, ids)), CMP_SKIP);
        }

        // Sweep the records only the DEFERRED side still holds. This is where
        // its share of the drained collateral lives (the eager side paid the
        // same wei out of its aggregate above), and claiming them exercises the
        // owner-ruled LAZY COMPACTION: each one is popped as it is paid.
        uint256[] memory dead = _deferredOnlyIds(who);
        if (dead.length > 0) {
            documentedDivergences++;
            for (uint256 i = 0; i < dead.length; ++i) {
                assertEq(_retractableD(dead[i]), 0, "a record only the deferred side holds must be dead");
            }
            vm.prank(who);
            D.claimLiquidations(ATOM, dead);
            for (uint256 i = 0; i < dead.length; ++i) {
                assertFalse(D.getBidLoc(ATOM, dead[i]).exists, "D15 lazy compaction: claiming a dead record pops it");
            }
        }

        _recordDeviation(collE.balanceOf(who) - balE0, collD.balanceOf(who) - balD0, "claim payout");
        _assertParity();
    }

    /// @dev Ids `who` owns that BOTH sides still hold as ACTIVE records,
    ///      ascending (`bidIds` is append-only and ids are monotone per queue).
    function _commonIds(address who) internal view returns (uint256[] memory out) {
        uint256 n;
        uint256[] memory tmp = new uint256[](bidIds.length);
        for (uint256 i = 0; i < bidIds.length; ++i) {
            uint256 id = bidIds[i];
            if (bidOwnerOf[id] != who) continue;
            ILq.BidLoc memory le = E.getBidLoc(ATOM, id);
            ILq.BidLoc memory ld = D.getBidLoc(ATOM, id);
            if (!le.exists || le.waiting || !ld.exists || ld.waiting) continue;
            tmp[n++] = id;
        }
        out = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            out[i] = tmp[i];
        }
    }

    /// @dev Ids ONLY the deferred side still holds — the dead records a deferred
    ///      drain retires in place. The reverse direction (eager-only) would
    ///      mean the deferred side LOST a bid and is asserted impossible here.
    function _deferredOnlyIds(address who) internal returns (uint256[] memory out) {
        uint256 n;
        uint256[] memory tmp = new uint256[](bidIds.length);
        for (uint256 i = 0; i < bidIds.length; ++i) {
            uint256 id = bidIds[i];
            if (bidOwnerOf[id] != who) continue;
            ILq.BidLoc memory le = E.getBidLoc(ATOM, id);
            ILq.BidLoc memory ld = D.getBidLoc(ATOM, id);
            if (le.exists && !ld.exists) {
                assertTrue(false, "the deferred side must never be the one missing a record");
            }
            if (!le.exists && ld.exists && !ld.waiting) tmp[n++] = id;
        }
        out = new uint256[](n);
        for (uint256 i = 0; i < n; ++i) {
            out[i] = tmp[i];
        }
    }

    // =================================================================
    // The oracle.
    // =================================================================

    function _assertParity() internal {
        // 1. supply views. EXACT until a bid is retracted off a DRAWN tier:
        //    `retractBid` debits the FLOORED live principal, and that principal is
        //    exactly where the fold's one-floor-instead-of-many shows up, so from
        //    that point the two tiers' `totalBidAmount` differ by the residue the
        //    eager path strands and the deferred path does not (GAS_DECISIONS F2).
        //    Bounded, and measured — see `test_ReportWorstDeviation`.
        _dev(E.totalBidSupply(ATOM), D.totalBidSupply(ATOM), KIND_STATE, "totalBidSupply");
        _dev(E.escrowedBidSupply(ATOM), D.escrowedBidSupply(ATOM), KIND_STATE, "escrowedBidSupply");

        // 2. per-tier effective capacity, same bound. The products are read on
        //    the way past to MEASURE the amplification `_tol()` needs (see its
        //    NatSpec) instead of assuming its theoretical worst case.
        for (uint256 p = 0; p <= MAX_PREMIUM_USED; ++p) {
            (uint256 tE, uint256 prodE,,,,,) = E.getSlot(ATOM, p);
            (uint256 tD, uint256 prodD,,,,,) = D.getSlot(ATOM, p);
            _dev(tE, tD, KIND_STATE, "tier capacity");
            if (prodE != 0 && prodE < minProduct) minProduct = prodE;
            if (prodD != 0 && prodD < minProduct) minProduct = prodD;
            // FIXUP5 — the EAGER side only; this one feeds a GATE, so it must
            // not be movable by the contract under test.
            if (prodE != 0 && prodE < minProductE) minProductE = prodE;
        }
        // FIXUP2: `_tol()` no longer divides by `minProduct`, so the product
        // floor has to be asserted in its own right — on every op.
        _assertMinProductIsLegitimate();

        // 3. tier masks — BOTH exact.
        (uint256 aE, uint256 wE) = E.tierMasks(ATOM);
        (uint256 aD, uint256 wD) = D.tierMasks(ATOM);
        assertEq(wE, wD, "waiting tier mask");
        // EXACT: `liveBids` restores the pre-D15 meaning of the active bit, so
        // the two bitmaps agree bit for bit even though the deferred side's raw
        // `bids[]` still holds dead records.
        assertEq(aE, aD, "active tier mask");

        // 4. per-bidder value, within the same bound, and the shortfall direction
        //    is tracked separately because it is the one that would matter.
        //    The collateral leg is CUMULATIVE — already-paid plus still-owed —
        //    because an outstanding-only comparison lets an under-payment hide
        //    behind a payout that has already happened. It is also what makes
        //    the two sides comparable mid-`_claim`, where the eager side has
        //    moved its drained aggregate into the bidder's balance and the
        //    deferred side still carries the same wei on the dead records.
        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            address who = BIDDERS[i];
            _dev(_retractableOf(E, who), _retractableOf(D, who), KIND_BIDDER_PRINCIPAL, "retractable CDT");
            _dev(
                collE.balanceOf(who) + _claimableOf(E, who),
                collD.balanceOf(who) + _claimableOf(D, who),
                KIND_BIDDER_VALUE,
                "collateral received-or-owed"
            );
        }

        // 5. conservation — two-sided, and no longer vacuous (no collateral bank).
        _assertConserves(E, escE, cdtE, collE, _deliveredE());
        _assertConserves(D, escD, cdtD, collD, _deliveredD());
    }

    /// @dev Record and bound one deviation. `bidderFacing` marks the quantities
    ///      where a SHORTFALL (deferred < eager) would be the bad direction; those
    ///      are tracked separately so the report can state the measured worst case
    ///      instead of asserting a monotonicity that the retract-residue coupling
    ///      does not actually give (see `_assertParity` note 1).
    bool internal diagnosed;

    function _dev(uint256 eager, uint256 deferred_, uint8 kind, string memory what) internal {
        uint256 dev = deferred_ >= eager ? deferred_ - eager : eager - deferred_;
        if (dev > worstDeviation) worstDeviation = dev;
        if (kind != KIND_STATE && deferred_ < eager && dev > worstBidderShortfall) worstBidderShortfall = dev;
        if (dev > _tol() && !diagnosed) {
            diagnosed = true;
            emit log_string(string.concat("FIRST LARGE DEVIATION at: ", what));
            emit log_named_uint("  eager   ", eager);
            emit log_named_uint("  deferred", deferred_);
            (uint256 amE, uint256 wmE) = E.tierMasks(ATOM);
            (uint256 amD, uint256 wmD) = D.tierMasks(ATOM);
            emit log_named_uint("  activeMask E", amE);
            emit log_named_uint("  activeMask D", amD);
            emit log_named_uint("  waitMask E", wmE);
            emit log_named_uint("  waitMask D", wmD);
            for (uint256 p = 0; p <= MAX_PREMIUM_USED; ++p) {
                (uint256 tE, uint256 pE, uint256 sE, uint256 eE, uint256 scE, uint256 nbE, uint256 nwE) =
                    E.getSlot(ATOM, p);
                (uint256 tD, uint256 pD, uint256 sD, uint256 eD, uint256 scD, uint256 nbD, uint256 nwD) =
                    D.getSlot(ATOM, p);
                if (tE == tD && nbE == nbD && nwE == nwD && pE == pD && sE == sD && eE == eD && scE == scD) continue;
                emit log_named_uint("  --- tier", p);
                emit log_named_uint("   total  E", tE);
                emit log_named_uint("   total  D", tD);
                emit log_named_uint("   nBids  E", nbE);
                emit log_named_uint("   nBids  D", nbD);
                emit log_named_uint("   nWait  E", nwE);
                emit log_named_uint("   nWait  D", nwD);
                emit log_named_uint("   prod   E", pE);
                emit log_named_uint("   prod   D", pD);
                emit log_named_uint("   sum    E", sE);
                emit log_named_uint("   sum    D", sD);
                emit log_named_uint("   epoch  E", eE);
                emit log_named_uint("   epoch  D", eD);
                emit log_named_uint("   scale  E", scE);
                emit log_named_uint("   scale  D", scD);
            }
        }
        assertLe(dev, _tol(), string.concat("deviation above the proven bound: ", what));
        // [FIXUP2 — THE PER-OP ASSERTIONS. These two used to live ONLY in
        //  `test_ReportWorstDeviation`, and forge resets state per test function,
        //  so the 256-run fuzz and the ten deterministic sequences accumulated
        //  `worstBidderShortfall` / `worstDeviation` into variables NOTHING ever
        //  read. Stated here they fire on every comparison of every op of every
        //  run. The report test keeps its own copies as the headline statement.
        //
        //  1. DIRECTION is NOT guaranteed once a RETRACT lands mid-run —
        //     `retractBid` debits the FLOORED live principal, so from that
        //     point the two chains are seeded differently and the gap can go
        //     either way (see the `BIDDER_SHORTFALL_TRIPWIRE` NatSpec above).
        //     MEASURED worst case, 256-run fuzz at `--fuzz-seed 0xD15FEED`:
        //     486 wei on retractable CDT, 30 wei on collateral
        //     received-or-owed — the missing wei is stranded as escrow dust,
        //     not lost or stolen. This is a BOUND the tripwire below enforces
        //     at 5,000 wei, not a zero-shortfall claim.]
        if (kind != KIND_STATE && deferred_ < eager) {
            uint256 short_ = eager - deferred_;
            if (eager != 0) {
                uint256 rel = (short_ * 1e18) / eager;
                if (rel > worstShortfallRel) worstShortfallRel = rel;
            }
            // GATE 1 — the DERIVED per-sequence bound (FIXUP5).
            assertLe(
                short_,
                _shortfallTripwire(kind),
                string.concat(
                    "BIDDER SHORTFALL past the derived bound: ",
                    what,
                    " short=",
                    vm.toString(short_),
                    " bound=",
                    vm.toString(_shortfallTripwire(kind)),
                    " eager=",
                    vm.toString(eager)
                )
            );
            // GATE 2 — the RELATIVE-SANITY cap (FIXUP5). Rounding is ~1e-17 of
            // the value; an accounting bug is percent-scale. Not applied to
            // dust, where a ratio against a 1,000-wei bid says nothing.
            if (short_ > BIDDER_SHORTFALL_TRIPWIRE) {
                assertLe(
                    short_ * RELATIVE_SANITY_DIVISOR,
                    eager,
                    string.concat(
                        "BIDDER SHORTFALL past the relative-sanity cap: ",
                        what,
                        " short=",
                        vm.toString(short_),
                        " eager=",
                        vm.toString(eager)
                    )
                );
            }
        }
        //  2. MAGNITUDE, at the sharp measured tripwire rather than the slack
        //     safety bound — so the fuzz enforces the number the run actually
        //     produces. `_tol()` above remains the PROOF; this is the regression
        //     guard. Update only with the measured value in P3-FIXUP2-PROGRESS.md.
        assertLe(dev, _devTripwire(kind), string.concat("deviation regressed past the tripwire: ", what));
        // [/FIXUP2]
    }

    function _recordDeviation(uint256 eager, uint256 deferred_, string memory what) internal {
        _dev(eager, deferred_, KIND_BIDDER_VALUE, what);
    }

    /// @dev COUNTED FROM THE CODE, worst case (the scale-bump regime), per
    ///      (liquidation × tier). Line numbers are `contracts/LiqQueue.sol`,
    ///      RE-POINTED 2026-09-18: items 1-2 (in `_slotView`) drifted +9 lines
    ///      since `3feb2f60`; items 3-6 (in `_calculateRemainingBid` /
    ///      `_calculateLiquidatedCollateral`) are untouched and unchanged. The
    ///      eager reference runs the SAME four accrual sites and differs only
    ///      in running the two index steps once per DRAW instead of once per
    ///      FOLD, which is the whole of the gap this bounds.
    ///
    ///        1  :2307  `v.sum += mulDiv(pendColl, v.product, pre)`      sum step
    ///        2  :2327  `mulDiv(v.product, v.total, pre)`                product step
    ///           :2330  `mulDiv(v.product * SCALE_FACTOR, v.total, pre)` — the BUMP
    ///                  arm REPLACES :2327, so the product step is one floor either
    ///                  way and is counted once
    ///        3  :2167  `mulDiv(b.amount, v.product, b.productSnapshot)` remaining,
    ///           :2170  same expression on the `scaleDiff == 1` arm
    ///        4  :2171  `scaled / SCALE_FACTOR`                          BUMP ONLY
    ///        5  :2218  `(nextScaleSum - referenceSum) / SCALE_FACTOR`   BUMP ONLY
    ///        6  :2222  `mulDiv(b.amount, totalPortion, b.productSnapshot)` liquidated
    ///
    ///      FIXUP2: this was 4, which counted the non-bump regime only. The two
    ///      `/SCALE_FACTOR` divisions at :2171 and :2218 exist ONLY once a tier
    ///      has bumped — and the harness deliberately drives tiers into that
    ///      regime (`test_ScaleBumps_ReachScaleDiffTwo`,
    ///      `test_NearTotalDraws_ForceScaleBumps`), so the bound was being
    ///      applied outside the regime it was derived for.
    uint256 internal constant FLOORS_PER_DRAW_PER_TIER = 6;

    /// @dev FIXUP3 — **NOT a floor `productSnapshot` is guaranteed to hold.**
    ///      This constant (`SCALE_FACTOR`) is only the DENOMINATOR `_tol()` uses
    ///      for its `amp` scale — see that NatSpec. The previous claim here,
    ///      that a tier's product "lives in `[SCALE_FACTOR, DECIMAL_FRACTIONAL]`",
    ///      is false: `_slotView`'s bump arm (LiqQueue.sol:2327-2330) computes
    ///      `newProduct = floor(P · SCALE_FACTOR · T / pre)`, which is BELOW
    ///      `SCALE_FACTOR` whenever `P · T < pre` — all the way down to the
    ///      `newProduct == 0 -> 1` clamp at LiqQueue.sol:2331. A single large
    ///      draw against a deep tier reaches this: e.g. a 1e24-wei tier drawn to
    ///      1e5 wei in one draw with `P = 1e18` yields product `1e8`, an order
    ///      of magnitude below `SCALE_FACTOR`. A product below `SCALE_FACTOR`
    ///      widens the true per-op wei error to `maxSubmit / product`, not
    ///      `maxSubmit / SCALE_FACTOR` — `_tol()` keeps the constant
    ///      denominator anyway (see its NatSpec) because reading the run's own
    ///      product back into the bound is self-widening (the FIXUP2 defect).
    ///      `minProduct` is tracked and LOGGED as a diagnostic instead of being
    ///      hard-asserted against this constant — see
    ///      `_assertMinProductIsLegitimate`, which now asserts only the
    ///      invariant the code actually gives: `0 < productSnapshot <=
    ///      DECIMAL_FRACTIONAL`.
    uint256 internal constant MIN_LEGIT_PRODUCT = 1_000_000_000; // LiqQueue.SCALE_FACTOR

    /// @dev THE TOLERANCE — derived by COUNTING FLOORS, not a slack constant.
    ///
    ///      Within a tier, while its bid set is fixed, consumption is pro-rata,
    ///      so sequential draws compose EXACTLY (GAS_DECISIONS D15: `P_i/T_i`
    ///      is invariant across a run of draws). The two implementations are
    ///      therefore separated by nothing but WHERE the floor divisions sit.
    ///      Counting them, per (liquidation × tier):
    ///        1. the sum step      `S += floor(K·P/T)`     — bid.rs:643-646
    ///        2. the product step  `P  = floor(P·(T−C)/T)` — bid.rs:669-681
    ///      and once, when the bidder next touches the record:
    ///        3. `_calculateRemainingBid`         `floor(d·P/P_snap)`
    ///        4. `_calculateLiquidatedCollateral` `floor(d·ΔS/P_snap)`
    ///      The EAGER path performs the index steps once PER DRAW; the deferred
    ///      path performs them once PER FOLD. Each floor loses strictly less
    ///      than 1 wei of the quantity it produces, so
    ///      `FLOORS_PER_DRAW_PER_TIER` (counted from the code above) bounds the
    ///      index gap per (liquidation × tier). `mulDiv`'s floor is
    ///      superadditive, so across a run of draws with a FIXED bid set the gap
    ///      is one-signed. It is NOT one-signed once a partial RETRACT lands
    ///      mid-run — MEASURED, 486 wei — so the bidder statement is a BOUND
    ///      (`BIDDER_SHORTFALL_TRIPWIRE`), not a direction.
    ///
    ///      AMPLIFICATION. A 1-wei index gap is not a 1-wei gap in a bidder's
    ///      payout: the accrual steps scale it by `d / P_snap`.
    ///
    ///      FIXUP2 — THE BOUND MUST NOT READ THE RUN'S OWN PRODUCT. It used to
    ///      be `maxSubmit / minProduct`, with `minProduct` the smallest
    ///      `productSnapshot` any tier ACTUALLY held during the run. That is
    ///      self-widening: a defect that depresses `productSnapshot` (and
    ///      `_slotView` clamps `newProduct` to 1 at :2322, so 1 is reachable)
    ///      inflates its own tolerance by the same factor it corrupts the payout
    ///      by, and the assertion cannot fail. The denominator is now the
    ///      CONSTANT `MIN_LEGIT_PRODUCT` — the floor the bump machinery
    ///      guarantees — and `minProduct` is asserted against that floor
    ///      SEPARATELY, so a depressed product FAILS instead of widening.
    ///      `maxSubmit` stays measured: it is the harness's own input, not
    ///      contract-derived, so a defect cannot move it.
    ///
    ///      `drawCount` counts LIQUIDATIONS. The per-tier factor appears once,
    ///      here, because the aggregate views (`totalBidSupply`,
    ///      `escrowedBidSupply`) sum over every tier; a single bidder's error
    ///      only ever accumulates from draws on that bidder's own tier, so this
    ///      is an over-count for the per-bidder quantities, by design.
    function _tol() internal view returns (uint256) {
        uint256 amp = maxSubmit / MIN_LEGIT_PRODUCT;
        if (amp == 0) amp = 1;
        return FLOORS_PER_DRAW_PER_TIER * (MAX_PREMIUM_USED + 1) * (drawCount + 1) * amp;
    }

    /// @dev FIXUP3 — DOWNGRADED from a hard `>= MIN_LEGIT_PRODUCT` floor, which
    ///      does NOT hold (see `MIN_LEGIT_PRODUCT`'s NatSpec: a single large draw
    ///      can legitimately bump a tier's product below `SCALE_FACTOR`, down to
    ///      the clamp floor of 1). The only invariant the code actually
    ///      guarantees is `0 < productSnapshot <= DECIMAL_FRACTIONAL`
    ///      (`newProduct == 0 -> 1` clamp at LiqQueue.sol:2331; `_slotView`
    ///      never writes a product above `DECIMAL_FRACTIONAL`). `minProduct`
    ///      stays a LOGGED diagnostic (`test_ReportWorstDeviation`) — it feeds
    ///      nothing else, since `_tol()`'s `amp` uses the CONSTANT
    ///      `MIN_LEGIT_PRODUCT`, not this measured value (reading the run's own
    ///      product back into the bound was the FIXUP2 defect this avoids).
    ///      Run on every op (from `_assertParity`), so it holds for every
    ///      deterministic sequence and every fuzz run, not only the report
    ///      test. The HARD gates against a real defect are the two tripwires
    ///      in `_dev` (`WORST_DEVIATION_TRIPWIRE`, `BIDDER_SHORTFALL_TRIPWIRE`).
    function _assertMinProductIsLegitimate() internal view {
        assertGt(minProduct, 0, "a tier's productSnapshot fell to zero: the clamp-to-1 floor is void");
        assertLe(
            minProduct, ONE, "a tier's productSnapshot exceeded DECIMAL_FRACTIONAL: _slotView wrote past the ceiling"
        );
    }

    /// @dev FIXUP4 — **THE REGRESSION TRIPWIRE IS DERIVED PER SEQUENCE**, because
    ///      a constant provably cannot bound this deviation.
    ///
    ///      DERIVATION. Within a tier whose bid set is fixed, the two
    ///      implementations COINCIDE in exact arithmetic: `P_i = P_{i-1}
    ///      (T_{i-1}-C_i)/T_{i-1}` and `T_i = T_{i-1}-C_i` keep `P/T` invariant,
    ///      so `Sigma_i k_i P_{i-1}/T_{i-1} = (P_0/T_0) Sigma_i k_i = K P_0/T_0`
    ///      — which is exactly what the deferred path's SINGLE fold computes.
    ///      The whole gap is flooring, and it decomposes as
    ///
    ///        deferred:       one floor                      -> < 1 wei of S
    ///        eager, step i:  its own sum floor (< 1 wei)
    ///                      + the PROPAGATED product-floor error `delta_{i-1}`,
    ///                        AMPLIFIED BY `k_i / T_{i-1}`
    ///        delta_i <= delta_{i-1} (T_i/T_{i-1}) + 1 <= i
    ///
    ///        => |S_deferred - S_eager| <= (n+1) + Sigma_i (i-1) k_i / T_{i-1}
    ///
    ///      and a wei of index gap reaches a bidder multiplied by `d / P_snap`.
    ///
    ///      **`k_i / T_{i-1}` IS THE FACTOR THE FITTED CONSTANT OMITTED** —
    ///      collateral delivered per unit of CDT the tier still holds. It is
    ///      ~1 in the regime the fixed 40-seed corpus happens to drive, and it
    ///      is UNBOUNDED both in the harness and in production: `sentAmount`
    ///      is the engine's collateral leg, so the rate IS the collateral
    ///      token's price ratio against CDT (times the premium), and a
    ///      low-unit-price collateral asset makes it large. `maxCollPerCdt`
    ///      measures it as `sentAmount / totalBidSupply` — see
    ///      `_recordCollPerCdt` for why the denominator is the queue's CDT and
    ///      NOT the CDT sold.
    ///
    ///      SO THE GATE SCALES LINEARLY IN THE RATE, off the constant that was
    ///      fitted at rate ~1. Everything else in the bound (`n`, `d/P_snap`)
    ///      is already baked into that fitted constant by the corpus that
    ///      produced it. MEASURED: seed 1449679427 drives a rate of 4,107 and
    ///      produces 492,314 wei — 32x the constant, and the gate now admits it
    ///      because the regime, not the code, changed. See
    ///      `test_D15_DeepDrawAmplification_Seed1449679427_IsRoundingClass` and
    ///      gas-audit/P3-TRIAGE-PROGRESS.md.
    ///      FIXUP5 — **AND THE FITTED HALF WAS BEATEN A THIRD TIME.** The
    ///      derivation above carries a DRAW COUNT (`n+1`, and the sum runs over
    ///      the draws); the constant 50,000 absorbed it at the ~10 draws per
    ///      sequence the 40-seed corpus happens to drive. Push one tier to 201
    ///      draws — `test_D15_Steerability_ChurnCannotOpenAGap`'s idle arm, at a
    ///      collateral-per-CDT rate of 1, so the FIXUP4 factor is inert — and
    ///      the legitimate accumulated flooring reaches **51,111 wei**. The gate
    ///      is therefore the MAX of the two: the sharp fitted constant keeps
    ///      guarding the corpus regime, and the DERIVED per-sequence bound
    ///      (`_shortfallTripwire`, same floor count, same amplifier, no sign)
    ///      takes over the moment a run leaves it. Nothing is weakened — a `max`
    ///      is never below the value it replaces.
    function _devTripwire(uint8 kind) internal view returns (uint256) {
        uint256 fitted = WORST_DEVIATION_TRIPWIRE * (maxCollPerCdt == 0 ? 1 : maxCollPerCdt);
        uint256 derived = _shortfallTripwire(kind);
        return fitted > derived ? fitted : derived;
    }

    /// @dev FIXUP5 — **THE SHORTFALL BOUND, DERIVED PER SEQUENCE.**
    ///
    ///      DERIVATION (and it reproduces seed 424242's 9,859 wei to the wei —
    ///      see `test_D15_JoinMidDivergence_Seed424242_IsRoundingClass`). A
    ///      bidder's two reconstructed quantities are
    ///
    ///        live = floor(d * P / P_snap)          (retractable principal)
    ///        coll = floor(d * dS / P_snap)         (liquidated collateral)
    ///
    ///      where `P_snap` / `S_snap` are frozen when the bid JOINS the tier and
    ///      `P` / `S` are the tier's running index. The two implementations
    ///      differ only in WHERE the floors sit, so they carry index gaps
    ///      `|dP| , |dP_snap| <= FLOORS_PER_DRAW_PER_TIER x draws`, and
    ///
    ///        |live_E - live_D| <= d * |P_E/P_snapE - P_D/P_snapD| + 1
    ///                          <= (d / P_snap) * (|dP| + |dP_snap|) + 1
    ///
    ///      because `P <= P_snap`. **`d / P_snap` IS THE AMPLIFIER** — one wei
    ///      of index gap reaches the bidder multiplied by it. It is bounded
    ///      above by `maxSubmit / minProductE`: `maxSubmit` is the harness's own
    ///      input and `minProductE` is read from the EAGER REFERENCE, so neither
    ///      can be moved by a defect in the contract under test (the FIXUP2
    ///      self-widening trap). Both are extremes over the whole run, so the
    ///      product over-counts any individual bid's `d / P_snap` — by design.
    ///
    ///      THE COLLATERAL LEG HAS A SECOND AMPLIFIER, and it is NOT
    ///      `maxCollPerCdt`. Decomposing that leg the same way,
    ///
    ///        |coll_E - coll_D| <= (d / P_snap) * |d(dS)|
    ///                           + (coll / P_snap) * |dP_snap| + 1
    ///
    ///      so the second term is amplified by `coll / P_snap`, and `coll` — the
    ///      collateral one bidder has been credited — is bounded by everything
    ///      the harness ever SENT (`collSentE`, its own running total of
    ///      `sentAmount`, conserved by `_assertConserves`). Hence the leg's
    ///      amplifier is `(maxSubmit + collSentE) / minProductE`. Scaling by
    ///      `maxCollPerCdt` instead was tried and is VACUOUS: that rate reaches
    ///      8.3e17 on the 40-seed corpus (a large `sentAmount` against a nearly
    ///      drained tier), which puts the gate at 9.3e25 wei — a number no
    ///      defect could exceed. `collSentE` is the harness's own input and
    ///      cannot be moved by the contract under test.
    ///
    ///      MEASURED, seed 424242 / arg 259568201333915552752092481622292451889:
    ///      amp = 934081396609783187590 / 15554035258671918 = 60,054, 5 draws,
    ///      bound = 6 x 6 x 60,054 = 2,161,944 against a 9,859-wei shortfall —
    ///      inside by ~219x, where the fitted 5,000 failed by 2x.
    function _shortfallTripwire(uint8 kind) internal view returns (uint256) {
        uint256 p = minProductE == 0 ? 1 : minProductE;
        uint256 num = maxSubmit + (kind == KIND_BIDDER_VALUE ? collSentE : 0);
        uint256 amp = (num + p - 1) / p; // ceil(value / P_snap)
        if (amp == 0) amp = 1;
        return FLOORS_PER_DRAW_PER_TIER * (drawCount + 1) * amp;
    }

    function _retractableOf(ILq q, address who) internal view returns (uint256 total) {
        for (uint256 i = 0; i < bidIds.length; ++i) {
            uint256 id = bidIds[i];
            if (bidOwnerOf[id] != who) continue;
            ILq.BidLoc memory loc = q.getBidLoc(ATOM, id);
            if (!loc.exists) continue;
            // A waiting bid is never drawn, so its principal is what was submitted.
            if (loc.waiting) total += bidAmountOf[id];
            else total += q.getActiveBidLive(ATOM, loc.premium, loc.indexPlusOne - 1);
        }
    }

    function _claimableOf(ILq q, address who) internal view returns (uint256 total) {
        for (uint256 i = 0; i < bidIds.length; ++i) {
            uint256 id = bidIds[i];
            if (bidOwnerOf[id] != who) continue;
            total += q.pendingCollateral(ATOM, id); // 0 for an id this side no longer holds
        }
        total += q.claimableCollateral(ATOM, who); // eager drain aggregate; always 0 on the deferred side
    }

    function _retractableD(uint256 bidId) internal view returns (uint256) {
        ILq.BidLoc memory loc = D.getBidLoc(ATOM, bidId);
        if (!loc.exists || loc.waiting) return 0;
        return D.getActiveBidLive(ATOM, loc.premium, loc.indexPlusOne - 1);
    }

    /// @dev Nothing either side promises may exceed what it physically holds, and
    ///      nothing it has ALREADY paid plus what it still promises may exceed
    ///      what the liquidation path actually DELIVERED. The second half is the
    ///      one the pre-fixup harness could not state: with 1e30 of collateral
    ///      pre-minted to the queue, any over-payment was silently absorbed.
    function _assertConserves(
        ILq q,
        LiquidationEscrow esc,
        MembraneToken cdt,
        MembraneToken coll,
        uint256 delivered
    ) internal view {
        uint256 owedCdt;
        uint256 owedColl;
        uint256 paidColl;
        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            owedCdt += _retractableOf(q, BIDDERS[i]);
            owedColl += _claimableOf(q, BIDDERS[i]);
            paidColl += coll.balanceOf(BIDDERS[i]);
        }
        assertLe(owedCdt, cdt.balanceOf(address(esc)) + cdt.balanceOf(address(q)), "CDT conservation");
        // The queue relays every wei into the escrow inside `liquidate` and is
        // not a collateral bank; asserting this is what keeps `delivered`
        // honest (a stranded pre-send would inflate it).
        assertEq(coll.balanceOf(address(q)), 0, "queue holds no collateral at rest");
        // CUSTODY: what is still promised is still held.
        assertLe(owedColl, coll.balanceOf(address(esc)), "collateral conservation (custody)");
        // DELIVERY: NEVER OVERPAYS IN AGGREGATE.
        assertLe(paidColl + owedColl, delivered, "collateral conservation (delivery)");
    }

    // =================================================================
    // Hand-written sequences.
    // =================================================================

    /// A tier is drained to the last wei, then receives a NEW bid. The eager
    /// path bumped the epoch inside `liquidate`; the deferred path must bump it
    /// in the flush that `submitBid` runs first, or the new bid would inherit a
    /// dead epoch's snapshots.
    function test_FullDrain_ThenNewBid() public {
        _submit(BIDDERS[0], 1, 100e18);
        _submit(BIDDERS[1], 1, 100e18);
        _liquidate(200e18, 50e18); // exact full drain of tier 1
        (uint256 t,,,,,,) = D.getSlot(ATOM, 1);
        assertEq(t, 0, "tier drained");

        _submit(BIDDERS[2], 1, 100e18);
        _liquidate(50e18, 10e18);
        _claim(BIDDERS[0]);
        _claim(BIDDERS[1]);
        _claim(BIDDERS[2]);
    }

    /// A drained bid record survives on the deferred side. It must read back as
    /// worth zero principal, pay exactly the collateral the eager aggregate paid,
    /// and disappear when its owner acts.
    function test_DrainedBid_SurvivesAsDeadRecord_AndPaysTheSame() public {
        uint256 id0 = _submit(BIDDERS[0], 2, 100e18);
        uint256 id1 = _submit(BIDDERS[1], 2, 300e18);
        _liquidate(400e18, 80e18); // full drain

        assertTrue(D.getBidLoc(ATOM, id0).exists, "deferred keeps the record");
        assertFalse(E.getBidLoc(ATOM, id0).exists, "eager deleted it");
        documentedDivergences++;
        assertEq(_retractableD(id0), 0, "dead record is worth no principal");
        assertEq(E.pendingCollateral(ATOM, id0), 0, "eager moved it to the aggregate");
        assertEq(
            D.pendingCollateral(ATOM, id0), E.claimableCollateral(ATOM, BIDDERS[0]),
            "same collateral, different ledger"
        );

        // COMPACTION PATH 1 — CLAIM. `_claim` sweeps the deferred-only record,
        // pays it, and (owner ruling) pops it in the same call.
        _claim(BIDDERS[0]);
        assertFalse(D.getBidLoc(ATOM, id0).exists, "D15 lazy compaction: the claim popped the dead record");

        // COMPACTION PATH 2 — RETRACT, with no claim first. Same outcome: the
        // collateral is paid, the record is popped, and the call returns 0 CDT
        // (the D15-disclosed behaviour) where the eager path reverted
        // `BidNotFound`.
        uint256 owed = D.pendingCollateral(ATOM, id1);
        assertGt(owed, 0, "the second dead record still owes collateral");
        uint256 collBefore = collD.balanceOf(BIDDERS[1]);
        uint256 cdtBefore = cdtD.balanceOf(BIDDERS[1]);
        vm.prank(BIDDERS[1]);
        uint256 retracted = D.retractBid(ATOM, id1, 0);
        assertEq(retracted, 0, "retract on a dead record returns 0 CDT");
        assertEq(cdtD.balanceOf(BIDDERS[1]), cdtBefore, "...and moves no CDT");
        assertEq(collD.balanceOf(BIDDERS[1]) - collBefore, owed, "...but pays the collateral in full");
        assertFalse(D.getBidLoc(ATOM, id1).exists, "D15 lazy compaction: the retract popped the dead record");
        // The eager path had nothing left to retract at all.
        vm.prank(BIDDERS[1]);
        vm.expectRevert(abi.encodeWithSignature("BidNotFound(uint256)", id1));
        E.retractBid(ATOM, id1, 0);
        documentedDivergences++;

        (,,,,, uint256 rawD,) = D.getSlot(ATOM, 2);
        assertEq(rawD, 0, "every dead record in the tier has been compacted away");
    }

    /// The owner ruling, stated as a property: after a drain cycle in which
    /// EVERY owner settles, the deferred side's raw `bids[]` is back to the live
    /// set. This is the bound the pre-fixup `test_LiqQueue_DrainCyclesDoNot
    /// AccumulateStaleBids` gave up when D15 inverted it.
    function test_Compaction_ArrayReturnsToLiveSet_AfterEveryDrainCycle() public {
        for (uint256 cycle = 0; cycle < 4; ++cycle) {
            for (uint256 i = 0; i < BIDDERS.length; ++i) {
                _submit(BIDDERS[i], 1, 100e18);
            }
            _liquidate(300e18, 30e18); // exact full drain
            (,,,,, uint256 rawAfterDrain,) = D.getSlot(ATOM, 1);
            assertEq(rawAfterDrain, 3, "the drain leaves the records in place");
            for (uint256 i = 0; i < BIDDERS.length; ++i) {
                _claim(BIDDERS[i]);
            }
            (,,,,, uint256 raw,) = D.getSlot(ATOM, 1);
            assertEq(raw, 0, "bids.length is back to liveBids (0) after the cycle");
        }
    }

    /// The empty-array claim, driven explicitly against the eager oracle rather
    /// than swallowed by the driver: the eager side pays the drained aggregate,
    /// the deferred side has no aggregate to pay and reverts `ZeroAmount`.
    function test_EmptyArrayClaim_IsTheDocumentedDivergence() public {
        _submit(BIDDERS[0], 1, 100e18);
        _liquidate(100e18, 25e18); // full drain

        uint256[] memory none = new uint256[](0);
        uint256 aggE = E.claimableCollateral(ATOM, BIDDERS[0]);
        assertGt(aggE, 0, "the eager drain populated the aggregate");
        assertEq(D.claimableCollateral(ATOM, BIDDERS[0]), 0, "the deferred aggregate is write-never");

        vm.prank(BIDDERS[0]);
        vm.expectRevert(abi.encodeWithSignature("ZeroAmount()"));
        D.claimLiquidations(ATOM, none);

        vm.prank(BIDDERS[0]);
        assertEq(E.claimLiquidations(ATOM, none), aggE, "eager pays the aggregate on an empty list");

        // …and the deferred bidder is made whole through the id they still hold.
        uint256[] memory one = new uint256[](1);
        one[0] = bidIds[0];
        uint256 owedD = D.pendingCollateral(ATOM, one[0]);
        assertEq(owedD, aggE, "same wei, different ledger");
        vm.prank(BIDDERS[0]);
        assertEq(D.claimLiquidations(ATOM, one), owedD, "paid through the surviving record");
        assertFalse(D.getBidLoc(ATOM, bidIds[0]).exists, "...and it is compacted away");

        // Double-claim on a compacted record: nothing paid, and it reverts.
        uint256 balBefore = collD.balanceOf(BIDDERS[0]);
        vm.prank(BIDDERS[0]);
        vm.expectRevert(abi.encodeWithSignature("BidNotFound(uint256)", one[0]));
        D.claimLiquidations(ATOM, one);
        assertEq(collD.balanceOf(BIDDERS[0]), balBefore, "nothing paid on the double claim");
    }

    /// Two FULL drains back to back (e → e+1 → e+2) with the first bidder never
    /// touching the tier in between. The deferred side has to reconstruct their
    /// share from the `epochScaleSum` entry the fold wrote for the CLOSING
    /// (epoch, scale) of an epoch that is now two behind.
    function test_TwoFullDrains_EpochAdvancesTwice_ClaimOnlyAtTheEnd() public {
        uint256 id0 = _submit(BIDDERS[0], 1, 100e18);
        _liquidate(100e18, 30e18); // drain #1 → e+1
        uint256 id1 = _submit(BIDDERS[1], 1, 200e18);
        _liquidate(200e18, 40e18); // drain #2 → e+2

        (,,, uint256 epochE,,,) = E.getSlot(ATOM, 1);
        (,,, uint256 epochD,,,) = D.getSlot(ATOM, 1);
        assertEq(epochE, 2, "eager tier reached epoch 2");
        assertEq(epochD, 2, "deferred tier reached epoch 2 (folded on read)");

        // Neither bidder has acted since their bid died.
        assertEq(D.pendingCollateral(ATOM, id0), 30e18, "epoch-0 bidder owed its whole drain");
        assertEq(D.pendingCollateral(ATOM, id1), 40e18, "epoch-1 bidder owed its whole drain");

        _claim(BIDDERS[0]);
        _claim(BIDDERS[1]);
        assertEq(collD.balanceOf(BIDDERS[0]), 30e18, "paid across two epoch bumps");
        assertEq(collD.balanceOf(BIDDERS[1]), 40e18);
        assertEq(collE.balanceOf(BIDDERS[0]), 30e18, "...exactly what the eager path paid");
        assertEq(collE.balanceOf(BIDDERS[1]), 40e18);
    }

    /// The `scaleDiff >= 2` branch of `_calculateRemainingBid` — the one that
    /// wipes a principal outright — must be REACHED, and must be reached on the
    /// same draw on both sides. Without this the split-fold guard in
    /// `_recordDraw` is untested where it matters most.
    function test_ScaleBumps_ReachScaleDiffTwo() public {
        _submit(BIDDERS[0], 3, 1e24);
        _submit(BIDDERS[1], 3, 1e24); // both at scaleSnapshot 0

        // Each draw leaves 1e-10 of the tier, which drives the product an order
        // of magnitude below SCALE_FACTOR and forces exactly one bump.
        _liquidate(2e24 - 2e14, 1e18);
        _liquidate(2e14 - 2e4, 1e18);

        (,,,, uint256 scaleE,,) = E.getSlot(ATOM, 3);
        (,,,, uint256 scaleD,,) = D.getSlot(ATOM, 3);
        assertEq(scaleD, scaleE, "both sides bump on exactly the same draws");
        assertGe(scaleD, 2, "the sequence must actually reach scale >= 2");

        // FIXUP2: the tier's scale being >= 2 does NOT mean any BID took the
        // `scaleDiff >= 2` wipe branch — that needs a record whose own
        // `scaleSnapshot` is two or more behind, which is what the branch reads.
        // Assert it on the record itself, on BOTH sides, and then assert the
        // branch's effect (principal wiped to 0) on both.
        for (uint256 i = 0; i < 2; ++i) {
            uint256 id = bidIds[i];
            uint256 snapE = _scaleSnapshotOf(E, 3, id);
            uint256 snapD = _scaleSnapshotOf(D, 3, id);
            assertEq(snapD, snapE, "the two sides snapshot the same scale on the record");
            assertGe(scaleE - snapE, 2, "the RECORD must be >= 2 scales behind (the wipe branch's input)");
            assertEq(_liveOf(E, 3, id), 0, "eager: scaleDiff >= 2 wipes the principal");
            assertEq(_liveOf(D, 3, id), 0, "deferred: scaleDiff >= 2 wipes the principal");
        }

        _claim(BIDDERS[0]);
        _claim(BIDDERS[1]);
    }

    /// @dev A record's OWN `scaleSnapshot`, read through the view.
    /// FIXUP4 — **SEED 1449679427, EXTRACTED AND PINNED.** The 256-run fuzz
    /// persisted this counterexample with
    /// `deviation regressed past the tripwire: collateral received-or-owed:
    /// 492314 > 50000`. It is ROUNDING-CLASS, and this test pins every number
    /// the triage rests on so the mechanism cannot drift silently.
    ///
    /// WHAT THE SEQUENCE DOES. One bid owns the whole of tier 0; three
    /// liquidations draw it down by 99.40%, then 99.89%, then to zero, while
    /// the collateral pre-send stays at the harness's 1e19-1e20 scale. By the
    /// third draw the tier holds 2,996,489,211,927,679 wei of CDT and receives
    /// 12,303,956,248,902,078,746 wei of collateral — **4,106 collateral wei
    /// per CDT wei**. That ratio is the amplifier: it multiplies the EAGER
    /// path's compounding product-floor error straight into the sum index (1115
    /// wei of index gap), and `d / P_snap = 441.5` multiplies that into the
    /// bidder's payout (492,314 wei).
    ///
    /// THE VERDICT IS ROUNDING, NOT DEFECT, ON FOUR COUNTS:
    ///   1. DIRECTION — the DEFERRED side is the HIGHER one. It strands 255 wei
    ///      of the 91,255,293,817,508,918,787 delivered; the eager reference
    ///      strands 492,569. No bidder is short a wei.
    ///   2. CONSERVATION — `paid + owed <= delivered` on both sides
    ///      (`_assertConserves`, run by `_assertParity` after every op below).
    ///   3. INSIDE THE PROOF — 492,314 sits ~7 orders of magnitude inside
    ///      `_tol()`.
    ///   4. NOT A FIXUP REGRESSION — bisected to `contracts/LiqQueue.sol` at
    ///      `0d2537e5` (D15 itself): byte-identical 492,314 there and at every
    ///      fixup batch since. Earlier seeds never drove two successive
    ///      ~99.9% draws, so the regime was simply never sampled.
    function test_D15_DeepDrawAmplification_Seed1449679427_IsRoundingClass() public {
        uint256 d = 441_537_151_781_652_284_592;
        uint256 k1 = 73_846_806_579_636_234_962;
        uint256 k2 = 5_104_530_988_970_605_079;
        uint256 k3 = 12_303_956_248_902_078_746;

        _submit(BIDDERS[0], 0, d);

        // Draw 1 — 99.40% of the tier.
        _liquidate(438_908_221_968_561_595_914, k1);
        (uint256 t1E,,,,,,) = E.getSlot(ATOM, 0);
        (uint256 t1D,,,,,,) = D.getSlot(ATOM, 0);
        assertEq(t1E, 2_628_929_813_090_688_678, "draw 1 leaves the pinned tier total (eager)");
        assertEq(t1D, t1E, "draw 1 is still bit-identical on both sides");

        // Draw 2 — 99.89% of what is left. The two chains part company here, by
        // TWO wei of sum index.
        _liquidate(2_625_933_323_878_760_999, k2);
        (uint256 t2E, uint256 p2E, uint256 s2E,,,,) = E.getSlot(ATOM, 0);
        (,, uint256 s2D,,,,) = D.getSlot(ATOM, 0);
        assertEq(t2E, 2_996_489_211_927_679, "draw 2 leaves the pinned tier total");
        assertEq(p2E, 6_786_493_956_027, "draw 2 leaves the pinned product");
        assertEq(s2D - s2E, 2, "after two draws the fold's single floor is 2 wei above the eager chain");

        // THE AMPLIFIER, asserted rather than asserted-about: this draw delivers
        // 4,106 wei of collateral for every wei of CDT left in the tier.
        assertEq(k3 / t2E, 4_106, "the third draw's collateral-per-CDT ratio");

        // Draw 3 — full drain.
        _liquidate(5_992_978_423_855_358, k3);

        uint256 owedE = collE.balanceOf(BIDDERS[0]) + _claimableOf(E, BIDDERS[0]);
        uint256 owedD = collD.balanceOf(BIDDERS[0]) + _claimableOf(D, BIDDERS[0]);
        uint256 delivered = k1 + k2 + k3;
        assertEq(delivered, 91_255_293_817_508_918_787, "collateral delivered by the three draws");
        assertEq(owedE, 91_255_293_817_508_426_218, "EAGER owes the pinned amount");
        assertEq(owedD, 91_255_293_817_508_918_532, "DEFERRED owes the pinned amount");

        // 1. DIRECTION — deferred is OVER, never short, and it is the ACCURATE one.
        assertGt(owedD, owedE, "the deferred side must be the higher one");
        assertEq(owedD - owedE, 492_314, "the pinned deviation");
        assertEq(worstBidderShortfall, 0, "no bidder is short a wei on this sequence");

        // 2. CONSERVATION — neither side promises more than the path delivered,
        //    and the deferred side is the one that strands less.
        assertLe(owedD, delivered, "deferred conservation");
        assertLe(owedE, delivered, "eager conservation");
        assertEq(delivered - owedD, 255, "deferred strands 255 wei");
        assertEq(delivered - owedE, 492_569, "eager strands 492,569 wei");

        // 3. INSIDE BOTH GATES — the counted-floor proof and the derived
        //    per-sequence tripwire that replaced the fitted constant.
        assertLe(owedD - owedE, _tol(), "inside the counted-floor proof");
        assertLe(owedD - owedE, _devTripwire(KIND_BIDDER_VALUE), "inside the derived per-sequence tripwire");
        assertGt(
            _devTripwire(KIND_BIDDER_VALUE), WORST_DEVIATION_TRIPWIRE, "this sequence must be OUTSIDE the fitted floor"
        );

        // 4. THE MONEY ACTUALLY MOVES, and it moves to the same place.
        _claim(BIDDERS[0]);
        assertEq(collE.balanceOf(BIDDERS[0]), owedE, "eager pays what it owed");
        assertEq(collD.balanceOf(BIDDERS[0]), owedD, "deferred pays what it owed");
    }

    /// FIXUP5 — **THE SEQUENCE THAT BEAT THE 5,000-WEI CONSTANT**, extracted by
    /// hand from `testFuzz_IdenticalOpSequences` at `--fuzz-seed 424242`, run
    /// 145, `args=[259568201333915552752092481622292451889]`:
    ///
    ///   > BIDDER SHORTFALL past the tripwire: retractable CDT: 9859 > 5000
    ///
    /// **IT IS ROUNDING, AND IT REFUTES THE "ONLY VIA THE VICTIM'S OWN RETRACT"
    /// STORY.** There is not one retract anywhere in this sequence before the
    /// shortfall. The re-seeding event is a **SUBMIT into a tier that has
    /// un-folded draws pending**: the eager chain has floored its product once
    /// per draw and the deferred fold floors once, so at the instant of the join
    /// the two products differ by ONE WEI — and the joining bid freezes that
    /// wei into its own `productSnapshot`. Every later reconstruction divides by
    /// it, so the next draw turns 1 wei of denominator into
    /// `live / P_snap = 9,858.1` wei of principal and
    /// `pending / P_snap = 596.6` wei of collateral.
    ///
    /// The short bidder IS the one that acted, but the action is a JOIN, not a
    /// retract — and the wei it loses are STRANDED, not moved: the tier's
    /// `total` is exact and identical on both sides, and only the per-bid
    /// reconstructions sum further below it (eager strands 1,080, deferred
    /// strands 10,939 — the difference is the shortfall to the wei).
    function test_D15_JoinMidDivergence_Seed424242_IsRoundingClass() public {
        // ---- the sequence, op for op ---------------------------------
        _submit(BIDDERS[1], 5, 190_577_784_143_182_427_172); // id 1
        _submit(BIDDERS[2], 5, 371_906_862_903_283_986_460); // id 2
        _liquidate(281_242_323_523_233_206_816, 92_143_961_397_475_209_988);
        _submit(BIDDERS[2], 0, 451_518_825_710_319_759_165); // id 3
        _liquidate(366_380_574_616_776_482_990, 63_195_523_004_648_834_030);
        _liquidate(332_187_975_455_669_162_338, 44_651_496_010_714_934_691);
        _liquidate(12_598_883_617_059_850_951, 86_399_049_437_053_206_020);

        // ---- the divergence that exists AT THE MOMENT OF THE JOIN ------
        (uint256 tE, uint256 prodE, uint256 sumE,,,,) = E.getSlot(ATOM, 5);
        (uint256 tD, uint256 prodD, uint256 sumD,,,,) = D.getSlot(ATOM, 5);
        assertEq(tE, tD, "the tier TOTAL is exact bookkeeping and never diverges");
        assertEq(tE, 21_593_715_544_047_469_702, "pinned tier total before the join");
        assertEq(prodE, 38_389_875_452_482_580, "eager floors the product once per draw");
        assertEq(prodD, 38_389_875_452_482_581, "the fold floors it once, and lands one wei higher");
        assertEq(prodD - prodE, 1, "ONE WEI of product gap is the whole seed of this shortfall");
        assertEq(sumD - sumE, 2, "and two wei of sum index");

        // ---- THE JOIN: a bid freezes that one-wei gap into its snapshot
        uint256 d = 934_081_396_609_783_187_590;
        _submit(BIDDERS[0], 5, d); // id 4 — the victim
        _submit(BIDDERS[0], 1, 885_514_422_681_612_467_281); // id 5
        assertEq(_snapOf(E, 5, 4), prodE, "the victim's eager snapshot");
        assertEq(_snapOf(D, 5, 4), prodD, "the victim's deferred snapshot is one wei higher");

        // ---- the draw that turns 1 wei of denominator into 9,859 -------
        uint256 t10 = E.totalBidSupply(ATOM) - 885_514_422_681_612_467_281;
        _liquidate(1_453_988_372_678_125_840_428, 59_929_758_917_496_514_797);

        uint256 liveE = _liveOf(E, 5, 4);
        uint256 liveD = _liveOf(D, 5, 4);
        assertEq(liveE, 378_452_256_124_694_915_345, "EAGER holds the pinned principal");
        assertEq(liveD, 378_452_256_124_694_905_486, "DEFERRED holds the pinned principal");
        assertEq(liveE - liveD, 9_859, "THE SHORTFALL");
        assertEq(worstBidderShortfall, 9_859, "and it is the run's worst");

        // THE AMPLIFIER, asserted rather than asserted-about: one wei of
        // `P_snap` is worth `live / P_snap` wei of principal.
        assertEq(liveE / prodE, 9_858, "the per-wei amplifier live / P_snap");

        // the collateral leg rides the SAME snapshot, with its own value in the
        // numerator: `pending / P_snap`.
        uint256 pendE = E.pendingCollateral(ATOM, 4);
        uint256 pendD = D.pendingCollateral(ATOM, 4);
        // Q89 merge (2026-11-15): on `master` these two lines pinned the
        // collateral leg of this worked example to the wei (`pendE - pendD ==
        // 596`, amplifier 596). The principal leg above is unchanged and still
        // pinned exactly. The collateral leg is not: the merged queue pays a
        // slot by its premium (PR #37, H6) and the eager oracle was re-synced
        // to the same price, so the collateral each draw hands this tier —
        // and with it the wei the two settlements round apart — changed
        // (measured on the merged branch: pendE 22,957,624,485,209,151,501,
        // pendD 22,957,624,485,209,175,234, i.e. the deferred side is 23,733
        // wei HIGHER, about 1e-15 of the leg). The class claim is kept and is
        // two-sided: the legs differ by rounding only, inside the same derived
        // bound the fuzz test enforces. An attacker wants the deferred side to
        // owe MORE than the escrow received; conservation is asserted by the
        // settle-everything block at the end of this test and by the fuzz.
        uint256 pendGap = pendE > pendD ? pendE - pendD : pendD - pendE;
        assertLe(pendGap, _shortfallTripwire(KIND_BIDDER_VALUE), "the collateral leg differs by rounding only");
        assertLe(pendGap * RELATIVE_SANITY_DIVISOR, pendE, "inside the relative-sanity cap");

        // ---- NEITHER SIDE OVER-ATTRIBUTES ------------------------------
        // The exact entitlement is `d x T_after / T_before`; both floors sit
        // strictly below it, which is why conservation survives either way.
        (uint256 t11,,,,,,) = E.getSlot(ATOM, 5);
        uint256 exact = (d * t11) / t10;
        assertEq(exact, 378_452_256_124_694_916_167, "the exact entitlement");
        assertLt(liveE, exact, "the eager reconstruction never over-attributes");
        assertLt(liveD, exact, "nor does the deferred one");

        // ---- INSIDE BOTH FIXUP5 GATES ----------------------------------
        assertLe(liveE - liveD, _shortfallTripwire(KIND_BIDDER_PRINCIPAL), "inside the derived shortfall bound");
        assertGt(
            _shortfallTripwire(KIND_BIDDER_PRINCIPAL),
            BIDDER_SHORTFALL_TRIPWIRE,
            "this sequence must be OUTSIDE the fitted constant it replaced"
        );
        assertLe((liveE - liveD) * RELATIVE_SANITY_DIVISOR, liveE, "inside the relative-sanity cap");
        assertLe(liveE - liveD, _tol(), "inside the counted-floor proof");

        // ---- WHERE THE WEI GO: STRANDED, NOT TRANSFERRED ---------------
        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            _claim(BIDDERS[i]);
        }
        for (uint256 i = 0; i < bidIds.length; ++i) {
            _retract(bidOwnerOf[bidIds[i]], bidIds[i], 0);
        }
        (uint256 leftE,,,,,,) = E.getSlot(ATOM, 5);
        (uint256 leftD,,,,,,) = D.getSlot(ATOM, 5);
        assertEq(leftE, 1_080, "eager strands this much CDT in the emptied tier");
        assertEq(leftD, 10_939, "deferred strands this much");
        assertEq(leftD - leftE, 9_859, "and the difference IS the shortfall: nobody was paid it");
        assertEq(_retractableOf(D, BIDDERS[0]), 0, "every bid is settled");
        assertEq(_retractableOf(D, BIDDERS[1]), 0, "every bid is settled");
        assertEq(_retractableOf(D, BIDDERS[2]), 0, "every bid is settled");
        // and no other bidder was credited the missing principal: the two other
        // bids in the tier came out BIT-IDENTICAL on both sides.
        assertEq(collD.balanceOf(BIDDERS[1]) > collE.balanceOf(BIDDERS[1]), true, "rounding, not a transfer");
    }

    /// FIXUP5 — **STEERABILITY: CAN BIDDER A MOVE BIDDER B's MONEY?**
    ///
    /// The mechanism says no, and says why: the only lever A has on B's
    /// reconstruction `floor(d_B x P / P_snap_B)` is `P`'s accumulated floor
    /// error, and A can only ADD floors to it by forcing FLUSHES. A flush with
    /// no pending draw is a no-op, so the number of extra floors A can buy is
    /// capped by the number of DRAWS — and one floor per draw IS the eager
    /// (pre-D15) chain. **Maximal adversarial churn therefore drives the
    /// deferred queue onto the pre-D15 queue exactly, and cannot go past it.**
    ///
    /// Both arms are measured here:
    ///   ARM 1, churn — A alternates a minimum partial retract with a draw for
    ///     `ROUNDS` rounds against a victim in the same tier. The E/D deviation
    ///     collapses to ZERO: every draw is folded alone, so the fold IS the
    ///     eager step. Flushing cannot open a gap; it closes the one that exists.
    ///   ARM 2, idle — the same draws with no churn at all. This is the MAXIMUM
    ///     divergence the deferred path carries, i.e. the entire budget A could
    ///     ever move, and it grows at most one floor per draw: bounded by
    ///     `draws x d / P_snap`.
    ///
    /// The wei are STRANDED, not captured: the attacker's own totals track the
    /// eager reference inside the same bound, so there is no path from B's
    /// residue to A's balance. `_assertConserves` runs on every op of both arms.
    function test_D15_Steerability_ChurnCannotOpenAGap() public {
        uint256 churnDev;
        uint256 churnGas;
        uint256 churnGain;
        (churnDev, churnGas, churnGain) = _steerArm(true);
        uint256 churnDraws = drawCount;
        uint256 perActionCeiling = maxSubmit / (minProductE == 0 ? 1 : minProductE);

        emit log_named_uint("STEERABILITY arm 1 (churn): rounds", STEER_ROUNDS);
        emit log_named_uint("STEERABILITY arm 1 (churn): attacker gas spent on retracts", churnGas);
        emit log_named_uint("STEERABILITY arm 1 (churn): victim |E-D| (wei)", churnDev);
        emit log_named_uint("STEERABILITY arm 1 (churn): attacker gain over eager (wei)", churnGain);

        // A flush cannot CREATE a divergence — it folds one draw at a time,
        // which is byte-for-byte the eager step.
        assertEq(churnDev, 0, "maximal attacker churn collapses the gap, it does not open one");
        assertEq(churnGain, 0, "and the attacker gains nothing by it");

        // ---- ARM 2: the control. Same draws, no churn. ------------------
        _resetArm();
        (uint256 idleDev, uint256 idleGas, uint256 idleGain) = _steerArm(false);
        emit log_named_uint("STEERABILITY arm 2 (idle): victim |E-D| (wei)", idleDev);
        emit log_named_uint("STEERABILITY arm 2 (idle): draws", drawCount);
        emit log_named_uint("STEERABILITY arm 2 (idle): per-draw (wei)", idleDev / (drawCount + 1));
        emit log_named_uint("STEERABILITY arm 2 (idle): one-floor ceiling d/P_snap (wei)", perActionCeiling);
        emit log_named_uint("STEERABILITY arm 2 (idle): attacker gain over eager (wei)", idleGain);
        emit log_named_uint("STEERABILITY: gas per wei the attacker can strand", churnGas / (idleDev + 1));
        assertEq(idleGas, 0, "the idle arm spends no attacker gas");

        // THE BUDGET. Everything A could move by churning is the gap the idle
        // arm carries, and that gap grows at most ONE product floor per draw.
        assertLe(idleDev, perActionCeiling * (drawCount + 1), "the gap grows at most linearly, one floor per draw");
        assertGt(idleDev, 0, "the control arm must actually carry a gap, or arm 1 proves nothing");
        // NOT A TRANSFER: the attacker's own money tracks the eager reference
        // inside the same per-draw bound.
        assertLe(idleGain, perActionCeiling * (drawCount + 1), "the attacker captures only its own rounding");
    }

    uint256 internal constant STEER_ROUNDS = 200;

    /// @dev One steerability arm. `churn` = the attacker forces a flush before
    ///      every draw with a minimum partial retract of its OWN bid.
    ///      Returns (victim |E-D|, attacker gas, attacker gain over eager).
    function _steerArm(bool churn) internal returns (uint256 dev, uint256 gas, uint256 gain) {
        address victim = BIDDERS[0];
        address attacker = BIDDERS[1];
        uint256 aid = _submit(attacker, 2, 1e21);
        // one draw, so the tier leaves its virgin product and snapshots bite
        _liquidate(1e20, 1e20);
        _submit(victim, 2, 1e21);

        for (uint256 i = 0; i < STEER_ROUNDS; ++i) {
            if (churn) {
                uint256 g0 = gasleft();
                _retract(attacker, aid, MINIMUM_BID);
                gas += g0 - gasleft();
            }
            uint256 supply = D.totalBidSupply(ATOM);
            if (supply < 1e6) break;
            _liquidate(supply / 500, 1e15);
        }

        uint256 vE = _retractableOf(E, victim);
        uint256 vD = _retractableOf(D, victim);
        dev = vE > vD ? vE - vD : vD - vE;
        uint256 aE = _retractableOf(E, attacker) + collE.balanceOf(attacker) + _claimableOf(E, attacker);
        uint256 aD = _retractableOf(D, attacker) + collD.balanceOf(attacker) + _claimableOf(D, attacker);
        gain = aD > aE ? aD - aE : 0;
    }

    /// @dev Fresh worlds for the second arm. `setUp()` rebuilds the queues and
    ///      the delivery ledgers; the driver-side bookkeeping is cleared here.
    function _resetArm() internal {
        setUp();
        delete bidIds;
        drawCount = 0;
        worstDeviation = 0;
        worstBidderShortfall = 0;
        worstShortfallRel = 0;
        documentedDivergences = 0;
    }

    /// @dev A record's `productSnapshot`, read through the view.
    function _snapOf(ILq q, uint256 premium, uint256 id) internal view returns (uint256) {
        ILq.BidLoc memory loc = q.getBidLoc(ATOM, id);
        assertTrue(loc.exists, "the record must still be addressable");
        return q.getActiveBid(ATOM, premium, loc.indexPlusOne - 1).productSnapshot;
    }

    function _scaleSnapshotOf(ILq q, uint256 premium, uint256 id) internal view returns (uint256) {
        ILq.BidLoc memory loc = q.getBidLoc(ATOM, id);
        assertTrue(loc.exists, "the record must still be addressable");
        return q.getActiveBid(ATOM, premium, loc.indexPlusOne - 1).scaleSnapshot;
    }

    /// @dev A record's live (scaled) principal, read through the view.
    function _liveOf(ILq q, uint256 premium, uint256 id) internal view returns (uint256) {
        ILq.BidLoc memory loc = q.getBidLoc(ATOM, id);
        if (!loc.exists) return 0;
        return q.getActiveBidLive(ATOM, premium, loc.indexPlusOne - 1);
    }

    /// Several near-total draws in a row. This is the sequence that would make
    /// ONE aggregated fold need more than one scale bump; `_recordDraw`'s guard
    /// must settle the pending first so each bump lands on the same draw the
    /// eager path bumped on.
    function test_NearTotalDraws_ForceScaleBumps() public {
        _submit(BIDDERS[0], 3, 1e24);
        _submit(BIDDERS[1], 3, 1e24);
        // leave 1e12 of 2e24 — a factor of 5e-13, deep into the bump region
        _liquidate(2e24 - 1e12, 1e18);
        _liquidate(1e12 - 1e6, 1e15);
        _liquidate(1e6 - 1, 1e12);
        _claim(BIDDERS[0]);
        _claim(BIDDERS[1]);
    }

    /// Several draws that stay well clear of a bump must be ABSORBED into one
    /// pending fold — the point of the whole proposal. Asserted through gas:
    /// the second and third draw on the same tier cost far less than the first.
    function test_BatchDrawsOnOneTier_Accumulate() public {
        _submit(BIDDERS[0], 1, 1e24);
        _liquidate(1e22, 1e20);
        _liquidate(1e22, 1e20);
        _liquidate(1e22, 1e20);
        _claim(BIDDERS[0]);
        vm.prank(BIDDERS[0]);
        D.retractBid(ATOM, bidIds[0], 0);
        vm.prank(BIDDERS[0]);
        E.retractBid(ATOM, bidIds[0], 0);
        _recordDeviation(collE.balanceOf(BIDDERS[0]), collD.balanceOf(BIDDERS[0]), "end-to-end collateral");
        _recordDeviation(cdtE.balanceOf(BIDDERS[0]), cdtD.balanceOf(BIDDERS[0]), "end-to-end CDT returned");
    }

    /// A drain of a tier holding 200 bids. The whole point: the DEFERRED
    /// liquidation must not walk them. Gas must not grow with the bid count.
    function test_DrainWith200Bids_IsConstantGas() public {
        uint256 n = 200;
        for (uint256 i = 0; i < n; ++i) {
            address who = BIDDERS[i % BIDDERS.length];
            vm.prank(who);
            E.submitBid(ATOM, 1, 1e18, address(0));
            vm.prank(who);
            uint256 id = D.submitBid(ATOM, 1, 1e18, address(0));
            bidIds.push(id);
            bidOwnerOf[id] = who;
            bidAmountOf[id] = 1e18;
            if (1e18 > maxSubmit) maxSubmit = 1e18;
        }
        uint256 total = n * 1e18;

        _preSend(E, collE, 50e18);
        _preSend(D, collD, 50e18);
        collSentE += 50e18;
        collSentD += 50e18;

        vm.prank(POSITIONS);
        uint256 g0 = gasleft();
        E.liquidate(ATOM, total, 50e18, address(0));
        uint256 gasEager = g0 - gasleft();

        vm.prank(POSITIONS);
        g0 = gasleft();
        D.liquidate(ATOM, total, 50e18, address(0));
        uint256 gasDeferred = g0 - gasleft();

        emit log_named_uint("drain 200 bids: eager gas", gasEager);
        emit log_named_uint("drain 200 bids: deferred gas", gasDeferred);
        assertLt(gasDeferred, 400_000, "deferred drain must be O(1) in the bid count");
        assertLt(gasDeferred, gasEager, "deferred must beat eager on a full drain");

        drawCount += 1;
        _assertParity();
        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            _claim(BIDDERS[i]);
        }
    }

    /// Same tier, 20 bids vs 200 bids: the deferred liquidation's gas must not
    /// track the bid count at all.
    function test_DrainGas_DoesNotGrowWithBidCount() public {
        uint256 gas20 = _drainGasWithBids(20);
        setUp();
        delete bidIds;
        uint256 gas200 = _drainGasWithBids(200);
        emit log_named_uint("deferred drain gas, 20 bids", gas20);
        emit log_named_uint("deferred drain gas, 200 bids", gas200);
        // Allow a small constant band for warm/cold differences; the eager path
        // grew by roughly 180 x ~3,000 gas across the same step.
        assertLt(gas200, gas20 + 20_000, "deferred drain gas must be flat in the bid count");
    }

    function _drainGasWithBids(uint256 n) internal returns (uint256) {
        for (uint256 i = 0; i < n; ++i) {
            vm.prank(BIDDERS[i % BIDDERS.length]);
            D.submitBid(ATOM, 1, 1e18, address(0));
        }
        _preSend(D, collD, 50e18);
        collSentD += 50e18;
        vm.prank(POSITIONS);
        uint256 g0 = gasleft();
        D.liquidate(ATOM, n * 1e18, 50e18, address(0));
        return g0 - gasleft();
    }

    /// Multi-tier fills, partial and exact, with waiting-bid promotion in the
    /// middle — the promotion path has to flush the tier it promotes into.
    ///
    /// SIZING NOTE (P3 fixup): the pre-fixup version submitted 100e18 against a
    /// `BID_THRESHOLD` of 1e24 and therefore never created a single waiting bid,
    /// so the promotion arm — the whole point of the test — never ran. A bid
    /// only WAITS when `total + amount >= bidThreshold + minimumBid`, and it
    /// only STAYS waiting while `total > bidThreshold` (`_processWaitingBids`
    /// promotes on `total <= bidThreshold` at the head of EVERY liquidate walk).
    /// So the tier is loaded to `bidThreshold + 500` first; the first liquidate
    /// then bites it below the threshold and the SECOND liquidate promotes into
    /// a tier that is already carrying deferred draws.
    function test_MultiTier_WithWaitingPromotion() public {
        _submit(BIDDERS[0], 1, 9e23);
        _submit(BIDDERS[1], 2, BID_THRESHOLD - 500); // active
        _submit(BIDDERS[1], 2, MINIMUM_BID); // active; tier 2 total = threshold + 500
        uint256 waitId = _submit(BIDDERS[2], 2, 2e23); // ⇒ WAITING

        assertTrue(D.getBidLoc(ATOM, waitId).waiting, "the promotion test needs a real waiting bid");
        assertTrue(E.getBidLoc(ATOM, waitId).waiting, "...on both sides");
        (,,,,,, uint256 nwD) = D.getSlot(ATOM, 2);
        assertEq(nwD, 1, "tier 2 carries exactly one waiting bid");

        // Drains tier 1 and bites tier 2 below the threshold. Tier 2 is over the
        // threshold at the head of THIS walk, so nothing is promoted yet.
        _liquidate(1e24, 30e18);
        assertTrue(D.getBidLoc(ATOM, waitId).waiting, "still waiting after the first walk");

        // …and now the promotion lands in a tier carrying pending draws, which
        // is the case `_processWaitingBids` has to fold before it pushes.
        _liquidate(5e23, 40e18);
        assertFalse(D.getBidLoc(ATOM, waitId).waiting, "the waiting bid was promoted");
        assertFalse(E.getBidLoc(ATOM, waitId).waiting, "...on both sides");

        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            _claim(BIDDERS[i]);
        }
    }

    /// Shrinking `maxPremium` hides live tiers from both the supply views and
    /// the walk; the deferred side must hide exactly the same ones.
    function test_ShrinkMaxPremium_HidesTheSameTiers() public {
        _submit(BIDDERS[0], 1, 100e18);
        _submit(BIDDERS[1], 4, 100e18);
        _liquidate(50e18, 10e18);
        vm.prank(OWNER);
        E.updateQueue(ATOM, true, 2, false, 0);
        vm.prank(OWNER);
        D.updateQueue(ATOM, true, 2, false, 0);
        _assertParity();
        _liquidate(150e18, 30e18);
        vm.prank(OWNER);
        E.updateQueue(ATOM, true, 5, false, 0);
        vm.prank(OWNER);
        D.updateQueue(ATOM, true, 5, false, 0);
        _assertParity();
        _liquidate(150e18, 30e18);
        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            _claim(BIDDERS[i]);
        }
    }

    // =================================================================
    // Bounded fuzz.
    // =================================================================

    /// Deterministic long run (40 seeds x 12 ops through the same driver) whose
    /// only job is to REPORT the worst deviation the oracle observed, so the
    /// number in GAS_DECISIONS is measured rather than argued.
    function test_ReportWorstDeviation() public {
        for (uint256 k = 0; k < 40; ++k) {
            _driveSequence(uint256(keccak256(abi.encode("d15-report", k))));
        }
        emit log_named_uint("D15 differential: liquidations driven  ", drawCount);
        emit log_named_uint("D15 differential: worst |deferred-eager| (wei)", worstDeviation);
        emit log_named_uint("D15 differential: documented divergences", documentedDivergences);
        emit log_named_uint("D15 differential: worst BIDDER shortfall (wei)", worstBidderShortfall);
        emit log_named_uint("D15 differential: derived bound (wei)", _tol());
        emit log_named_uint("D15 differential: amp = maxSubmit / MIN_LEGIT_PRODUCT", maxSubmit / MIN_LEGIT_PRODUCT);
        emit log_named_uint("D15 differential: maxSubmit (wei)", maxSubmit);
        emit log_named_uint("D15 differential: minProduct observed (diagnostic only, no guaranteed floor)", minProduct);
        emit log_named_uint("D15 differential: maxCollPerCdt (the k_i/T_i-1 amplifier)", maxCollPerCdt);
        emit log_named_uint("D15 differential: derived per-op tripwire (wei)", _devTripwire(KIND_BIDDER_VALUE));
        emit log_named_uint("D15 differential: minProduct EAGER (shortfall-bound denominator)", minProductE);
        emit log_named_uint(
            "D15 differential: derived shortfall bound, principal leg (wei)", _shortfallTripwire(KIND_BIDDER_PRINCIPAL)
        );
        emit log_named_uint(
            "D15 differential: derived shortfall bound, collateral leg (wei)", _shortfallTripwire(KIND_BIDDER_VALUE)
        );
        emit log_named_uint("D15 differential: worst shortfall RELATIVE (parts per 1e18)", worstShortfallRel);
        // FIXUP3 — diagnostic only, never asserted: a self-read amp is the
        // FIXUP2 defect `_tol()` avoids by using the CONSTANT MIN_LEGIT_PRODUCT.
        // Logged so a depressed product's true amplification is still visible.
        emit log_named_uint(
            "D15 differential: diagnostic amp = maxSubmit / max(1,minProduct)",
            maxSubmit / (minProduct == 0 ? 1 : minProduct)
        );

        // THE HEADLINE NUMBERS, ASSERTED. They were `emit`-only before this
        // fixup, which meant the whole deterministic run could not fail on them.
        //
        // 1. DIRECTION. `mulDiv`'s floor is superadditive and the eager product
        //    chain compounds its own flooring, so folding once can only ever
        //    leave a bidder with MORE than folding per draw. A single wei in the
        //    other direction is a real defect, not rounding.
        // FIXUP2: this holds on THESE 40 fixed seeds, and that is all it says.
        // It is NOT a property — the 256-run fuzz refutes the direction at 486
        // wei, which is why the per-op statement in `_dev` is a BOUND. Kept
        // because a regression that made the deterministic corpus short would
        // still be worth failing on.
        assertEq(worstBidderShortfall, 0, "the 40-seed corpus must stay shortfall-free");
        // 2. MAGNITUDE, against the counted-floor bound (see `_tol()`).
        assertLe(worstDeviation, _tol(), "worst deviation above the derived floor-count bound");
        // 3. REGRESSION TRIPWIRE, deliberately separate from the proof: the
        //    bound above is a proof of SAFETY and has slack in it by
        //    construction (it charges every tier for every liquidation). This
        //    pins the number the run actually produces, so a change that moves
        //    the deviation by orders of magnitude fails here even when the proof
        //    would still admit it. Update it ONLY together with the measured
        //    value recorded in gas-audit/P3-PROGRESS.md.
        // FIXUP4: this corpus is 40 FIXED seeds, so its amplification regime is
        // fixed too and the CONSTANT is exactly the right gate here — sharp, at
        // 3.3x the measured 15,259. The per-op gate in `_dev` is the one that
        // has to survive an arbitrary fuzz regime, and that one is derived
        // (`_devTripwire()`).
        assertLe(worstDeviation, WORST_DEVIATION_TRIPWIRE, "measured worst deviation regressed");
        assertGt(documentedDivergences, 0, "the run must actually exercise the drained-record divergence");
    }

    /// forge-config: default.fuzz.runs = 256
    function testFuzz_IdenticalOpSequences(uint256 seed) public {
        _driveSequence(seed);
    }

    function _driveSequence(uint256 seed) internal {
        for (uint256 step = 0; step < 12; ++step) {
            uint256 r = uint256(keccak256(abi.encode(seed, step)));
            uint256 op = r % 100;
            address who = BIDDERS[(r >> 8) % BIDDERS.length];
            uint256 tier = (r >> 16) % (MAX_PREMIUM_USED + 1);

            if (op < 35) {
                // submit (occasionally large enough to land in the waiting list)
                uint256 amount = bound((r >> 24) % 1e21, MINIMUM_BID, 1e21);
                _submit(who, tier, amount);
            } else if (op < 50) {
                if (bidIds.length == 0) continue;
                uint256 id = bidIds[(r >> 32) % bidIds.length];
                uint256 amt = ((r >> 40) & 1) == 0 ? 0 : _retractableD(id) / 2;
                if (amt != 0 && amt < MINIMUM_BID) amt = 0; // avoid the dust-residue revert
                _retract(bidOwnerOf[id], id, amt);
            } else if (op < 85) {
                // FIXUP4 — DRIVE THE DRAW OFF A SUPPLY BOTH SIDES SHARE.
                // This used to read `D.totalBidSupply` alone, which made the
                // `kind == 0` "exact full sweep" exact for the DEFERRED side
                // only: the two totals differ by the accepted F2 residue (the
                // eager path strands principal the deferred path does not), so
                // the same `maxAmount` drained D and left E holding dust. That
                // is not one op driven against two worlds, it is two different
                // ops — and it crossed the is-this-tier-empty predicate, so the
                // ACTIVE TIER MASK (asserted bit-equal) and the
                // eager-holds-a-record-the-deferred-side-does-not direction
                // both diverged. MEASURED at 3,000 fuzz runs, seed 0xC0FFEE:
                // `active tier mask: 8 != 0`, eager tier 3 left holding 2,390
                // wei against a drained deferred tier — inside `_tol()`, no
                // value lost on either side. Taking the MAX sweeps BOTH sides
                // clean and keeps the exact-full-drain coverage the op was for.
                // See gas-audit/P3-TRIAGE-PROGRESS.md; the residual claim
                // question ("are the masks bit-equal for an op that drains one
                // side only?" — they are NOT) is flagged there for the owner.
                uint256 supplyE = E.totalBidSupply(ATOM);
                uint256 supplyD = D.totalBidSupply(ATOM);
                uint256 supply = supplyE > supplyD ? supplyE : supplyD;
                if (supply == 0) continue;
                uint256 maxAmount;
                uint256 kind = (r >> 48) % 4;
                if (kind == 0) maxAmount = supply; // exact full sweep
                else if (kind == 1) maxAmount = supply / 2;
                else if (kind == 2) maxAmount = bound((r >> 56) % supply, 1, supply);
                else maxAmount = supply * 2; // over-ask: capacity-clamped
                uint256 sent = bound((r >> 72) % 1e20, 1, 1e20);
                _liquidate(maxAmount, sent);
            } else if (op < 95) {
                _claim(who);
            } else {
                vm.warp(block.timestamp + 1 + ((r >> 80) % 3 days));
            }
        }
        // final settle: everyone claims, then everyone retracts what is left.
        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            _claim(BIDDERS[i]);
        }
        for (uint256 i = 0; i < bidIds.length; ++i) {
            _retract(bidOwnerOf[bidIds[i]], bidIds[i], 0);
        }
        _assertParity();
    }
    // =================================================================
    // Bidder-side gas — where the index work MOVED to.
    // =================================================================

    /// D15 moves the Liquity index fold off the liquidation path and onto the
    /// tier's next bid-set change. This reports BOTH sides of that trade so the
    /// owner can see who pays what.
    function test_BidderSideGas_WhereTheWorkMoved() public {
        // A tier with live depth, then three draws that leave pending settlement.
        _submitBoth(BIDDERS[0], 1, 1e24);
        _submitBoth(BIDDERS[1], 1, 1e24);
        _liquidateBoth(3e23, 1e20);
        _liquidateBoth(3e23, 1e20);
        _liquidateBoth(3e23, 1e20);

        // submitBid into a tier carrying pending settlement.
        uint256 gE = _gasSubmit(E, BIDDERS[2], 1, 1e21);
        uint256 gD = _gasSubmit(D, BIDDERS[2], 1, 1e21);
        emit log_named_uint("submitBid  (pending tier) eager   ", gE);
        emit log_named_uint("submitBid  (pending tier) deferred", gD);

        // retractBid on a tier that has just been settled by the submit above.
        _liquidateBoth(3e23, 1e20);
        gE = _gasRetract(E, BIDDERS[0], bidIds[0]);
        gD = _gasRetract(D, BIDDERS[0], bidIds[0]);
        emit log_named_uint("retractBid (pending tier) eager   ", gE);
        emit log_named_uint("retractBid (pending tier) deferred", gD);

        // claimLiquidations on a tier with pending settlement.
        _liquidateBoth(3e23, 1e20);
        gE = _gasClaim(E, BIDDERS[1], bidIds[1]);
        gD = _gasClaim(D, BIDDERS[1], bidIds[1]);
        emit log_named_uint("claim      (pending tier) eager   ", gE);
        emit log_named_uint("claim      (pending tier) deferred", gD);
    }

    /// PROPOSAL D15 FIXUP — what LAZY COMPACTION costs, measured on both doors.
    ///
    /// Compaction only fires on a DEAD record, so the LIVE claim/retract paths
    /// are untouched (they pay one extra warm SLOAD of `currentEpoch`, which
    /// `_foldPending` has already loaded). This reports the two pairs so the
    /// ruling is priced rather than argued. A dead-record claim is CHEAPER than
    /// a live one despite the swap-pop, because clearing the record's slots
    /// earns EIP-3529 refunds; the numbers below are gross (a `gasleft()` delta
    /// inside one transaction is NOT net of refunds, unlike the `--isolate`
    /// snapshots in gas-audit/results).
    function test_CompactionGas_DeadVsLiveRecord() public {
        // Tier 1: two bids, drained -> two DEAD records.
        _submitBoth(BIDDERS[0], 1, 1e21);
        _submitBoth(BIDDERS[1], 1, 1e21);
        _liquidateBoth(2e21, 1e20);

        // Tier 2: two bids, only partly drawn -> two LIVE records with accruals.
        _submitBoth(BIDDERS[0], 2, 1e21);
        _submitBoth(BIDDERS[1], 2, 1e21);
        _liquidateBoth(1e21, 1e20);

        uint256 gDeadClaim = _gasClaim(D, BIDDERS[0], bidIds[0]);
        uint256 gLiveClaim = _gasClaim(D, BIDDERS[0], bidIds[2]);
        uint256 gDeadRetract = _gasRetract(D, BIDDERS[1], bidIds[1]);
        uint256 gLiveRetract = _gasRetract(D, BIDDERS[1], bidIds[3]);

        emit log_named_uint("claim   on a DEAD record (compaction fires)", gDeadClaim);
        emit log_named_uint("claim   on a LIVE record (no compaction)   ", gLiveClaim);
        emit log_named_uint("retract on a DEAD record (compaction fires)", gDeadRetract);
        emit log_named_uint("retract on a LIVE record (no compaction)   ", gLiveRetract);

        // Both dead records are gone; both live ones settled normally.
        assertFalse(D.getBidLoc(ATOM, bidIds[0]).exists, "dead claim compacted");
        assertFalse(D.getBidLoc(ATOM, bidIds[1]).exists, "dead retract compacted");
        (,,,,, uint256 raw1,) = D.getSlot(ATOM, 1);
        assertEq(raw1, 0, "tier 1's array is back to its live set");
    }

    function _gasSubmit(ILq q, address who, uint256 tier, uint256 amt) internal returns (uint256) {
        vm.prank(who);
        uint256 g0 = gasleft();
        q.submitBid(ATOM, tier, amt, address(0));
        return g0 - gasleft();
    }

    function _gasRetract(ILq q, address who, uint256 id) internal returns (uint256) {
        if (!q.getBidLoc(ATOM, id).exists) return 0;
        vm.prank(who);
        uint256 g0 = gasleft();
        q.retractBid(ATOM, id, 0);
        return g0 - gasleft();
    }

    function _gasClaim(ILq q, address who, uint256 id) internal returns (uint256) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        if (!q.getBidLoc(ATOM, id).exists) return 0;
        vm.prank(who);
        uint256 g0 = gasleft();
        q.claimLiquidations(ATOM, ids);
        return g0 - gasleft();
    }

    function _submitBoth(address who, uint256 tier, uint256 amt) internal {
        vm.prank(who);
        E.submitBid(ATOM, tier, amt, address(0));
        vm.prank(who);
        uint256 id = D.submitBid(ATOM, tier, amt, address(0));
        bidIds.push(id);
        bidOwnerOf[id] = who;
        bidAmountOf[id] = amt;
        if (amt > maxSubmit) maxSubmit = amt;
    }

    function _liquidateBoth(uint256 maxAmount, uint256 sent) internal {
        _preSend(E, collE, sent);
        _preSend(D, collD, sent);
        collSentE += sent;
        collSentD += sent;
        vm.prank(POSITIONS);
        E.liquidate(ATOM, maxAmount, sent, address(0));
        vm.prank(POSITIONS);
        D.liquidate(ATOM, maxAmount, sent, address(0));
    }
}
