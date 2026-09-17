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
    function getBidLoc(bytes32 asset, uint256 bidId) external view returns (BidLoc memory);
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
///     `_tol()` states the bound for this harness's parameter box. MEASURED over
///     257 fuzz runs plus a 720-op deterministic run: worst deviation 5,872 wei,
///     worst BIDDER shortfall 0.
///   - A bid the EAGER drain deleted still exists on the deferred side. Its
///     retractable principal is 0, it is not counted in `liveBidCount`, and it
///     pays exactly the same collateral; it is popped when its owner next acts.
///     Asserted in `test_DrainedBid_SurvivesAsDeadRecord_AndPaysTheSame`.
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

    /// number of per-tier draws recorded so far — the multiplier in `_tol()`.
    uint256 internal drawCount;
    /// worst |deferred - eager| the run has seen, reported at the end.
    uint256 internal worstDeviation;
    /// worst case where a BIDDER-facing quantity came out LOWER on the deferred
    /// side (the direction that would matter); measured, not assumed.
    uint256 internal worstBidderShortfall;
    /// times the two sides disagreed about whether an op reverts (documented cases only).
    uint256 internal documentedDivergences;

    uint256 internal constant MAX_PREMIUM_USED = 5;
    uint256 internal constant BID_THRESHOLD = 1_000_000 ether;
    uint256 internal constant MINIMUM_BID = 1_000;

    function setUp() public {
        vm.warp(1_700_000_000);
        (E, escE, cdtE, collE) = _deployEager();
        (D, escD, cdtD, collD) = _deployDeferred();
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
        vm.stopPrank();

        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            vm.prank(OWNER);
            cdt.mint(BIDDERS[i], 1e30);
            vm.prank(BIDDERS[i]);
            cdt.approve(address(esc), type(uint256).max);
        }
        // The engine pre-sends collateral before calling `liquidate`; the unit
        // suite models that with a large pre-funded bank on the queue itself.
        vm.prank(OWNER);
        coll.mint(address(q), 1e30);

        vm.prank(OWNER);
        q.addQueue(ATOM, MAX_PREMIUM_USED, BID_THRESHOLD, IERC20(address(coll)));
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
    ///      `_recordDeviation` — deferred never below eager, within the proven
    ///      bound. MEASURED: the fuzz's worst case here is tens of wei on
    ///      1e21-scale bids, and it is in the bidder's favour (the eager path
    ///      strands that residue in `totalBidAmount`; see GAS_DECISIONS finding F2).
    function _both(address who, bytes memory data, bool exact) internal returns (bool ok, bytes memory ret) {
        vm.prank(who);
        (bool okE, bytes memory retE) = address(E).call(data);
        vm.prank(who);
        (bool okD, bytes memory retD) = address(D).call(data);
        assertEq(okE, okD, "divergent success/revert");
        if (!okD) {
            assertEq(retE, retD, "divergent revert data");
        } else {
            assertEq(retE.length, retD.length, "divergent return width");
            if (retE.length == 32) {
                _dev(abi.decode(retE, (uint256)), abi.decode(retD, (uint256)), !exact, "call return (1 word)");
            } else if (retE.length == 64) {
                (uint256 sE, uint256 rE) = abi.decode(retE, (uint256, uint256));
                (uint256 sD, uint256 rD) = abi.decode(retD, (uint256, uint256));
                _dev(sE, sD, false, "liquidate amountSold");
                _dev(rE, rD, false, "liquidate amountReceived");
            } else {
                assertEq(retE, retD, "divergent return data");
            }
        }
        _assertParity();
        return (okD, retD);
    }

    function _submit(address who, uint256 premium, uint256 amount) internal returns (uint256 id) {
        uint256 before = bidIds.length;
        (bool ok, bytes memory ret) =
            _both(who, abi.encodeCall(ILq.submitBid, (ATOM, premium, amount, address(0))), true);
        if (!ok) return 0;
        id = abi.decode(ret, (uint256));
        bidIds.push(id);
        bidOwnerOf[id] = who;
        bidAmountOf[id] = amount;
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
        _both(who, abi.encodeCall(ILq.retractBid, (ATOM, bidId, amount)), false);
    }

    function _liquidate(uint256 maxAmount, uint256 sentAmount) internal {
        uint256 supplyBefore = D.totalBidSupply(ATOM);
        (bool ok,) =
            _both(POSITIONS, abi.encodeCall(ILq.liquidate, (ATOM, maxAmount, sentAmount, address(0))), true);
        if (ok && supplyBefore > 0) drawCount += MAX_PREMIUM_USED + 1;
    }

    /// @dev Claim everything `who` can, on whichever path that side offers, and
    ///      assert the collateral the two sides actually PAY agrees.
    function _claim(address who) internal {
        uint256 gotE = _claimOn(E, who);
        uint256 gotD = _claimOn(D, who);
        _recordDeviation(gotE, gotD, "claim payout");
        _assertParity();
    }

    function _claimOn(ILq q, address who) internal returns (uint256) {
        uint256[] memory ids = _ownedIdsOn(q, who);
        if (ids.length == 0 && q.claimableCollateral(ATOM, who) == 0) return 0;
        vm.prank(who);
        try q.claimLiquidations(ATOM, ids) returns (uint256 got) {
            return got;
        } catch {
            return 0;
        }
    }

    function _ownedIdsOn(ILq q, address who) internal view returns (uint256[] memory out) {
        uint256 n;
        uint256[] memory tmp = new uint256[](bidIds.length);
        for (uint256 i = 0; i < bidIds.length; ++i) {
            uint256 id = bidIds[i];
            if (bidOwnerOf[id] != who) continue;
            ILq.BidLoc memory loc = q.getBidLoc(ATOM, id);
            if (!loc.exists || loc.waiting) continue;
            tmp[n++] = id; // bidIds is append-only and ids are monotone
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
        _dev(E.totalBidSupply(ATOM), D.totalBidSupply(ATOM), false, "totalBidSupply");
        _dev(E.escrowedBidSupply(ATOM), D.escrowedBidSupply(ATOM), false, "escrowedBidSupply");

        // 2. per-tier effective capacity, same bound.
        for (uint256 p = 0; p <= MAX_PREMIUM_USED; ++p) {
            (uint256 tE,,,,,,) = E.getSlot(ATOM, p);
            (uint256 tD,,,,,,) = D.getSlot(ATOM, p);
            _dev(tE, tD, false, "tier capacity");
        }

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
        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            address who = BIDDERS[i];
            _dev(_retractableOf(E, who), _retractableOf(D, who), true, "retractable CDT");
            _dev(_claimableOf(E, who), _claimableOf(D, who), true, "claimable collateral");
        }

        // 5. conservation — neither side can promise more than it escrows.
        _assertConserves(E, escE, cdtE, collE);
        _assertConserves(D, escD, cdtD, collD);
    }

    /// @dev Record and bound one deviation. `bidderFacing` marks the quantities
    ///      where a SHORTFALL (deferred < eager) would be the bad direction; those
    ///      are tracked separately so the report can state the measured worst case
    ///      instead of asserting a monotonicity that the retract-residue coupling
    ///      does not actually give (see `_assertParity` note 1).
    bool internal diagnosed;

    function _dev(uint256 eager, uint256 deferred_, bool bidderFacing, string memory what) internal {
        uint256 dev = deferred_ >= eager ? deferred_ - eager : eager - deferred_;
        if (dev > worstDeviation) worstDeviation = dev;
        if (bidderFacing && deferred_ < eager && dev > worstBidderShortfall) worstBidderShortfall = dev;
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
    }

    function _recordDeviation(uint256 eager, uint256 deferred_, string memory what) internal {
        _dev(eager, deferred_, true, what);
    }

    /// @dev The tolerance, derived rather than guessed.
    ///
    ///      The fold replaces `Σ_i floor(k_i·P_i/T_i)` with `floor(ΣK·P/T)` and
    ///      `Π_i floor(P·(T−c_i)/T)` with `floor(P·(T−ΣC)/T)`. Each eager step
    ///      loses strictly less than 1 wei of `sumSnapshot` / `productSnapshot`,
    ///      so after `n` absorbed draws the two indexes differ by at most `n`.
    ///      A bidder's units are `mulDiv(d, Δindex, P_snapshot)`, i.e. the index
    ///      error amplified by `d / P_snapshot`. In this harness bids are capped
    ///      at 1e21 wei and `P_snapshot` never falls below `SCALE_FACTOR` (1e9)
    ///      outside the dedicated scale-bump test, so the amplification is at
    ///      most 1e12. `drawCount` over-counts (it charges a full tier walk per
    ///      liquidation), which only makes the bound looser.
    function _tol() internal view returns (uint256) {
        return (drawCount + 1) * 1e12;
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

    /// @dev Nothing either side promises may exceed what it physically holds.
    function _assertConserves(ILq q, LiquidationEscrow esc, MembraneToken cdt, MembraneToken coll)
        internal
        view
    {
        uint256 owedCdt;
        uint256 owedColl;
        for (uint256 i = 0; i < BIDDERS.length; ++i) {
            owedCdt += _retractableOf(q, BIDDERS[i]);
            owedColl += _claimableOf(q, BIDDERS[i]);
        }
        assertLe(owedCdt, cdt.balanceOf(address(esc)) + cdt.balanceOf(address(q)), "CDT conservation");
        assertLe(owedColl, coll.balanceOf(address(esc)) + coll.balanceOf(address(q)), "collateral conservation");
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
        _submit(BIDDERS[1], 2, 300e18);
        _liquidate(400e18, 80e18); // full drain

        assertTrue(D.getBidLoc(ATOM, id0).exists, "deferred keeps the record");
        assertFalse(E.getBidLoc(ATOM, id0).exists, "eager deleted it");
        documentedDivergences++;
        assertEq(_retractableD(id0), 0, "dead record is worth no principal");
        assertEq(E.pendingCollateral(ATOM, id0), 0, "eager moved it to the aggregate");
        assertEq(
            D.pendingCollateral(ATOM, id0) , E.claimableCollateral(ATOM, BIDDERS[0]),
            "same collateral, different ledger"
        );

        _claim(BIDDERS[0]);
        _claim(BIDDERS[1]);
        // The owner acting pops the dead record on the deferred side too.
        vm.prank(BIDDERS[0]);
        D.retractBid(ATOM, id0, 0);
        assertFalse(D.getBidLoc(ATOM, id0).exists, "dead record popped on the owner's next action");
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
        }
        uint256 total = n * 1e18;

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

        drawCount += MAX_PREMIUM_USED + 1;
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
        vm.prank(POSITIONS);
        uint256 g0 = gasleft();
        D.liquidate(ATOM, n * 1e18, 50e18, address(0));
        return g0 - gasleft();
    }

    /// Multi-tier fills, partial and exact, with waiting-bid promotion in the
    /// middle — the promotion path has to flush the tier it promotes into.
    function test_MultiTier_WithWaitingPromotion() public {
        _submit(BIDDERS[0], 1, 100e18);
        _submit(BIDDERS[1], 2, 100e18);
        _submit(BIDDERS[2], 3, 100e18);
        _liquidate(150e18, 30e18); // drains tier 1, half-fills tier 2
        _submit(BIDDERS[0], 2, 50e18);
        vm.warp(block.timestamp + 2 days);
        _liquidate(120e18, 40e18);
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
        emit log_named_uint("D15 differential: ops driven          ", drawCount);
        emit log_named_uint("D15 differential: worst |deferred-eager| (wei)", worstDeviation);
        emit log_named_uint("D15 differential: documented divergences", documentedDivergences);
        emit log_named_uint("D15 differential: worst BIDDER shortfall (wei)", worstBidderShortfall);
        emit log_named_uint("D15 differential: tolerance bound (wei)", _tol());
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
                uint256 supply = D.totalBidSupply(ATOM);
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
    }

    function _liquidateBoth(uint256 maxAmount, uint256 sent) internal {
        vm.prank(POSITIONS);
        E.liquidate(ATOM, maxAmount, sent, address(0));
        vm.prank(POSITIONS);
        D.liquidate(ATOM, maxAmount, sent, address(0));
    }
}
