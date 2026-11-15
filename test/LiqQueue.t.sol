// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

/// @dev PROPOSAL D15 FIXUP2 — detector for `forge test --isolate`.
///      The whole point of the threshold-reset measurement is the price of the
///      SECOND SSTORE to a slot. Inside one transaction that second write is a
///      DIRTY-slot write (100 gas) whatever its value, so a gas comparison run
///      without `--isolate` is vacuous: both sides come out equal even when the
///      contract is wrong. `poke` twice from two external calls and look at the
///      price of the second one — 100 means one transaction, ~2,900 means each
///      call got its own.
contract SstoreProbe {
    uint256 internal x = 1;

    function poke(uint256 v) external {
        x = v;
    }
}

contract LiqQueueTest is Test {
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    MembraneToken internal cdt;
    MembraneToken internal coll;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant POSITIONS = address(0xCAFE);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant CAROL = address(0x3333);

    bytes32 internal constant ATOM = bytes32("uatom");
    bytes32 internal constant OSMO = bytes32("uosmo");

    function setUp() public {
        vm.warp(1_700_000_000);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        coll = new MembraneToken("ATOM", "ATOM", OWNER);

        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: POSITIONS,
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)), // overwritten in ctor
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), cfg, address(esc));
        esc.setQueue(address(q));
        // Phase O Stream 3.A — fold setPositionsContract into `initialize`.
        vm.prank(OWNER);
        q.initialize(POSITIONS);

        // Grant roles to the queue.
        bytes32 minter = cdt.MINTER_ROLE();
        bytes32 burner = cdt.BURNER_ROLE();
        vm.startPrank(OWNER);
        cdt.grantRole(minter, OWNER);
        cdt.grantRole(burner, address(q));
        // N4: the escrow performs the liquidate burn now.
        cdt.grantRole(burner, address(esc));
        coll.grantRole(coll.MINTER_ROLE(), OWNER);
        vm.stopPrank();

        // Mint CDT for bidders.
        vm.prank(OWNER);
        cdt.mint(ALICE, 1e30);
        vm.prank(OWNER);
        cdt.mint(BOB, 1e30);
        vm.prank(OWNER);
        cdt.mint(CAROL, 1e30);

        // Approve CDT for queue spend.
        vm.prank(ALICE);
        cdt.approve(address(esc), type(uint256).max);
        vm.prank(BOB);
        cdt.approve(address(esc), type(uint256).max);
        vm.prank(CAROL);
        cdt.approve(address(esc), type(uint256).max);

        // [SETUP: M1-LE-1 remediation — `liquidate` no longer pulls; the
        //         positions contract (caller) MUST pre-send `sentAmount` of
        //         collateral to the queue before calling. To simulate this
        //         in unit tests cheaply, we pre-fund the queue itself with a
        //         large bank of each collateral asset. Tests that call
        //         `liquidate(...)` with a `sentAmount` value need only ensure
        //         that this pre-funded balance covers it. Tests that exercise
        //         specific pre-send accounting use `_preSend(asset, amount)`.]
        vm.prank(OWNER);
        coll.mint(address(q), 1e30);
        // POSITIONS still gets a minted balance + approval for tests that
        // explicitly transfer pre-`liquidate` (the canonical production flow).
        vm.prank(OWNER);
        coll.mint(POSITIONS, 1e30);
        vm.prank(POSITIONS);
        coll.approve(address(q), type(uint256).max);
        // [/SETUP]
    }

    function _addQueue() internal {
        vm.prank(OWNER);
        q.addQueue(ATOM, 5, 5_000_000, IERC20(address(coll)));
    }

    // -----------------------------------------------------------------
    // R1 — per-asset tier-occupancy bitmap (PORT-ONLY gas index).
    //
    // The masks are a pure INDEX over a tier's REAL escrowed state:
    //   active  bit p set <=> bids.length > 0 || totalBidAmount > 0
    //   waiting bit p set <=> waitingBids.length > 0
    // The active side is an OR because a floored `_accrueBid` can strand DUST
    // in `totalBidAmount` after the last bid is popped (see
    // `test_TierMask_DustAfterLastRetract_KeepsBitAndSupply`). These tests pin
    // the index to that real state at every write site, and pin the three
    // mask-gated walks to the behaviour they had before the index existed.
    // -----------------------------------------------------------------

    /// @dev A whole `getSlot` read in one memory value. `getSlot` returns
    ///      seven words; unpacking two of them into locals in the same
    ///      function blows the via_ir stack, so tests that need a
    ///      before/after comparison snapshot through this helper.
    struct SlotSnap {
        uint256 total;
        uint256 prod;
        uint256 sum;
        uint256 epoch;
        uint256 scale;
        uint256 nb;
        uint256 nw;
    }

    function _slotSnap(bytes32 asset, uint256 p) internal view returns (SlotSnap memory sn) {
        (sn.total, sn.prod, sn.sum, sn.epoch, sn.scale, sn.nb, sn.nw) = q.getSlot(asset, p);
    }

    /// @dev The mask's ACTIVE predicate, evaluated from public views.
    ///      PROPOSAL D15: the bid-count half is `liveBidCount`, not `getSlot`'s
    ///      6th return. Those were the same number before D15; afterwards
    ///      `getSlot` reports the RAW array length, which also counts the dead
    ///      old-epoch records a deferred drain leaves in place, while the mask
    ///      (like `_consumeSlotLegs`) is stated on the tier's LIVE set. Using the
    ///      raw length here would assert that a drained tier is still occupied.
    function _expectActiveBit(bytes32 asset, uint256 p) internal view returns (uint256) {
        (uint256 total,,,,,,) = q.getSlot(asset, p);
        return (q.liveBidCount(asset, p) > 0 || total > 0) ? 1 : 0;
    }

    function _u1(uint256 a) internal pure returns (uint256[] memory out) {
        out = new uint256[](1);
        out[0] = a;
    }

    function _u2(uint256 a, uint256 b) internal pure returns (uint256[] memory out) {
        out = new uint256[](2);
        out[0] = a;
        out[1] = b;
    }

    function _u3(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory out) {
        out = new uint256[](3);
        out[0] = a;
        out[1] = b;
        out[2] = c;
    }

    function test_TierMask_SetOnSubmit_ClearOnFullRetract() public {
        _addQueue();
        (uint256 a, uint256 w) = q.tierMasks(ATOM);
        assertEq(a, 0, "virgin queue has no active bits");
        assertEq(w, 0, "virgin queue has no waiting bits");

        vm.prank(ALICE);
        uint256 id1 = q.submitBid(ATOM, 3, 100_000, address(0));
        (a, w) = q.tierMasks(ATOM);
        assertEq(a, uint256(1) << 3, "submit sets the tier bit");
        assertEq(w, 0, "active submit sets no waiting bit");

        // A second bid in the SAME tier must not disturb the mask.
        vm.prank(BOB);
        uint256 id2 = q.submitBid(ATOM, 3, 100_000, address(0));
        (a,) = q.tierMasks(ATOM);
        assertEq(a, uint256(1) << 3, "repeat submit is idempotent on the mask");

        // Retracting one of two leaves the tier occupied.
        vm.prank(BOB);
        q.retractBid(ATOM, id2, 0);
        (a,) = q.tierMasks(ATOM);
        assertEq(a, uint256(1) << 3, "bit survives while a bid remains");
        assertEq(q.escrowedBidSupply(ATOM), 100_000);

        // Retracting the LAST bid clears it.
        vm.prank(ALICE);
        q.retractBid(ATOM, id1, 0);
        (a, w) = q.tierMasks(ATOM);
        assertEq(a, 0, "full retract of the last bid clears the bit");
        assertEq(w, 0);
        (,,,,, uint256 nb,) = q.getSlot(ATOM, 3);
        assertEq(nb, 0);
        assertEq(q.escrowedBidSupply(ATOM), 0);
    }

    function test_TierMask_WaitingPromotionMovesBit() public {
        _addQueue();
        // A bid too large for the active side of an EMPTY tier lands in
        // `waitingBids[]` with `bids[]` still empty, so the two masks are
        // cleanly separated: waiting bit set, active bit clear.
        vm.prank(ALICE);
        q.submitBid(ATOM, 4, 6_000_000, address(0));
        (uint256 a, uint256 w) = q.tierMasks(ATOM);
        assertEq(a, 0, "waiting-only tier sets no active bit");
        assertEq(w, uint256(1) << 4, "waiting bit set");
        (,,,,, uint256 nb, uint256 nw) = q.getSlot(ATOM, 4);
        assertEq(nb, 0);
        assertEq(nw, 1);
        // The waiting principal is NOT escrowed supply until promotion.
        assertEq(q.escrowedBidSupply(ATOM), 0);

        // Elapse the waiting period; STEP 3 of `liquidate` promotes it.
        skip(2 days);
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 1_000, 1e18, address(0));

        (a, w) = q.tierMasks(ATOM);
        assertEq(w, 0, "promotion clears the waiting bit");
        assertEq(a, uint256(1) << 4, "promotion sets the active bit");
        (,,,,, nb, nw) = q.getSlot(ATOM, 4);
        assertEq(nb, 1, "bid is now active");
        assertEq(nw, 0, "waiting list is empty");
        assertEq(q.escrowedBidSupply(ATOM), 6_000_000 - 1_000);
    }

    function test_TierMask_DrainClears_PartialDrawKeeps() public {
        _addQueue();
        vm.prank(ALICE);
        q.submitBid(ATOM, 1, 100_000, address(0));
        (uint256 a,) = q.tierMasks(ATOM);
        assertEq(a, uint256(1) << 1);

        // Partial draw — `_partialDraw` never touches `bids[]`.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 40_000, 1e18, address(0));
        (a,) = q.tierMasks(ATOM);
        assertEq(a, uint256(1) << 1, "partial draw keeps the tier bit");
        (uint256 total,,,,, uint256 nb,) = q.getSlot(ATOM, 1);
        assertEq(total, 60_000);
        assertEq(nb, 1);
        assertEq(q.escrowedBidSupply(ATOM), 60_000);

        // Full drain. PROPOSAL D15: no bid walk, so the record stays in the
        // array as a DEAD old-epoch entry — but it is no longer a LIVE member,
        // and the mask (like `_consumeSlotLegs`) is stated on `liveBids`, so the
        // bit clears exactly as it did when the eager drain popped the array.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 60_000, 1e18, address(0));
        (a,) = q.tierMasks(ATOM);
        assertEq(a, 0, "drain clears the tier bit");
        (total,,,,, nb,) = q.getSlot(ATOM, 1);
        assertEq(total, 0);
        assertEq(nb, 1, "D15: the RAW array still holds the dead record");
        assertEq(q.liveBidCount(ATOM, 1), 0, "D15: but it is not a live member");
        assertEq(q.escrowedBidSupply(ATOM), 0);
    }

    function test_TierMask_ShrinkMaxPremium_ExcludesButKeepsBit() public {
        _addQueue(); // maxPremium = 5
        vm.prank(ALICE);
        q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(BOB);
        q.submitBid(ATOM, 5, 200_000, address(0));
        (uint256 a,) = q.tierMasks(ATOM);
        assertEq(a, (uint256(1) << 1) | (uint256(1) << 5));
        assertEq(q.escrowedBidSupply(ATOM), 300_000);

        // Shrink the live premium range below tier 5. `updateQueue` does not
        // touch the slot arrays, so the bit MUST survive — it is the range
        // mask, not the bitmap, that excludes the tier (identical to the old
        // `p <= q.maxPremium` loop bound).
        vm.prank(OWNER);
        q.updateQueue(ATOM, true, 3, false, 0);
        (a,) = q.tierMasks(ATOM);
        assertEq(a, (uint256(1) << 1) | (uint256(1) << 5), "shrink keeps the out-of-range bit");
        assertEq(q.escrowedBidSupply(ATOM), 100_000, "supply excludes the out-of-range tier");

        // A liquidation large enough to eat everything leaves tier 5 alone.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 1_000_000, 1e18, address(0));
        (uint256 t5,,,,, uint256 nb5,) = q.getSlot(ATOM, 5);
        assertEq(t5, 200_000, "out-of-range tier untouched by the walk");
        assertEq(nb5, 1);
        (uint256 t1,,,,, uint256 nb1,) = q.getSlot(ATOM, 1);
        assertEq(t1, 0, "in-range tier fully drained");
        // PROPOSAL D15: the dead record survives in the RAW array, but it is not
        // a live member, so the bit clears exactly as before.
        assertEq(nb1, 1, "D15: raw array keeps the dead record");
        assertEq(q.liveBidCount(ATOM, 1), 0, "D15: no live members left");
        (a,) = q.tierMasks(ATOM);
        assertEq(a, uint256(1) << 5, "tier 1 bit cleared, tier 5 bit intact");

        // Grow the range back: the tier re-enters supply and is consumed.
        vm.prank(OWNER);
        q.updateQueue(ATOM, true, 5, false, 0);
        assertEq(q.escrowedBidSupply(ATOM), 200_000, "regrown range re-admits the tier");
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 1_000_000, 1e18, address(0));
        (t5,,,,, nb5,) = q.getSlot(ATOM, 5);
        assertEq(t5, 0, "tier 5 consumed once back in range");
        assertEq(nb5, 1, "D15: raw array keeps the dead record");
        assertEq(q.liveBidCount(ATOM, 5), 0, "D15: no live members left");
        (a,) = q.tierMasks(ATOM);
        assertEq(a, 0);
    }

    /// @dev R1 DIFFERENTIAL: for a spread of tier layouts, the mask-gated
    ///      STEP 3 / STEP 4 walks must land byte-identically on a naive
    ///      ascending-fill reference computed in the test from `getSlot`
    ///      BEFORE the call, and `totalBidSupply` must equal the naive tier
    ///      sum both before and after.
    function test_TierMask_WalkEquivalence() public {
        _walkCase(bytes32("wq1"), _u1(1), 1_500_000);
        _walkCase(bytes32("wq2"), _u3(1, 2, 3), 2_500_000);
        _walkCase(bytes32("wq3"), _u1(30), 500_000);
        _walkCase(bytes32("wq4"), _u3(0, 7, 30), 3_000_000);
        // R1 review follow-up: a tier at the MAX_PREMIUM edge (bit 50 must be
        // inside `_rangeMask(50)`), and retract-churned tiers whose
        // `totalBidAmount` has drifted off Σ live principals by floor residue.
        // wq5: budget exceeds supply, so tier 50 is actually CONSUMED —
        // proves bit 50 is inside `_rangeMask(50)` on the walk, not just in
        // the supply sum (which wq7 below covers, leaving tier 50 unfilled).
        _walkCase(bytes32("wq5"), 50, _u2(1, 50), 10_000_000, false);
        _walkCase(bytes32("wq6"), 40, _u3(0, 7, 30), 3_000_000, true);
        _walkCase(bytes32("wq7"), 50, _u2(5, 50), 5_000_000, true);
    }

    function _walkCase(bytes32 asset, uint256[] memory activeTiers, uint256 maxAmount) internal {
        _walkCase(asset, 40, activeTiers, maxAmount, false);
    }

    /// @dev One differential case. `bidThreshold` is pinned at the 1_000_000
    ///      floor so a SECOND 1_000_000 bid in the same tier is forced onto
    ///      the waiting list (`total + amount >= threshold + minimumBid`).
    /// @param withRetracts seed tier `RETRACT_TIER` with TWO active bids,
    ///        take a tiny partial draw against them, then retract one FULLY
    ///        and one PARTIALLY. Both retract paths debit `totalBidAmount` by
    ///        a FLOORED live principal, so the tier enters the measured walk
    ///        with `totalBidAmount` drifted off Σ `b.amount` — the state the
    ///        adversarial review used to refute the old mask invariant.
    function _walkCase(
        bytes32 asset,
        uint256 maxPremium_,
        uint256[] memory activeTiers,
        uint256 maxAmount,
        bool withRetracts
    ) internal {
        uint256[] memory waitingTiers = _u2(2, 9);
        uint256 retractTier = 4; // disjoint from every tier used by the cases

        vm.prank(OWNER);
        q.addQueue(asset, maxPremium_, 1_000_000, IERC20(address(coll)));

        if (withRetracts) {
            // Seeded FIRST and drawn against while it is the only occupied
            // tier, so the 7-wei draw definitely lands here.
            vm.prank(ALICE);
            uint256 rA = q.submitBid(asset, retractTier, 400_000, address(0));
            vm.prank(BOB);
            uint256 rB = q.submitBid(asset, retractTier, 400_000, address(0));
            vm.prank(POSITIONS);
            q.liquidate(asset, 7, 1e18, address(0));
            vm.prank(ALICE);
            q.retractBid(asset, rA, 0); // FULL
            vm.prank(BOB);
            q.retractBid(asset, rB, 100_000); // PARTIAL
            (, , , , , uint256 nbR, ) = q.getSlot(asset, retractTier);
            assertEq(nbR, 1, "retract tier keeps the partially-retracted bid");
        }

        for (uint256 i = 0; i < activeTiers.length; ++i) {
            vm.prank(ALICE);
            q.submitBid(asset, activeTiers[i], 1_000_000, address(0));
        }
        for (uint256 i = 0; i < waitingTiers.length; ++i) {
            uint256 t = waitingTiers[i];
            (,,,,, uint256 nbSeed,) = q.getSlot(asset, t);
            if (nbSeed == 0) {
                vm.prank(BOB);
                q.submitBid(asset, t, 1_000_000, address(0));
            }
            vm.prank(CAROL);
            q.submitBid(asset, t, 1_000_000, address(0));
            (,,,,,, uint256 nwSeed) = q.getSlot(asset, t);
            assertGt(nwSeed, 0, "waiting tier must actually hold a waiting bid");
        }

        uint256 maxP = q.getQueue(asset).maxPremium;

        // Reference pre-state. The `skip` below elapses EVERY `waitEnd`, so
        // STEP 3 promotes every waiting bid and the post-promotion tier total
        // is `activeTotal + sum(waiting principals)`.
        uint256[] memory pre = new uint256[](maxP + 1);
        // `_consumeSlotLegs` zeroes a tier's `slotTotal` when `bids.length ==
        // 0`, so a DUST-ONLY tier (empty array, non-zero `totalBidAmount`) is
        // visited and consumes nothing. Model that explicitly.
        bool[] memory consumable = new bool[](maxP + 1);
        uint256 naiveBefore;
        for (uint256 p = 0; p <= maxP; ++p) {
            (uint256 total,,,,, uint256 nb, uint256 nw) = q.getSlot(asset, p);
            naiveBefore += total;
            uint256 waitingSum;
            for (uint256 i = 0; i < nw; ++i) {
                waitingSum += q.getWaitingBid(asset, p, i).amount;
            }
            pre[p] = total + waitingSum;
            // After STEP 3 promotes every waiting bid, `bids` is non-empty iff
            // it already was or the tier had a waiting bid.
            consumable[p] = nb > 0 || nw > 0;
        }
        assertEq(q.totalBidSupply(asset), naiveBefore, "totalBidSupply != naive tier sum BEFORE");

        skip(2 days);

        // Naive ascending fill over the post-promotion totals.
        uint256 supply;
        for (uint256 p = 0; p <= maxP; ++p) {
            if (consumable[p]) supply += pre[p];
        }
        uint256 budget = maxAmount < supply ? maxAmount : supply;
        uint256[] memory expected = new uint256[](maxP + 1);
        for (uint256 p = 0; p <= maxP; ++p) {
            if (!consumable[p]) {
                expected[p] = pre[p];
                continue;
            }
            uint256 consume = budget < pre[p] ? budget : pre[p];
            expected[p] = pre[p] - consume;
            budget -= consume;
        }

        vm.prank(POSITIONS);
        q.liquidate(asset, maxAmount, 1e18, address(0));

        uint256 naiveAfter;
        (uint256 activeMask,) = q.tierMasks(asset);
        for (uint256 p = 0; p <= maxP; ++p) {
            (uint256 total,,,,, uint256 nb,) = q.getSlot(asset, p);
            assertEq(total, expected[p], "tier total != naive ascending-fill reference");
            naiveAfter += total;
            // And the index still agrees with the state it indexes (OR form).
            // PROPOSAL D15: the bid half of the OR is the LIVE count (see
            // `_expectActiveBit`); `nb` is the raw array length and may exceed it.
            assertGe(nb, q.liveBidCount(asset, p), "raw array length covers the live set");
            assertEq(
                (activeMask >> p) & 1,
                (q.liveBidCount(asset, p) > 0 || total > 0) ? 1 : 0,
                "tier bit != OR predicate AFTER"
            );
        }
        assertEq(q.totalBidSupply(asset), naiveAfter, "totalBidSupply != naive tier sum AFTER");
    }

    /// @dev R1 REGRESSION (adversarial-review counterexample). `_accrueBid` /
    ///      `_calculateRemainingBid` materialise a bid's live principal with a
    ///      FLOORING `mulDiv`, and `retractBid` debits only that floored amount
    ///      from `s.totalBidAmount` (LiqQueue.sol:1343) BEFORE `_removeBid`
    ///      pops the bid (:1348). So after a partial draw, a full retract of
    ///      the LAST bid in a tier leaves `bids.length == 0` with
    ///      `totalBidAmount > 0` — DUST. That dust is pre-existing behaviour:
    ///      the naive supply sum counts it and the next bid into the tier
    ///      inherits it. The tier bit must therefore stay SET (it is the OR
    ///      `bids.length > 0 || totalBidAmount > 0`), or the masked
    ///      `_totalBidSupply` would silently under-report by the dust and the
    ///      STEP-4 skip would stop being byte-exact.
    function test_TierMask_DustAfterLastRetract_KeepsBitAndSupply() public {
        _addQueue(); // maxPremium 5, bidThreshold 5_000_000, minimumBid 1_000

        vm.prank(ALICE);
        uint256 idA = q.submitBid(ATOM, 1, 1_000_000, address(0));
        vm.prank(BOB);
        uint256 idB = q.submitBid(ATOM, 1, 1_000_000, address(0));
        (uint256 total,,,,, uint256 nb,) = q.getSlot(ATOM, 1);
        assertEq(total, 2_000_000, "both bids active");
        assertEq(nb, 2);

        // A 3-wei partial draw. `_partialDraw` is O(1): it bumps the slot
        // product and debits `totalBidAmount`, leaving both `b.amount`
        // snapshots stale at 1_000_000.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 3, 1e18, address(0));
        (total,,,,, nb,) = q.getSlot(ATOM, 1);
        assertEq(total, 1_999_997, "partial draw debited 3");
        assertEq(nb, 2, "partial draw pops nothing");

        // Each full retract debits floor(1_000_000 * 1_999_997 / 2_000_000)
        // = 999_998, i.e. ONE WEI LESS than the bid's pro-rata share.
        vm.prank(ALICE);
        q.retractBid(ATOM, idA, 0);
        (total,,,,, nb,) = q.getSlot(ATOM, 1);
        assertEq(nb, 1, "one bid left");
        assertEq(total, 999_999, "first retract under-debits by 1 wei");

        vm.prank(BOB);
        q.retractBid(ATOM, idB, 0);
        (total,,,,, nb,) = q.getSlot(ATOM, 1);

        // THE COUNTEREXAMPLE: empty bid array, non-zero total.
        assertEq(nb, 0, "tier 1 bid array is empty");
        uint256 dust = total;
        assertGt(dust, 0, "dust survived the last retract");
        assertEq(dust, 1, "dust is exactly the 2x1-wei floor residue");

        // The bit MUST stay set under the OR definition.
        (uint256 a,) = q.tierMasks(ATOM);
        assertEq((a >> 1) & 1, 1, "dust-only tier keeps its active bit");

        // ...which is exactly what makes the masked supply views equal the
        // naive sum over EVERY tier.
        uint256 naive;
        for (uint256 p = 0; p <= 5; ++p) {
            (uint256 t,,,,,,) = q.getSlot(ATOM, p);
            naive += t;
        }
        assertEq(naive, dust, "the dust is the whole naive sum");
        assertEq(q.escrowedBidSupply(ATOM), naive, "escrowedBidSupply != naive tier sum");
        assertEq(q.totalBidSupply(ATOM), naive, "totalBidSupply != naive tier sum");

        // A liquidate against the dust-only queue is a no-op on the tier:
        // `_consumeSlotLegs` zeroes `slotTotal` when `bids.length == 0`, so
        // the visited tier consumes nothing — byte-identical to pre-R1.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 1_000, 1e18, address(0));
        (total,,,,, nb,) = q.getSlot(ATOM, 1);
        assertEq(total, dust, "dust-only tier consumes nothing");
        assertEq(nb, 0);
        (a,) = q.tierMasks(ATOM);
        assertEq((a >> 1) & 1, 1, "bit still set after the no-op liquidate");

        // PRE-EXISTING INHERITANCE: the next bid into the tier absorbs the
        // dust into the slot total. R1 must not change that.
        vm.prank(CAROL);
        q.submitBid(ATOM, 1, 500_000, address(0));
        (total,,,,, nb,) = q.getSlot(ATOM, 1);
        assertEq(total, 500_000 + dust, "new bid inherits the stranded dust");
        assertEq(nb, 1);
        assertEq(q.escrowedBidSupply(ATOM), 500_000 + dust);

        // And the tier consumes normally again.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 200_000, 1e18, address(0));
        (total,,,,, nb,) = q.getSlot(ATOM, 1);
        assertEq(total, 500_000 + dust - 200_000, "normal consumption resumes");
        assertEq(nb, 1);
        (uint256 aEnd,) = q.tierMasks(ATOM);
        assertEq((aEnd >> 1) & 1, _expectActiveBit(ATOM, 1), "mask bit tracks the refilled tier");
        assertEq((aEnd >> 1) & 1, 1);
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    function test_Constructor_RejectsZeroBidAsset() public {
        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: POSITIONS,
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        LiquidationEscrow escZ = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        vm.expectRevert(LiqQueue.ZeroAmount.selector);
        new LiqQueue(OWNER, GOV, IERC20(address(0)), cfg, address(escZ));
    }

    // -----------------------------------------------------------------
    // initialize (Phase O Stream 3.A)
    // -----------------------------------------------------------------

    function test_Initialize_HappyPath() public {
        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        LiquidationEscrow esc2 = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue q2 = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), cfg, address(esc2));
        esc2.setQueue(address(q2));
        vm.prank(OWNER);
        q2.initialize(POSITIONS);
        (address p,,,,, ) = q2.config();
        assertEq(p, POSITIONS);
    }

    function test_Initialize_RevertsForNonOwner() public {
        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        LiquidationEscrow esc3 = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue q2 = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), cfg, address(esc3));
        esc3.setQueue(address(q2));
        vm.prank(ALICE);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        q2.initialize(ALICE);
    }

    function test_Initialize_RevertsSecondCall() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        q.initialize(POSITIONS);
    }

    // -----------------------------------------------------------------
    // updateConfig — DELETED in Phase O Stream 3.D (the monolithic
    // owner-set was removed; field-level updates remain via the
    // timelocked `_applyConfigChange` path). Test surface migrated to
    // `test_ApplyConfigChange_AllFields` below, which exercises every
    // settable field through the canonical governance path.

    // -----------------------------------------------------------------
    // _applyConfigChange (executed via timelock path)
    // -----------------------------------------------------------------

    function test_ApplyConfigChange_AllFields() public {
        bytes32[] memory fields = new bytes32[](5);
        fields[0] = bytes32("liqqueue.waiting_period");
        fields[1] = bytes32("liqqueue.minimum_bid");
        fields[2] = bytes32("liqqueue.maximum_waiting_bids");
        fields[3] = bytes32("liqqueue.positions_contract");
        fields[4] = bytes32("liqqueue.osmosis_proxy");

        bytes[] memory values = new bytes[](5);
        values[0] = abi.encode(uint64(2 hours));
        values[1] = abi.encode(uint256(2_222));
        values[2] = abi.encode(uint256(11));
        values[3] = abi.encode(address(0xBADBAD));
        values[4] = abi.encode(address(0xBEEFBE));

        for (uint256 i = 0; i < fields.length; ++i) {
            vm.prank(OWNER);
            q.requestConfigChange(fields[i], values[i]);
            // `skip(...)` from forge-std re-reads block.timestamp each call,
            // which prevents via_ir from hoisting the warp target across
            // loop iterations.
            skip(14 days + 1);
            q.executeConfigChange(fields[i]);
        }

        (address p, address proxy, uint64 wp,, uint256 mb, uint256 mw) = q.config();
        assertEq(wp, uint64(2 hours));
        assertEq(mb, 2_222);
        assertEq(mw, 11);
        assertEq(p, address(0xBADBAD));
        assertEq(proxy, address(0xBEEFBE));
    }

    /// @notice REGRESSION (H7): a zero minimum bid is the lever that lets
    ///         dust-bid spam approach the per-slot bid count cheaply (each active
    ///         bid is ≥ minimumBid, so the count is bounded by
    ///         bidThreshold/minimumBid — unbounded when minimumBid can be 0).
    ///         The constructor and the timelocked config path both reject it.
    function test_constructor_H7_RejectsZeroMinimumBid() public {
        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: POSITIONS,
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 0,
            maximumWaitingBids: 4
        });
        LiquidationEscrow escY = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        vm.expectRevert(LiqQueue.ZeroAmount.selector);
        new LiqQueue(OWNER, GOV, IERC20(address(cdt)), cfg, address(escY));
    }

    function test_config_H7_RejectsZeroMinimumBid() public {
        vm.prank(OWNER);
        q.requestConfigChange(bytes32("liqqueue.minimum_bid"), abi.encode(uint256(0)));
        skip(14 days + 1);
        vm.expectRevert(LiqQueue.ZeroAmount.selector);
        q.executeConfigChange(bytes32("liqqueue.minimum_bid"));
    }

    function test_ApplyConfigChange_UnknownField() public {
        vm.prank(OWNER);
        q.requestConfigChange(bytes32("liqqueue.unknown"), abi.encode(uint256(1)));
        vm.warp(block.timestamp + 14 days + 1);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.UnknownConfigField.selector, bytes32("liqqueue.unknown")));
        q.executeConfigChange(bytes32("liqqueue.unknown"));
    }

    // -----------------------------------------------------------------
    // addQueue
    // -----------------------------------------------------------------

    function test_AddQueue_AsOwner() public {
        vm.prank(OWNER);
        q.addQueue(ATOM, 5, 5_000_000, IERC20(address(coll)));
        LiqQueue.Queue memory got = q.getQueue(ATOM);
        assertEq(got.maxPremium, 5);
        assertEq(got.bidThreshold, 5_000_000);
        assertEq(got.currentBidId, 1);
        assertTrue(got.exists);
        assertEq(address(q.collateralToken(ATOM)), address(coll));
    }

    function test_AddQueue_AsPositions() public {
        vm.prank(POSITIONS);
        q.addQueue(ATOM, 3, 2_000_000, IERC20(address(coll)));
        LiqQueue.Queue memory got = q.getQueue(ATOM);
        assertTrue(got.exists);
    }

    function test_AddQueue_RevertsUnauthorized() public {
        vm.prank(ALICE);
        vm.expectRevert(LiqQueue.NotOwnerOrPositions.selector);
        q.addQueue(ATOM, 3, 2_000_000, IERC20(address(coll)));
    }

    function test_AddQueue_RevertsPremiumTooLow() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.PremiumOutOfRange.selector, 0, 1, 59));
        q.addQueue(ATOM, 0, 5_000_000, IERC20(address(coll)));
    }

    function test_AddQueue_RevertsPremiumTooHigh() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.PremiumOutOfRange.selector, 60, 1, 59));
        q.addQueue(ATOM, 60, 5_000_000, IERC20(address(coll)));
    }

    function test_AddQueue_RevertsThresholdTooLow() public {
        // PRANK GOTCHA (skill entry #6): hoist view reads outside vm.prank
        // since cross-contract view calls consume the prank.
        uint256 minTh = q.MIN_BID_THRESHOLD();
        uint256 maxTh = q.MAX_BID_THRESHOLD();
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(LiqQueue.ThresholdOutOfRange.selector, 999_999, minTh, maxTh)
        );
        q.addQueue(ATOM, 5, 999_999, IERC20(address(coll)));
    }

    function test_AddQueue_RevertsThresholdTooHigh() public {
        // Post Stream-5.1 scaling fix: MAX_BID_THRESHOLD = 1_000_000 CDT
        // (= 1e24 in 18-decimal units). Anything strictly above reverts.
        // PRANK GOTCHA (skill entry #6): hoist view reads outside vm.prank.
        uint256 minTh = q.MIN_BID_THRESHOLD();
        uint256 maxTh = q.MAX_BID_THRESHOLD();
        uint256 overMax = maxTh + 1;
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(LiqQueue.ThresholdOutOfRange.selector, overMax, minTh, maxTh)
        );
        q.addQueue(ATOM, 5, overMax, IERC20(address(coll)));
    }

    function test_AddQueue_RevertsOnDuplicate() public {
        _addQueue();
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.DuplicateQueue.selector, ATOM));
        q.addQueue(ATOM, 5, 5_000_000, IERC20(address(coll)));
    }

    function test_AddQueue_InitialisesAllSlots() public {
        _addQueue();
        for (uint256 p = 0; p <= 5; ++p) {
            (uint256 total, uint256 prod, uint256 sum, uint256 epoch, uint256 scale, uint256 nb, uint256 nw) =
                q.getSlot(ATOM, p);
            assertEq(total, 0);
            assertEq(prod, 1e18);
            assertEq(sum, 0);
            assertEq(epoch, 0);
            assertEq(scale, 0);
            assertEq(nb, 0);
            assertEq(nw, 0);
        }
    }

    // -----------------------------------------------------------------
    // updateQueue
    // -----------------------------------------------------------------

    function test_UpdateQueue_BothFields() public {
        _addQueue();
        vm.prank(OWNER);
        q.updateQueue(ATOM, true, 8, true, 7_000_000);
        LiqQueue.Queue memory got = q.getQueue(ATOM);
        assertEq(got.maxPremium, 8);
        assertEq(got.bidThreshold, 7_000_000);
        // The newly exposed slots got initialised.
        (, uint256 prod,,,,,) = q.getSlot(ATOM, 7);
        assertEq(prod, 1e18);
    }

    function test_UpdateQueue_NoChange() public {
        _addQueue();
        vm.prank(OWNER);
        q.updateQueue(ATOM, false, 0, false, 0);
        LiqQueue.Queue memory got = q.getQueue(ATOM);
        assertEq(got.maxPremium, 5);
        assertEq(got.bidThreshold, 5_000_000);
    }

    function test_UpdateQueue_RevertsForNonOwner() public {
        _addQueue();
        vm.prank(ALICE);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        q.updateQueue(ATOM, true, 8, false, 0);
    }

    function test_UpdateQueue_RevertsUnknown() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.UnknownQueue.selector, ATOM));
        q.updateQueue(ATOM, true, 8, false, 0);
    }

    function test_UpdateQueue_RevertsPremiumOutOfRange() public {
        _addQueue();
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.PremiumOutOfRange.selector, 0, 1, 59));
        q.updateQueue(ATOM, true, 0, false, 0);
    }

    function test_UpdateQueue_RevertsThresholdOutOfRange() public {
        _addQueue();
        // PRANK GOTCHA (skill entry #6): hoist view reads outside vm.prank.
        uint256 minTh = q.MIN_BID_THRESHOLD();
        uint256 maxTh = q.MAX_BID_THRESHOLD();
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(LiqQueue.ThresholdOutOfRange.selector, 50, minTh, maxTh)
        );
        q.updateQueue(ATOM, false, 0, true, 50);
    }

    function test_UpdateQueue_LowersMaxPremium() public {
        _addQueue();
        vm.prank(OWNER);
        q.updateQueue(ATOM, true, 3, false, 0);
        LiqQueue.Queue memory got = q.getQueue(ATOM);
        assertEq(got.maxPremium, 3);
    }

    /// @dev BUG-FIX INSTANCE REGRESSION (N1) — grow-after-shrink must not
    ///      clobber a LIVE tier.
    ///
    ///      `updateQueue`'s grow loop used to re-initialise EVERY tier in
    ///      `(oldMax, newMax]` unconditionally, on the assumption that a
    ///      newly-exposed tier is virgin. It is not virgin after a SHRINK:
    ///      `updateQueue` never touches the slot arrays, so a tier above a
    ///      shrunk window keeps its `bids[]`, its `totalBidAmount` AND its
    ///      drawn-down `productSnapshot`. Re-growing over it reset `P` to
    ///      1.0 while the bids kept their older `b.productSnapshot`, so
    ///      `_calculateRemainingBid` (`mulDiv(b.amount, s.P, b.P)`)
    ///      materialised MORE principal than the tier actually holds:
    ///      Σ live > `totalBidAmount`. That is
    ///      `invariant_total_bid_amount_matches_active_sum` broken, and it
    ///      lets a bidder retract more CDT than their tier escrows (here,
    ///      the last bid in the tier, it underflow-BRICKS the retract at
    ///      `s.totalBidAmount -= retracted`).
    function test_UpdateQueue_GrowAfterShrink_DoesNotClobberLiveTier() public {
        _addQueue(); // maxPremium = 5

        vm.prank(ALICE);
        uint256 bidId = q.submitBid(ATOM, 5, 1_000_000, address(0));

        // Draw tier 5 down by 3 CDT. `_partialDraw` is O(1): it moves the
        // slot's P/S and `totalBidAmount` and leaves `bids[]` alone.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 3, 1e18, address(0));

        SlotSnap memory before = _slotSnap(ATOM, 5);
        assertEq(before.total, 999_997, "partial draw debited the tier");
        assertLt(before.prod, 1e18, "partial draw moved productSnapshot below 1.0");
        assertEq(before.nb, 1, "the bid is still in the tier");
        (uint256 maskBefore,) = q.tierMasks(ATOM);
        uint256 supplyBefore = q.escrowedBidSupply(ATOM);
        assertLe(q.getActiveBidLive(ATOM, 5, 0), before.total, "pre-condition: live principal fits the tier");

        // SHRINK below tier 5, then GROW back over it.
        vm.startPrank(OWNER);
        q.updateQueue(ATOM, true, 3, false, 0);
        // Grow PAST the original window (5 -> 9) so BOTH arms of the guard run: tiers 4-5 are
        // live/initialised and must be left alone, tiers 6-9 are virgin and must be initialised.
        q.updateQueue(ATOM, true, 9, false, 0);
        for (uint256 vp = 6; vp <= 9; ++vp) {
            (, uint256 virginP,,,,,) = q.getSlot(ATOM, vp);
            assertEq(virginP, 1e18, "a genuinely virgin tier is initialised by the grow");
        }
        vm.stopPrank();

        // (a) the live tier's snapshots survive the regrow untouched.
        SlotSnap memory afterSnap = _slotSnap(ATOM, 5);
        assertEq(afterSnap.prod, before.prod, "grow must NOT re-init a live tier's productSnapshot");
        assertEq(afterSnap.sum, before.sum, "sumSnapshot untouched by the regrow");
        assertEq(afterSnap.epoch, before.epoch, "currentEpoch untouched by the regrow");
        assertEq(afterSnap.scale, before.scale, "currentScale untouched by the regrow");
        assertEq(afterSnap.total, before.total, "totalBidAmount untouched by the regrow");
        assertEq(afterSnap.nb, before.nb, "bids[] untouched by the regrow");

        // (b) Σ materialised live principals still fits the tier — this is
        //     exactly `invariant_total_bid_amount_matches_active_sum`.
        uint256 sumLive;
        for (uint256 i = 0; i < afterSnap.nb; ++i) {
            sumLive += q.getActiveBidLive(ATOM, 5, i);
        }
        assertGe(afterSnap.total, sumLive, "sum of live bid principals exceeds the tier's totalBidAmount");
        assertLe(afterSnap.total - sumLive, afterSnap.nb, "floor-residue gap bounded by the bid count");

        // (c) the occupancy index + supply views are unchanged by the
        //     shrink/grow round-trip.
        (uint256 maskAfter,) = q.tierMasks(ATOM);
        assertEq(maskAfter, maskBefore, "tier bit changed by the resize round-trip");
        assertEq(q.escrowedBidSupply(ATOM), supplyBefore, "escrowed supply changed by the resize round-trip");

        // And the bidder can still get out for exactly what the tier holds.
        // Under the defect this reverts with an arithmetic underflow
        // (`s.totalBidAmount -= retracted` => 999_997 - 1_000_000).
        vm.prank(ALICE);
        uint256 got = q.retractBid(ATOM, bidId, 0);
        assertEq(got, 999_997, "full retract returns the drawn-down principal, no more");
        SlotSnap memory unwound = _slotSnap(ATOM, 5);
        assertEq(unwound.total, 0, "tier fully unwound");
        assertEq(unwound.nb, 0, "bid popped");
    }

    /// @dev D13 x D15, TWO-SIDED (N10). The sibling test above covers the D13
    ///      guard (`contracts/LiqQueue.sol:1311`, `if (s.productSnapshot != 0)
    ///      continue;`) for a PARTIAL draw only. Under D15 the far more
    ///      dangerous shape is a FULLY DRAINED, UN-FOLDED tier, and nothing
    ///      covered it:
    ///
    ///        - `_recordDraw` zeroes `totalBidAmount` and `liveBids` EAGERLY on
    ///          a full drain (`:2504`), but the P/S indexes are NOT written —
    ///          they stay in `cumCdt`/`cumColl` as pending until the next
    ///          bidder action folds them (`_foldPending`, `:2374`).
    ///        - So between the liquidation and the next bidder tx the tier
    ///          reads as EMPTY (`liveBids == 0`) while its stored
    ///          `productSnapshot` is still the drawn-down value from the
    ///          previous fold, and `cumCdt > setCdt`.
    ///        - `updateQueue`'s grow loop tests `s.productSnapshot != 0` on
    ///          exactly that STORED value. Clobbering it to `1e18` there does
    ///          not just misreport a view: `_slotView` STEP 1 computes the
    ///          drained epoch's closing sum as
    ///          `S += mulDiv(pendColl, s.productSnapshot, pre)` and the fold
    ///          writes it to `epochScaleSum[(closing epoch, scale)]` — which is
    ///          THE number a cross-epoch bidder's claim is reconstructed from.
    ///          Inflating P from 7e17 to 1e18 inflates that sum by 10/7, so the
    ///          drained bidder claims ~2.857e18 of collateral out of an escrow
    ///          that only ever received 2e18.
    ///
    ///      Direction (N10): the attacker is a bidder who wants the drained
    ///      epoch's closing sum HIGHER than the collateral the tier actually
    ///      took in; the exact-amount claim assertion at the end is what pins
    ///      it, and the tier is only resizable by the owner (GOV).
    function test_UpdateQueue_RegrowSkipsFullyDrainedUnfoldedTier() public {
        _addQueue(); // maxPremium = 5

        vm.prank(ALICE);
        uint256 aliceId = q.submitBid(ATOM, 5, 1_000_000, address(0));

        // [1] PARTIAL draw, then FOLD it — this is what puts a DRAWN-DOWN value
        //     into the tier's stored `productSnapshot` (a virgin 1e18 would make
        //     the clobber a no-op and the test vacuous).
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 300_000, 1e18, address(0));
        uint256[] memory one = new uint256[](1);
        one[0] = aliceId;
        vm.prank(ALICE);
        uint256 claimedPartial = q.claimLiquidations(ATOM, one); // folds the tier
        assertEq(claimedPartial, 1e18, "partial draw's collateral paid in full");

        SlotSnap memory drawn = _slotSnap(ATOM, 5);
        assertLt(drawn.prod, 1e18, "vacuity guard: stored productSnapshot is drawn down, not virgin");
        assertEq(drawn.total, 700_000, "tier holds the drawn-down principal");
        uint256 epoch0 = drawn.epoch;

        // [2] FULL drain of the tier — and NOTHING folds it afterwards.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 700_000, 2e18, address(0));

        SlotSnap memory drained = _slotSnap(ATOM, 5);
        assertEq(drained.total, 0, "tier fully consumed");
        assertEq(q.liveBidCount(ATOM, 5), 0, "D15: _recordDraw retired the live set eagerly");
        assertEq(drained.nb, 1, "the dead old-epoch record is still in bids[]");

        // [3] The owner resize that used to clobber it: shrink below the tier,
        //     then grow back PAST the original window so BOTH arms of the guard
        //     run (tier 5 drained-but-not-virgin, tiers 6-9 genuinely virgin).
        vm.startPrank(OWNER);
        q.updateQueue(ATOM, true, 3, false, 0);
        q.updateQueue(ATOM, true, 9, false, 0);
        vm.stopPrank();
        for (uint256 vp = 6; vp <= 9; ++vp) {
            (, uint256 virginP,,,,,) = q.getSlot(ATOM, vp);
            assertEq(virginP, 1e18, "a genuinely virgin tier is still initialised by the grow");
        }

        // [4] The next bidder folds the tier. The epoch must advance by EXACTLY
        //     one — the single deferred full drain, no more and no less.
        vm.prank(BOB);
        uint256 bobId = q.submitBid(ATOM, 5, 400_000, address(0));
        SlotSnap memory folded = _slotSnap(ATOM, 5);
        assertEq(folded.epoch, epoch0 + 1, "exactly one epoch bump for the one deferred drain");

        // [5] THE PROPERTY. The original bidder is cross-epoch now; their claim
        //     is reconstructed from the closing sum the fold wrote. It must pay
        //     the full pre-drain collateral of that drain — 2e18 — and no more
        //     than the escrow ever received. With the D13 guard removed the
        //     clobbered product inflates that sum and this claim over-draws.
        vm.prank(ALICE);
        uint256 claimedDrain = q.claimLiquidations(ATOM, one);
        assertApproxEqAbs(claimedDrain, 2e18, 2, "drained bidder paid the full pre-drain collateral");
        assertLe(claimedDrain, 2e18, "and never more than the escrow received");

        // [6] The NEW bidder is untouched by any of it.
        assertEq(q.liveBidCount(ATOM, 5), 1, "only the new bid is live");
        SlotSnap memory endSnap = _slotSnap(ATOM, 5);
        assertEq(endSnap.total, 400_000, "tier holds exactly the new bid");
        assertEq(endSnap.nb, 1, "the claimed dead record was swap-popped");
        vm.prank(BOB);
        uint256 bobOut = q.retractBid(ATOM, bobId, 0);
        assertEq(bobOut, 400_000, "the new bidder can still exit for their whole principal");
    }

    // -----------------------------------------------------------------
    // submitBid
    // -----------------------------------------------------------------

    function test_SubmitBid_Active() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 id = q.submitBid(ATOM, 2, 100_000, address(0));
        assertEq(id, 1);

        LiqQueue.BidLoc memory loc = q.getBidLoc(ATOM, 1);
        assertTrue(loc.exists);
        assertEq(loc.premium, 2);
        assertFalse(loc.waiting);

        (uint256 total,,,,,uint256 nb, uint256 nw) = q.getSlot(ATOM, 2);
        assertEq(total, 100_000);
        assertEq(nb, 1);
        assertEq(nw, 0);

        // currentBidId increments.
        assertEq(q.getQueue(ATOM).currentBidId, 2);
    }

    function test_SubmitBid_RevertsZero() public {
        _addQueue();
        vm.prank(ALICE);
        vm.expectRevert(LiqQueue.ZeroAmount.selector);
        q.submitBid(ATOM, 2, 0, address(0));
    }

    // PHASE-G: LQ-D-08 enforces `bidAmount >= config.minimumBid` (1000) BEFORE
    // the UnknownQueue check, so the amount must clear the floor to reach the
    // queue-existence revert.
    function test_SubmitBid_RevertsUnknown() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.UnknownQueue.selector, ATOM));
        q.submitBid(ATOM, 2, 1_000, address(0));
    }

    function test_SubmitBid_RevertsPremiumAboveMax() public {
        _addQueue();
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.PremiumAboveMax.selector, 6, 5));
        q.submitBid(ATOM, 6, 100_000, address(0));
    }

    function test_SubmitBid_WaitingWhenAboveThreshold() public {
        _addQueue();
        // First bid fills below threshold; second pushes to waiting.
        vm.prank(ALICE);
        q.submitBid(ATOM, 2, 4_000_000, address(0));
        vm.prank(BOB);
        uint256 wid = q.submitBid(ATOM, 2, 2_000_000, address(0));
        LiqQueue.BidLoc memory loc = q.getBidLoc(ATOM, wid);
        assertTrue(loc.waiting);
        (, , , , , , uint256 nw) = q.getSlot(ATOM, 2);
        assertEq(nw, 1);
        // Verify the bid record has wait_end set.
        LiqQueue.Bid memory wb = q.getWaitingBid(ATOM, 2, 0);
        assertGt(wb.waitEnd, 0);
        assertTrue(wb.waiting);
    }

    function test_SubmitBid_RevertsWaitingFull() public {
        _addQueue();
        // Fill active to threshold first.
        vm.prank(ALICE);
        q.submitBid(ATOM, 2, 4_000_000, address(0));
        // Push four waiting bids — capacity is 4.
        for (uint256 i = 0; i < 4; ++i) {
            vm.prank(BOB);
            q.submitBid(ATOM, 2, 2_000_000, address(0));
        }
        // Fifth waiting bid exceeds capacity.
        vm.prank(CAROL);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.WaitingCapacityFull.selector, 4));
        q.submitBid(ATOM, 2, 2_000_000, address(0));
    }

    // PHASE-G: amount bumped above config.minimumBid (1000) after LQ-D-08.
    function test_SubmitBid_DefaultsBidOwnerToCaller() public {
        _addQueue();
        vm.prank(ALICE);
        q.submitBid(ATOM, 2, 1_000, address(0));
        LiqQueue.Bid memory b = q.getActiveBid(ATOM, 2, 0);
        assertEq(b.user, ALICE);
    }

    // PHASE-G: amount bumped above config.minimumBid (1000) after LQ-D-08.
    function test_SubmitBid_HonoursExplicitBidOwner() public {
        _addQueue();
        vm.prank(ALICE);
        q.submitBid(ATOM, 2, 1_000, BOB);
        LiqQueue.Bid memory b = q.getActiveBid(ATOM, 2, 0);
        assertEq(b.user, BOB);
    }

    // -----------------------------------------------------------------
    // retractBid
    // -----------------------------------------------------------------

    function test_RetractBid_Full() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 id = q.submitBid(ATOM, 2, 100_000, address(0));
        uint256 balBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 r = q.retractBid(ATOM, id, 0);
        assertEq(r, 100_000);
        assertEq(cdt.balanceOf(ALICE) - balBefore, 100_000);
        // Index is wiped.
        LiqQueue.BidLoc memory loc = q.getBidLoc(ATOM, id);
        assertFalse(loc.exists);
        (uint256 total,,,,,uint256 nb,) = q.getSlot(ATOM, 2);
        assertEq(total, 0);
        assertEq(nb, 0);
    }

    function test_RetractBid_Partial() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 id = q.submitBid(ATOM, 2, 100_000, address(0));
        vm.prank(ALICE);
        uint256 r = q.retractBid(ATOM, id, 30_000);
        assertEq(r, 30_000);
        (uint256 total,,,,,,) = q.getSlot(ATOM, 2);
        assertEq(total, 70_000);
    }

    function test_RetractBid_AmountAboveBidClampsToBid() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 id = q.submitBid(ATOM, 2, 100_000, address(0));
        vm.prank(ALICE);
        uint256 r = q.retractBid(ATOM, id, 1_000_000);
        assertEq(r, 100_000);
    }

    function test_RetractBid_RevertsUnknownQueue() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.UnknownQueue.selector, ATOM));
        q.retractBid(ATOM, 1, 0);
    }

    function test_RetractBid_RevertsBidNotFound() public {
        _addQueue();
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.BidNotFound.selector, 99));
        q.retractBid(ATOM, 99, 0);
    }

    function test_RetractBid_RevertsNotOwner() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 id = q.submitBid(ATOM, 2, 100_000, address(0));
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.NotBidOwner.selector, BOB, ALICE));
        q.retractBid(ATOM, id, 0);
    }

    function test_RetractBid_Waiting() public {
        _addQueue();
        // First active fills near threshold, second goes waiting.
        vm.prank(ALICE);
        q.submitBid(ATOM, 2, 4_000_000, address(0));
        vm.prank(BOB);
        uint256 wid = q.submitBid(ATOM, 2, 2_000_000, address(0));
        // Bob retracts waiting bid in full.
        uint256 balBefore = cdt.balanceOf(BOB);
        vm.prank(BOB);
        uint256 r = q.retractBid(ATOM, wid, 0);
        assertEq(r, 2_000_000);
        assertEq(cdt.balanceOf(BOB) - balBefore, 2_000_000);
        LiqQueue.BidLoc memory loc = q.getBidLoc(ATOM, wid);
        assertFalse(loc.exists);
    }

    // PHASE-G: per-bid amounts bumped above config.minimumBid (1000) after
    // LQ-D-08; relative ordering preserved.
    function test_RetractBid_SwapAndPopReindex() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 id1 = q.submitBid(ATOM, 2, 1_000, address(0));
        vm.prank(BOB);
        uint256 id2 = q.submitBid(ATOM, 2, 2_000, address(0));
        vm.prank(CAROL);
        uint256 id3 = q.submitBid(ATOM, 2, 3_000, address(0));
        // Remove the middle bid; tail (id3) should swap into index 1.
        vm.prank(BOB);
        q.retractBid(ATOM, id2, 0);
        LiqQueue.BidLoc memory loc1 = q.getBidLoc(ATOM, id1);
        LiqQueue.BidLoc memory loc3 = q.getBidLoc(ATOM, id3);
        assertEq(loc1.indexPlusOne, 1);
        assertEq(loc3.indexPlusOne, 2); // moved into the cleared slot
    }

    // -----------------------------------------------------------------
    // liquidate (auth + flows)
    // -----------------------------------------------------------------

    function test_Liquidate_RevertsForNonPositions() public {
        _addQueue();
        vm.prank(ALICE);
        vm.expectRevert(LiqQueue.NotPositionsContract.selector);
        q.liquidate(ATOM, 100, 100, address(0));
    }

    function test_Liquidate_RevertsUnknown() public {
        vm.prank(POSITIONS);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.UnknownQueue.selector, ATOM));
        q.liquidate(ATOM, 100, 100, address(0));
    }

    function test_Liquidate_RevertsZeroMaxAmount() public {
        _addQueue();
        vm.prank(POSITIONS);
        vm.expectRevert(LiqQueue.ZeroAmount.selector);
        q.liquidate(ATOM, 0, 100, address(0));
    }

    function test_Liquidate_RevertsZeroSentAmount() public {
        _addQueue();
        vm.prank(POSITIONS);
        vm.expectRevert(LiqQueue.ZeroAmount.selector);
        q.liquidate(ATOM, 100, 0, address(0));
    }

    function test_Liquidate_NoBidsReturnsZero() public {
        _addQueue();
        vm.prank(POSITIONS);
        (uint256 sold, uint256 received) = q.liquidate(ATOM, 100, 100, address(0));
        assertEq(sold, 0);
        assertEq(received, 0);
    }

    // REMEDIATION (M1-LQ-1): post-drain, bids are migrated into the
    // per-bidder `claimableCollateral` aggregate and popped from
    // `s.bids[]` + `bidIndex`. Replaces the LQ-D-01 "keep + zero" pattern,
    // which exposed an unbounded-growth attack.
    function test_Liquidate_FullDrainSingleSlot() public {
        _addQueue();
        // Slot 1: alice bids 100k CDT.
        vm.prank(ALICE);
        uint256 aliceId = q.submitBid(ATOM, 1, 100_000, address(0));
        // maxAmount = 100_000 CDT cap; sentAmount = 1e18 collateral budget.
        vm.prank(POSITIONS);
        (uint256 sold, uint256 received) = q.liquidate(ATOM, 100_000, 1e18, address(0));
        assertEq(received, 100_000);
        // wantTotal = min(100k, supply=100k) = 100k.
        // slotCollateral = mulDiv(1e18, 100k, 100k) = 1e18.
        assertEq(sold, 1e18);
        (uint256 total, uint256 prod,, uint256 epoch,, uint256 activeBids,) = q.getSlot(ATOM, 1);
        assertEq(total, 0);
        assertEq(epoch, 1);
        assertEq(prod, 1e18);
        // PROPOSAL D15: the drain no longer walks the tier, so the bid record
        // SURVIVES as a dead old-epoch entry. It is worth no principal, it still
        // carries its full collateral share, and it is popped when ALICE next
        // acts. The per-bidder `claimableCollateral` aggregate is never written.
        assertEq(activeBids, 1, "D15: dead record stays in the RAW array");
        assertEq(q.liveBidCount(ATOM, 1), 0, "D15: it is not a live member");
        assertTrue(q.getBidLoc(ATOM, aliceId).exists, "D15: bidIndex entry survives");
        assertEq(q.getActiveBidLive(ATOM, 1, 0), 0, "dead record is worth no principal");
        assertEq(q.claimableCollateral(ATOM, ALICE), 0, "D15: aggregate is write-never");
        assertEq(q.pendingCollateral(ATOM, aliceId), 1e18, "collateral sits on the bid itself");
        // Claiming by id pays exactly what the eager aggregate paid.
        uint256 balBefore = coll.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 paid = q.claimLiquidations(ATOM, _u1(aliceId));
        assertEq(paid, 1e18);
        assertEq(coll.balanceOf(ALICE) - balBefore, 1e18);
    }

    function test_Liquidate_MaxAmountClampsSupply() public {
        _addQueue();
        vm.prank(ALICE);
        q.submitBid(ATOM, 1, 100_000, address(0));
        // maxAmount > supply => uses supply.
        vm.prank(POSITIONS);
        (uint256 sold, uint256 received) = q.liquidate(ATOM, 1_000_000, 1e18, address(0));
        assertEq(received, 100_000);
        assertEq(sold, 1e18);
    }

    function test_Liquidate_SupplyClampsMaxAmount() public {
        _addQueue();
        vm.prank(ALICE);
        q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(BOB);
        q.submitBid(ATOM, 1, 100_000, address(0));
        // maxAmount = 50k < supply (200k); only 50k should be absorbed.
        vm.prank(POSITIONS);
        (uint256 sold, uint256 received) = q.liquidate(ATOM, 50_000, 1e18, address(0));
        assertEq(received, 50_000);
        assertEq(sold, 1e18);
        // Slot 1 partially drained (50k of 200k); product/sum advanced.
        (uint256 total, uint256 prod, uint256 sum,,,,) = q.getSlot(ATOM, 1);
        assertEq(total, 150_000);
        assertLt(prod, 1e18);
        assertGt(sum, 0);
    }

    // REMEDIATION (M1-LQ-1): drained bid record + index are removed; the
    // bidder's accrued collateral lives in `claimableCollateral`. The
    // higher-premium slot is untouched.
    function test_Liquidate_LowestPremiumFirst() public {
        _addQueue();
        // Higher-premium bid placed first, but lower-premium consumed first.
        vm.prank(ALICE);
        uint256 highPremId = q.submitBid(ATOM, 5, 50_000, address(0));
        vm.prank(BOB);
        uint256 lowPremId = q.submitBid(ATOM, 1, 50_000, address(0));
        // Liquidate budget covers only the lower-premium slot.
        vm.prank(POSITIONS);
        (uint256 sold, uint256 received) = q.liquidate(ATOM, 50_000, 1e18, address(0));
        assertEq(received, 50_000);
        assertEq(sold, 1e18);
        // Slot 1 drained (lowest): total == 0, bids[] empty, index cleared.
        (uint256 lowTotal,,,,, uint256 lowActiveBids,) = q.getSlot(ATOM, 1);
        assertEq(lowTotal, 0);
        // PROPOSAL D15: the drained tier keeps its (dead) record and its bidIndex
        // entry; BOB's collateral stays on the bid instead of moving to the
        // per-bidder aggregate.
        assertEq(lowActiveBids, 1, "D15: dead record stays until its owner acts");
        assertTrue(q.getBidLoc(ATOM, lowPremId).exists, "D15: bidIndex entry survives");
        assertEq(q.claimableCollateral(ATOM, BOB), 0, "D15: aggregate is write-never");
        assertEq(q.pendingCollateral(ATOM, lowPremId), 1e18, "collateral sits on the bid itself");
        // High-premium slot untouched.
        assertTrue(q.getBidLoc(ATOM, highPremId).exists);
        (uint256 highTotal,,,,,,) = q.getSlot(ATOM, 5);
        assertEq(highTotal, 50_000);
    }

    function test_Liquidate_PartialDrawAdvancesSnapshots() public {
        _addQueue();
        vm.prank(ALICE);
        q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(BOB);
        q.submitBid(ATOM, 1, 100_000, address(0));
        // Pre-state: prod=1e18, sum=0.
        // Consume 100k of 200k → partial draw. wantTotal=100k.
        // slotCollateral = 1e18.
        vm.prank(POSITIONS);
        (uint256 sold, uint256 received) = q.liquidate(ATOM, 100_000, 1e18, address(0));
        assertEq(received, 100_000);
        assertEq(sold, 1e18);
        (uint256 total, uint256 prod, uint256 sum,,,,) = q.getSlot(ATOM, 1);
        // Each bid scaled by 100k/200k = 50%; new total = 50k+50k = 100k.
        assertEq(total, 100_000);
        // newProduct = 1e18 * 100k / 200k = 5e17.
        assertEq(prod, 5e17);
        // sumDelta = 1e18 * 1e18 / 200k = 5e30; sum = 5e30.
        assertEq(sum, OZMath_mulDiv(1e18, 1e18, 200_000));
    }

    function test_Liquidate_BurnsCdt() public {
        _addQueue();
        vm.prank(ALICE);
        q.submitBid(ATOM, 1, 100_000, address(0));
        uint256 supplyBefore = cdt.totalSupply();
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 100_000, 1e18, address(0));
        assertEq(supplyBefore - cdt.totalSupply(), 100_000);
    }

    /// @dev mulDiv with default (Floor) rounding for assertion math
    function OZMath_mulDiv(uint256 a, uint256 b, uint256 c) internal pure returns (uint256) {
        return a * b / c; // safe at these magnitudes
    }

    // -----------------------------------------------------------------
    // claimLiquidations
    // -----------------------------------------------------------------

    // REMEDIATION (M1-LQ-1): post-drain bids are migrated into the
    // per-bidder `claimableCollateral` aggregate and popped out of
    // `s.bids[]`. The bidder claims via an empty-bidIds call to
    // `claimLiquidations` (the aggregate path). The legacy LQ-D-01 behaviour
    // (bid stays in storage with `amount == 0`) was the source of the
    // unbounded-growth attack; it is replaced here.
    function test_ClaimLiquidations_DrainsAccrued() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 id = q.submitBid(ATOM, 1, 100_000, address(0));
        // Drain via positions liquidation: this fills sumSnapshot inside
        // the slot that Alice's bid was in. Pre-drain pending collateral
        // is accrued, moved into `claimableCollateral[ATOM][ALICE]`, and
        // the bid is removed from storage.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 1e18, 1e18, address(0));
        // PROPOSAL D15: the bidIndex entry SURVIVES the drain, and the share
        // stays on the bid instead of moving to the aggregate — so the claim goes
        // through the ordinary per-id path. The empty-bidIds form now reverts
        // `ZeroAmount` for this bidder, which is the disclosed UX change.
        assertTrue(q.getBidLoc(ATOM, id).exists, "D15: bidIndex entry survives the drain");
        assertEq(q.claimableCollateral(ATOM, ALICE), 0, "D15: aggregate is write-never");
        assertEq(q.pendingCollateral(ATOM, id), 1e18, "share sits on the bid itself");
        uint256[] memory empty = new uint256[](0);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSignature("ZeroAmount()"));
        q.claimLiquidations(ATOM, empty);
        // Alice claims by id and receives EXACTLY what the eager aggregate paid.
        uint256 balBefore = coll.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 paid = q.claimLiquidations(ATOM, _u1(id));
        assertEq(paid, 1e18);
        assertEq(coll.balanceOf(ALICE) - balBefore, 1e18);
        // PROPOSAL D15 + LAZY COMPACTION: the drained record is POPPED by the
        // claim, so this reads 0 through `pendingCollateral`'s `!loc.exists`
        // early return rather than through a zeroed field. Same value, and the
        // pay-out above is what proves nothing was lost.
        assertEq(q.pendingCollateral(ATOM, id), 0, "drained record pays out and is compacted away");
        assertFalse(q.getBidLoc(ATOM, id).exists, "D15 compaction: claim popped it");
    }

    function test_ClaimLiquidations_PartialAccrual() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 aliceId = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(BOB);
        uint256 bobId = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(OWNER);
        coll.mint(address(q), 1e18);
        // Partial draw: consume 100k of 200k. Each bid earns 5e17 collateral.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 100_000, 1e18, address(0));
        // ALICE claims her share.
        uint256[] memory ids = new uint256[](1);
        ids[0] = aliceId;
        uint256 balBefore = coll.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 paid = q.claimLiquidations(ATOM, ids);
        assertGt(paid, 0);
        assertEq(coll.balanceOf(ALICE) - balBefore, paid);
        // BOB's pending equals roughly the same.
        ids[0] = bobId;
        vm.prank(BOB);
        uint256 paidBob = q.claimLiquidations(ATOM, ids);
        assertGt(paidBob, 0);
    }

    function test_PendingCollateral_AfterPartialDraw() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 aliceId = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(BOB);
        q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 100_000, 1e18, address(0));
        // After partial draw, pending collateral has been *materialised*
        // into b.pendingLiquidatedCollateral (snapshots rolled forward).
        uint256 pending = q.pendingCollateral(ATOM, aliceId);
        assertGt(pending, 0);
    }

    function test_ClaimLiquidations_RevertsUnknown() public {
        uint256[] memory ids = new uint256[](1);
        ids[0] = 1;
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.UnknownQueue.selector, ATOM));
        q.claimLiquidations(ATOM, ids);
    }

    function test_ClaimLiquidations_RevertsEmpty() public {
        _addQueue();
        uint256[] memory ids = new uint256[](0);
        vm.prank(ALICE);
        vm.expectRevert(LiqQueue.ZeroAmount.selector);
        q.claimLiquidations(ATOM, ids);
    }

    function test_ClaimLiquidations_SkipsWaiting() public {
        _addQueue();
        // Place active fill, then a waiting bid for ALICE.
        vm.prank(ALICE);
        q.submitBid(ATOM, 2, 4_000_000, address(0));
        vm.prank(ALICE);
        uint256 wid = q.submitBid(ATOM, 2, 2_000_000, address(0));
        // Confirm it's waiting
        assertTrue(q.getBidLoc(ATOM, wid).waiting);
        uint256[] memory ids = new uint256[](1);
        ids[0] = wid;
        vm.prank(ALICE);
        uint256 total = q.claimLiquidations(ATOM, ids);
        assertEq(total, 0);
    }

    function test_ClaimLiquidations_RevertsBidNotFound() public {
        _addQueue();
        uint256[] memory ids = new uint256[](1);
        ids[0] = 999;
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.BidNotFound.selector, 999));
        q.claimLiquidations(ATOM, ids);
    }

    // PHASE-G: amount bumped above config.minimumBid (1000) after LQ-D-08.
    function test_ClaimLiquidations_RevertsNotOwner() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 id = q.submitBid(ATOM, 2, 1_000, address(0));
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.NotBidOwner.selector, BOB, ALICE));
        q.claimLiquidations(ATOM, ids);
    }

    // -----------------------------------------------------------------
    // Views — coverage
    // -----------------------------------------------------------------

    // PHASE-G: per-bid amounts bumped above config.minimumBid (1000) after
    // LQ-D-08; supply assertion adjusted accordingly.
    function test_Views_TotalBidSupply() public {
        _addQueue();
        assertEq(q.totalBidSupply(ATOM), 0);
        vm.prank(ALICE);
        q.submitBid(ATOM, 1, 1_000, address(0));
        vm.prank(BOB);
        q.submitBid(ATOM, 2, 2_000, address(0));
        assertEq(q.totalBidSupply(ATOM), 3_000);
        // Unknown queue returns 0.
        assertEq(q.totalBidSupply(OSMO), 0);
    }

    function test_Views_PendingCollateral_NoneForUnknown() public {
        _addQueue();
        assertEq(q.pendingCollateral(ATOM, 999), 0);
    }

    function test_Views_PendingCollateral_ZeroForWaiting() public {
        _addQueue();
        vm.prank(ALICE);
        q.submitBid(ATOM, 2, 4_000_000, address(0));
        vm.prank(BOB);
        uint256 wid = q.submitBid(ATOM, 2, 2_000_000, address(0));
        assertEq(q.pendingCollateral(ATOM, wid), 0);
    }

    function test_Views_GetActiveBid_GetWaitingBid() public {
        _addQueue();
        vm.prank(ALICE);
        q.submitBid(ATOM, 2, 4_000_000, address(0));
        vm.prank(BOB);
        q.submitBid(ATOM, 2, 2_000_000, address(0));
        LiqQueue.Bid memory ab = q.getActiveBid(ATOM, 2, 0);
        assertEq(ab.user, ALICE);
        LiqQueue.Bid memory wb = q.getWaitingBid(ATOM, 2, 0);
        assertEq(wb.user, BOB);
    }

    // -----------------------------------------------------------------
    // REMEDIATION (M1-LQ-1): drain cycles do NOT accumulate stale bids.
    //
    // BUG: prior to this fix `_drainSlot` kept drained Bid records alive in
    // `s.bids[]` with `amount == 0` so `claimLiquidations` could still pay
    // out pending collateral (LQ-D-01). An attacker could spam dust bids,
    // drain to zero, repeat, growing `s.bids[]` unboundedly until every
    // subsequent `liquidate()` (which walks `s.bids.length`) gas-OOM'd.
    //
    // FIX: `_drainSlot` migrated each drained bid's pending collateral into a
    // per-bidder aggregate (`claimableCollateral[asset][bidder]`) and removed
    // the bid from `s.bids[]` + `bidIndex`.
    //
    // PROPOSAL D15 removed `_drainSlot` (a drain no longer walks the tier), and
    // the owner's LAZY COMPACTION ruling puts the bound back on the other side
    // of the trade: the dead record survives until its owner settles, and the
    // claim/retract that settles it pops it. This test therefore asserts BOTH
    // halves — `bids.length == liveBids` after every settled cycle, AND that the
    // drain's gas never tracked the array in the first place.
    // -----------------------------------------------------------------
    function test_LiqQueue_DrainCyclesDoNotAccumulateStaleBids() public {
        _addQueue();
        uint256 cycles = 100;
        uint256 perCycleBid = 100_000;
        uint256 gasFirst;
        uint256 gasLast;
        uint256 gUsed;
        uint256 totalPaid;
        for (uint256 i = 0; i < cycles; ++i) {
            // Place a fresh dust bid (well above minimumBid=1_000) at the
            // lowest premium so it consistently sits in slot 1.
            vm.prank(ALICE);
            q.submitBid(ATOM, 1, perCycleBid, address(0));
            // Fully drain slot 1: maxAmount = bid principal so wantTotal
            // equals slotTotal → drain path is taken in `liquidate`.
            vm.prank(POSITIONS);
            {
                uint256 g0 = gasleft();
                q.liquidate(ATOM, perCycleBid, 1e15, address(0));
                gUsed = g0 - gasleft();
            }
            // PROPOSAL D15 + the owner's LAZY COMPACTION ruling.
            // The drain no longer walks the tier, so a dead record is left in
            // `s.bids[]`. It is popped when its owner settles — which this test
            // now does every cycle, restoring the BOUNDED-ARRAY property the
            // M1-LQ-1 remediation gave (the pre-fixup version asserted the
            // INVERSE, `bids.length == i + 1`, and so pinned unbounded growth
            // as the expected behaviour).
            (,,,,, uint256 activeBids,) = q.getSlot(ATOM, 1);
            assertEq(activeBids, 1, "D15: exactly one dead record between drain and claim");
            assertEq(q.liveBidCount(ATOM, 1), 0, "D15: no LIVE members after a drain");

            uint256[] memory oneId = new uint256[](1);
            oneId[0] = i + 1; // ids are monotone from 1, one bid per cycle
            uint256 balBefore = coll.balanceOf(ALICE);
            vm.prank(ALICE);
            uint256 paid = q.claimLiquidations(ATOM, oneId);
            assertEq(paid, 1e15, "D15: the cycle's whole drain is owed to ALICE");
            assertEq(coll.balanceOf(ALICE) - balBefore, paid);
            totalPaid += paid;

            // THE RESTORED BOUND: after every drain cycle in which the owner
            // settles, the raw array is back to the live set.
            (,,,,, activeBids,) = q.getSlot(ATOM, 1);
            assertEq(activeBids, q.liveBidCount(ATOM, 1), "D15 compaction: bids.length == liveBids");
            assertEq(activeBids, 0, "...and both are zero here");

            if (i == 0) gasFirst = gUsed;
            if (i + 1 == cycles) gasLast = gUsed;
        }
        // The OTHER property, unchanged: the liquidation's gas does NOT grow
        // with the number of records sitting in the tier.
        assertLe(gasLast, gasFirst + 5_000, "D15: drain gas must not track bids[] length");
        // The per-bidder aggregate `_drainSlot` used to fill is write-never.
        assertEq(q.claimableCollateral(ATOM, ALICE), 0, "D15: aggregate is write-never");
        assertEq(totalPaid, cycles * 1e15, "D15: same total, per-bid instead of aggregated");
    }

    // -----------------------------------------------------------------
    // PROPOSAL D15 — LAZY COMPACTION (owner ruling 2026-09-17:
    // "Do the lazy compaction on claim/retract").
    // -----------------------------------------------------------------

    function _claimOne(address who, uint256 id) internal returns (uint256) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(who);
        return q.claimLiquidations(ATOM, ids);
    }

    /// (a) A drained 3-bid tier empties as its owners claim, and EVERY
    ///     swap-and-pop re-keys the record it moved.
    function test_LiqQueue_D15_Compaction_ClaimPopsDeadRecords_AndReindexes() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 a = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(BOB);
        uint256 b = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(CAROL);
        uint256 c = q.submitBid(ATOM, 1, 100_000, address(0));

        vm.prank(POSITIONS);
        q.liquidate(ATOM, 300_000, 3e15, address(0));

        (,,,,, uint256 raw,) = q.getSlot(ATOM, 1);
        assertEq(raw, 3, "the drain leaves all three records in place");
        assertEq(q.liveBidCount(ATOM, 1), 0, "...and none of them is live");

        // `a` sits at index 0, so its pop swaps the TAIL (`c`) into index 0 —
        // the case that corrupts the index if the fix-up is missing.
        assertEq(_claimOne(ALICE, a), 1e15);
        (,,,,, raw,) = q.getSlot(ATOM, 1);
        assertEq(raw, 2, "one record gone");
        assertFalse(q.getBidLoc(ATOM, a).exists, "...its index entry with it");
        assertEq(q.getBidLoc(ATOM, c).indexPlusOne, 1, "the moved tail was re-keyed to index 0");
        assertEq(q.getBidLoc(ATOM, b).indexPlusOne, 2, "the untouched record kept its index");
        assertEq(q.liveBidCount(ATOM, 1), 0, "liveBids NEVER moves on a compaction");
        (uint256 activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, _expectActiveBit(ATOM, 1), "mask after pop 1");
        assertEq((activeMask >> 1) & 1, 0, "...and it is CLEAR: no live bid, no depth");

        // `b` is now the tail, so this pop takes the no-swap branch.
        assertEq(_claimOne(BOB, b), 1e15);
        (,,,,, raw,) = q.getSlot(ATOM, 1);
        assertEq(raw, 1);
        assertEq(q.getBidLoc(ATOM, c).indexPlusOne, 1, "c is untouched by the tail pop");
        (activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, _expectActiveBit(ATOM, 1), "mask after pop 2");

        // (c) the LAST dead record of a tier that has NOT taken a new bid.
        assertEq(_claimOne(CAROL, c), 1e15);
        (,,,,, raw,) = q.getSlot(ATOM, 1);
        assertEq(raw, 0, "the array shrinks to 0");
        assertEq(q.liveBidCount(ATOM, 1), 0);
        (activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, 0, "the last pop leaves the bit CLEAR");
        assertEq((activeMask >> 1) & 1, _expectActiveBit(ATOM, 1), "...matching the eager predicate");
    }

    /// (b) A tier holding BOTH dead and live records: compaction must not
    ///     disturb a live record's index, its principal, or `liveBids`.
    function test_LiqQueue_D15_Compaction_LeavesLiveRecordsAlone() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 dead1 = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(BOB);
        uint256 dead2 = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 200_000, 2e15, address(0)); // retires both

        // New bids land in the NEXT epoch (submitBid folds first).
        // FIXUP2: DISTINCT principals. With both at 50,000 a crossed index read
        // the same number on either record, so the index assertion was vacuous.
        vm.prank(CAROL);
        uint256 live1 = q.submitBid(ATOM, 1, 50_000, address(0));
        vm.prank(ALICE);
        uint256 live2 = q.submitBid(ATOM, 1, 70_000, address(0));
        assertEq(q.liveBidCount(ATOM, 1), 2, "two live members");
        (,,,,, uint256 raw,) = q.getSlot(ATOM, 1);
        assertEq(raw, 4, "...in an array of four");
        (uint256 activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, 1, "the new live bids re-set the tier's bit");

        // `dead1` is at index 0 and `live2` is the tail, so this pop moves a
        // LIVE record. Then `dead2`'s pop moves the other one.
        assertEq(_claimOne(ALICE, dead1), 1e15);
        assertEq(q.liveBidCount(ATOM, 1), 2, "liveBids untouched by compaction");
        (activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, _expectActiveBit(ATOM, 1), "mask tracks the live set after pop 1");
        assertEq((activeMask >> 1) & 1, 1, "...and a tier holding live bids KEEPS its bit");
        // (c) the LAST dead record of a tier that HAS since taken a live bid.
        assertEq(_claimOne(BOB, dead2), 1e15);
        assertEq(q.liveBidCount(ATOM, 1), 2, "...still");
        (,,,,, raw,) = q.getSlot(ATOM, 1);
        assertEq(raw, 2, "only the live records remain");
        assertEq(raw, q.liveBidCount(ATOM, 1), "bids.length == liveBids");
        (activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, 1, "popping the LAST dead record must NOT clear a live tier's bit");
        assertEq((activeMask >> 1) & 1, _expectActiveBit(ATOM, 1), "...matching the eager predicate");

        // Both live records are still addressable and worth their OWN principal,
        // asserted BY ID through `bidIndex` — a crossed index now reads 70,000
        // where 50,000 is expected.
        assertEq(
            q.getActiveBidLive(ATOM, 1, q.getBidLoc(ATOM, live1).indexPlusOne - 1),
            50_000,
            "live1 intact after two swaps"
        );
        assertEq(
            q.getActiveBidLive(ATOM, 1, q.getBidLoc(ATOM, live2).indexPlusOne - 1),
            70_000,
            "live2 intact after two swaps"
        );
        assertTrue(
            q.getBidLoc(ATOM, live1).indexPlusOne != q.getBidLoc(ATOM, live2).indexPlusOne,
            "the two survivors hold distinct indices"
        );
        vm.prank(CAROL);
        assertEq(q.retractBid(ATOM, live1, 0), 50_000, "live1 retracts in full");
        vm.prank(ALICE);
        assertEq(q.retractBid(ATOM, live2, 0), 70_000, "live2 retracts in full");
        assertEq(q.liveBidCount(ATOM, 1), 0);
        (activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, _expectActiveBit(ATOM, 1), "mask tracks the live set after the retracts");
    }

    /// (c) Once a record has been compacted away it is GONE: a second claim or
    ///     retract reverts `BidNotFound` and moves no money.
    function test_LiqQueue_D15_Compaction_DoubleClaimPaysNothing() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 id = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 100_000, 1e15, address(0));

        assertEq(_claimOne(ALICE, id), 1e15, "the first claim pays the whole drain");
        assertFalse(q.getBidLoc(ATOM, id).exists, "...and compacts the record away");

        uint256 bal = coll.balanceOf(ALICE);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.BidNotFound.selector, id));
        q.claimLiquidations(ATOM, ids);
        assertEq(coll.balanceOf(ALICE), bal, "nothing paid on the second claim");

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.BidNotFound.selector, id));
        q.retractBid(ATOM, id, 0);
        assertEq(coll.balanceOf(ALICE), bal, "nothing paid on the second retract either");
    }

    /// RETRACT is the other compaction door, and the D15-disclosed behaviour on
    /// a dead record is RULED: it pays the collateral, pops the record, and
    /// returns 0 CDT (the eager path reverted `BidNotFound`).
    function test_LiqQueue_D15_Compaction_RetractOnDeadRecordPaysAndPops() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 id = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 100_000, 1e15, address(0));

        uint256 owed = q.pendingCollateral(ATOM, id);
        assertEq(owed, 1e15, "the dead record still owes the whole drain");
        uint256 collBefore = coll.balanceOf(ALICE);
        uint256 cdtBefore = cdt.balanceOf(ALICE);

        vm.prank(ALICE);
        uint256 retracted = q.retractBid(ATOM, id, 0);

        assertEq(retracted, 0, "RULED: a dead record retracts 0 CDT rather than reverting");
        assertEq(cdt.balanceOf(ALICE), cdtBefore, "...and moves no CDT");
        assertEq(coll.balanceOf(ALICE) - collBefore, owed, "...but pays the collateral in full");
        assertFalse(q.getBidLoc(ATOM, id).exists, "...and compacts the record away");
        (,,,,, uint256 raw,) = q.getSlot(ATOM, 1);
        assertEq(raw, q.liveBidCount(ATOM, 1), "bids.length == liveBids");
    }

    /// PROPOSAL D15 FIXUP — the `CumulativeDrawOverflow` cliff.
    ///
    /// `_recordDraw` accumulates the collateral a tier receives into a `uint128`.
    /// `cumCdt` is bounded per drain cycle (a tier's depth can never exceed
    /// `bidThreshold + minimumBid`), but `cumColl` takes the caller's
    /// `sentAmount`, which nothing in this contract bounds. With `_foldPending`
    /// merely ADVANCING a settled prefix, that pair accumulated over the tier's
    /// whole LIFETIME, so a tier could cross 2^128 and then revert
    /// `CumulativeDrawOverflow` on every later liquidation — bricked.
    ///
    /// FIXUP2: the fold does NOT zero on every call (that cost the liquidation
    /// path a 20k SSTORE per era — see
    /// `test_LiqQueue_D15_DrawAfterFold_CostsTheSameAsDrawWithoutFold`). It
    /// resets only when a counter passes `CUM_RESET_THRESHOLD` (2^127), so every
    /// unfolded run starts from at most 2^127 and LIFETIME accumulation can
    /// never reach 2^128.
    ///
    /// 6 x 1e38 wei is 6e38, 1.76x 2^128 (3.40e38), with every individual draw
    /// comfortably inside it — and 2^127 is 1.70e38, so the reset branch fires
    /// on the 2nd, 4th and 6th cycle's fold. Without ANY reset the fourth cycle
    /// reverts.
    function test_LiqQueue_D15_CumulativeDrawsBeyond2Pow128_DoNotOverflow() public {
        vm.prank(OWNER);
        q.addQueue(OSMO, 5, 1_000_000 ether, IERC20(address(coll)));

        uint256 perCycleBid = 1_000_000 ether; // the tier's whole capacity
        uint256 perCycleColl = 1e38;
        uint256 cycles = 6;
        uint256 totalColl;

        for (uint256 i = 0; i < cycles; ++i) {
            vm.prank(ALICE);
            uint256 id = q.submitBid(OSMO, 1, perCycleBid, address(0));
            vm.prank(OWNER);
            coll.mint(address(q), perCycleColl);
            vm.prank(POSITIONS);
            q.liquidate(OSMO, perCycleBid, perCycleColl, address(0));
            totalColl += perCycleColl;

            // The claim FOLDS the tier, and the fold is what zeroes the counters.
            uint256[] memory ids = new uint256[](1);
            ids[0] = id;
            uint256 before = coll.balanceOf(ALICE);
            vm.prank(ALICE);
            q.claimLiquidations(OSMO, ids);
            assertEq(coll.balanceOf(ALICE) - before, perCycleColl, "every cycle pays out in full");
        }
        assertGt(totalColl, uint256(type(uint128).max), "the run must actually cross 2^128");
    }

    /// PROPOSAL D15 FIXUP2 — THE TEST THE FIRST FIXUP LACKED.
    ///
    /// The first cut zeroed `cumCdt/cumColl` at EVERY fold. That cycles the slot
    /// 0 -> non-zero -> 0 forever, so the first draw of every era pays a 20,000
    /// gas zero->non-zero SSTORE on the LIQUIDATION path instead of a 2,900 gas
    /// non-zero->non-zero one. Every `--isolate` gas scenario is era-1 BLIND (no
    /// tier is folded before the measured liquidation), so a +17,100-per-era
    /// regression on the hottest path in the protocol never showed.
    ///
    /// Two identical tiers on two assets. Both take a first partial draw. Only
    /// ATOM's bidder then FOLDS (a claim). The second draw must cost the same on
    /// both — the fold must not re-arm a 20k SSTORE for the liquidator.
    ///
    /// MUST RUN UNDER `forge test --isolate`: inside one transaction the second
    /// write to a slot is a dirty-slot write (100 gas) whatever the scheme, so
    /// the comparison is vacuous. The probe below detects that and SKIPS rather
    /// than passing on a measurement it did not make.
    function test_LiqQueue_D15_DrawAfterFold_CostsTheSameAsDrawWithoutFold() public {
        SstoreProbe probe = new SstoreProbe();
        probe.poke(2);
        uint256 gp = gasleft();
        probe.poke(3);
        uint256 secondWrite = gp - gasleft();
        if (secondWrite < 1_000) {
            emit log_named_uint("SKIPPED (needs --isolate); second same-slot SSTORE cost", secondWrite);
            vm.skip(true);
            return;
        }

        _addQueue();
        vm.prank(OWNER);
        q.addQueue(OSMO, 5, 5_000_000, IERC20(address(coll)));

        vm.prank(ALICE);
        uint256 idAtom = q.submitBid(ATOM, 1, 1_000_000, address(0));
        vm.prank(ALICE);
        q.submitBid(OSMO, 1, 1_000_000, address(0));

        // ERA 1 on both tiers: the virgin `cum` slot, 0 -> non-zero either way.
        vm.prank(POSITIONS);
        uint256 g = gasleft();
        q.liquidate(ATOM, 300_000, 3e14, address(0));
        uint256 gEra1 = g - gasleft();
        vm.prank(POSITIONS);
        q.liquidate(OSMO, 300_000, 3e14, address(0));

        // ONLY ATOM is folded, by its bidder, between the two draws.
        _claimOne(ALICE, idAtom);

        vm.prank(POSITIONS);
        g = gasleft();
        q.liquidate(ATOM, 300_000, 3e14, address(0));
        uint256 gAfterFold = g - gasleft();

        vm.prank(POSITIONS);
        g = gasleft();
        q.liquidate(OSMO, 300_000, 3e14, address(0));
        uint256 gNoFold = g - gasleft();

        emit log_named_uint("D15 era-1 draw (virgin tier)", gEra1);
        emit log_named_uint("D15 era-2 draw AFTER a bidder fold", gAfterFold);
        emit log_named_uint("D15 second draw with NO fold between", gNoFold);

        // THE ASSERTION. Zero-at-fold makes `gAfterFold` ~17,100 dearer than
        // `gNoFold`; the threshold reset leaves it at or below it (the folded
        // tier additionally SKIPS `_recordDraw`'s split-fold guard, which has no
        // pending to check, so a small saving in this direction is expected).
        assertLe(gAfterFold, gNoFold + 100, "a fold must not make the NEXT DRAW more expensive");
        // ...and the fold must not have made it absurdly cheaper either: the two
        // draws do the same work. MEASURED 2026-09-18: the folded tier is 2,410
        // CHEAPER, all of it structural — but NOT from `_slotView`'s early
        // return (`_slotView` is not on the liquidation path: `liquidate`
        // reaches it only via `_foldPending`, which only runs through
        // waiting-bid PROMOTION). The saving is `_recordDraw`'s split-fold
        // guard: with no pending left after the fold, it skips a cold
        // `productSnapshot` SLOAD (~2,100 gas) and the `mulDiv` that would
        // otherwise check it (~300 gas). Neither is an SSTORE-class
        // difference, which is what this test is about.
        // CI: this test self-SKIPs without `--isolate` (see the NatSpec
        // above) and no workflow in .github/workflows/ passes that flag today
        // — it always shows as skipped in CI, not as a passing regression
        // check, until a dedicated `--isolate` job runs it.
        assertLe(gNoFold, gAfterFold + 3_000, "the two draws must be doing the same work");
        assertGt(gAfterFold, 100_000, "the measured call must actually be a liquidation");
    }

    /// PROPOSAL D15 FIXUP2 (item 3a) — MULTIPLE ids in ONE `claimLiquidations`
    /// call, in the SAME tier, where the first pop moves a record the SAME call
    /// claims LATER.
    ///
    /// Four dead records at indices 0..3, all ALICE's. Claiming [a, d] pops `a`
    /// at index 0, which swap-pops the TAIL — `d` — into index 0. The loop's
    /// next iteration must re-read `bidIndex` from storage to find it. If it
    /// used a stale index (still 3, `d`'s pre-pop slot) it would read past the
    /// array's new length and PANIC 0x32 (array out-of-bounds) instead of
    /// claiming `d` — a crash, not a silent double-pay — which no single-id
    /// test can catch.
    function test_LiqQueue_D15_Compaction_MultiIdClaim_TailIsALaterTarget() public {
        _addQueue();
        // Distinct principals so a crossed index reads a DIFFERENT number.
        vm.prank(ALICE);
        uint256 a = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(ALICE);
        uint256 b = q.submitBid(ATOM, 1, 200_000, address(0));
        vm.prank(ALICE);
        uint256 c = q.submitBid(ATOM, 1, 300_000, address(0));
        vm.prank(ALICE);
        uint256 d = q.submitBid(ATOM, 1, 400_000, address(0));

        vm.prank(POSITIONS);
        q.liquidate(ATOM, 1_000_000, 1e15, address(0)); // full drain, all four die

        (uint256 activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, 0, "a fully drained tier loses its bit at the drain");

        uint256 owedA = q.pendingCollateral(ATOM, a);
        uint256 owedB = q.pendingCollateral(ATOM, b);
        uint256 owedC = q.pendingCollateral(ATOM, c);
        uint256 owedD = q.pendingCollateral(ATOM, d);
        assertGt(owedA, 0, "every record is owed something");
        assertEq(owedA + owedB + owedC + owedD, 1e15, "the four shares are the whole draw");

        uint256 balBefore = coll.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 paid = q.claimLiquidations(ATOM, _u2(a, d));

        // EXACTLY ONCE: the sum of the two claimed shares, no more and no less.
        assertEq(paid, owedA + owedD, "the two claimed ids pay their own shares, exactly once");
        assertEq(coll.balanceOf(ALICE) - balBefore, owedA + owedD, "...and that is what moved");

        // Survivors: `b` and `c` untouched and correctly re-keyed. After a's pop
        // the tail `d` sits at index 0; after d's pop the new tail `c` does.
        assertFalse(q.getBidLoc(ATOM, a).exists, "a is gone");
        assertFalse(q.getBidLoc(ATOM, d).exists, "d is gone");
        assertEq(q.getBidLoc(ATOM, c).indexPlusOne, 1, "c was moved into index 0 by d's pop");
        assertEq(q.getBidLoc(ATOM, b).indexPlusOne, 2, "b never moved");
        (,,,,, uint256 raw,) = q.getSlot(ATOM, 1);
        assertEq(raw, 2, "two records left");
        assertEq(q.pendingCollateral(ATOM, b), owedB, "b's share is untouched");
        assertEq(q.pendingCollateral(ATOM, c), owedC, "c's share is untouched");
        (activeMask,) = q.tierMasks(ATOM);
        assertEq((activeMask >> 1) & 1, 0, "dead records never hold the bit open");
        assertEq((activeMask >> 1) & 1, _expectActiveBit(ATOM, 1), "mask matches the live-set predicate");

        // ...and they still pay, in a second multi-id call, with the array now
        // holding them in swapped positions.
        balBefore = coll.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 rest = q.claimLiquidations(ATOM, _u2(b, c));
        assertEq(rest, owedB + owedC, "the survivors pay their own shares");
        assertEq(coll.balanceOf(ALICE) - balBefore, owedB + owedC, "...and that is what moved");
        (,,,,, raw,) = q.getSlot(ATOM, 1);
        assertEq(raw, 0, "the array is empty");
        assertEq(q.liveBidCount(ATOM, 1), 0);
        // (c) LAST dead record of a tier that took NO new bid -> bit CLEAR.
        (activeMask,) = q.tierMasks(ATOM);
        assertEq(activeMask & (1 << 1), 0, "empty tier, no live bid: bit clear");
        assertEq(_expectActiveBit(ATOM, 1), 0, "...matching the eager predicate");
    }


    // -----------------------------------------------------------------
    // CL-4 regression tests — Track CL-2 row #16 / row #17 + named-but-
    // missing tests from `specs/verbose/01-credit-core.md` §5 LiqQueue
    // section. Each test corresponds to a marker in §5; the test name
    // shows up in the right-hand column post-CL-4.
    // -----------------------------------------------------------------

    // LQ-D-02 / Finding #2 (§5 row 1144).
    //
    // BUG: legacy `liquidate` pulled `sentAmount` of the collateral ERC20
    // from `msg.sender`. The LE-side prefund (M1-LE-1) made the pull
    // double-source the same collateral; the fix is: the queue VERIFIES
    // its own balance covers `sentAmount` and reverts (`ZeroAmount()`)
    // if the engine forgot to pre-send.
    //
    // SHAPE: register a queue for an asset that has NEVER been minted to
    // the queue. Calling `liquidate(...)` with any non-zero `sentAmount`
    // must trip the balance-check guard at LiqQueue.sol:633.
    function test_LiqQueue_RequiresPrefunded() public {
        // Deploy a FRESH collateral token whose total queue balance is 0.
        MembraneToken coll2 = new MembraneToken("ATOM2", "ATOM2", OWNER);
        bytes32 ATOM2 = bytes32("uatom2");
        vm.prank(OWNER);
        q.addQueue(ATOM2, 5, 5_000_000, IERC20(address(coll2)));
        // Place a small bid so the slot has supply (otherwise the no-bids
        // early-exit path returns 0,0 without touching the balance check).
        vm.prank(ALICE);
        q.submitBid(ATOM2, 1, 100_000, address(0));
        // Pre-fund balance is exactly 0 — collToken.balanceOf(queue) = 0,
        // sentAmount = 1 wei > 0, so the M1-LE-1 guard fires. N4: the guard is
        // now the RELAY into `LiquidationEscrow` rather than a balance read, so
        // it reverts inside the ERC20 instead of with `ZeroAmount` — a strictly
        // stronger check (it can only pass if the collateral really moved).
        assertEq(coll2.balanceOf(address(q)), 0);
        vm.prank(POSITIONS);
        vm.expectRevert(
            abi.encodeWithSignature("ERC20InsufficientBalance(address,uint256,uint256)", address(q), 0, 1)
        );
        q.liquidate(ATOM2, 100_000, 1, address(0));
    }

    // LQ-D-14 / M1-LE-1 (§5 row 1150).
    //
    // BUG: prior code path called `pull(msg.sender, this, sentAmount)`
    // inside `liquidate`. The FIX removes the pull — the queue consumes
    // from its existing balance only. This test proves the queue does
    // NOT touch `msg.sender`'s balance or allowance during liquidate.
    //
    // SHAPE: pre-fund the queue with exactly the `sentAmount` worth of
    // a FRESH collateral asset. POSITIONS holds a separate balance but
    // grants NO approval to the queue. If the queue still tried to pull
    // it would revert in safeTransferFrom; instead the call succeeds
    // and POSITIONS' balance is untouched.
    function test_LiqQueue_DoesNotDoublePull() public {
        MembraneToken coll2 = new MembraneToken("ATOM2", "ATOM2", OWNER);
        bytes32 ATOM2 = bytes32("uatom2");
        // Cache the role selector OUTSIDE the prank — view reads consume
        // the next-call prank in Foundry.
        bytes32 minterRole = coll2.MINTER_ROLE();
        vm.prank(OWNER);
        coll2.grantRole(minterRole, OWNER);
        vm.prank(OWNER);
        q.addQueue(ATOM2, 5, 5_000_000, IERC20(address(coll2)));
        // Bid placed.
        vm.prank(ALICE);
        q.submitBid(ATOM2, 1, 100_000, address(0));
        // Pre-fund the queue with exactly sentAmount = 1e18.
        vm.prank(OWNER);
        coll2.mint(address(q), 1e18);
        // Mint a SEPARATE balance to POSITIONS and grant ZERO approval.
        // If the queue tried to pull, safeTransferFrom would revert.
        vm.prank(OWNER);
        coll2.mint(POSITIONS, 5e18);
        uint256 posBalBefore = coll2.balanceOf(POSITIONS);
        assertEq(coll2.allowance(POSITIONS, address(q)), 0, "no approval");
        // Call liquidate. Queue must consume from its own 1e18 balance.
        vm.prank(POSITIONS);
        (uint256 sold, uint256 received) = q.liquidate(ATOM2, 100_000, 1e18, address(0));
        // Sanity: consumed the bid.
        assertEq(received, 100_000);
        assertEq(sold, 1e18);
        // POSITIONS' balance unchanged — the queue never pulled.
        assertEq(coll2.balanceOf(POSITIONS), posBalBefore, "msg.sender debited");
        // Allowance still zero (would have been irrelevant either way,
        // but proves no approval was ever needed).
        assertEq(coll2.allowance(POSITIONS, address(q)), 0);
        // PROPOSAL D15: the drain no longer migrates to the aggregate; the
        // queue's pre-funded 1e18 is owed to ALICE on her own bid record.
        assertEq(q.claimableCollateral(ATOM2, ALICE), 0, "D15: aggregate is write-never");
        assertEq(q.pendingCollateral(ATOM2, 1), 1e18, "owed on ALICE's bid record");
    }

    // Finding #5 (§5 row 1152) — named `test_ClaimLiquidations_RejectsDuplicates`
    // in the spec but the named test does not exist; CL-2 row left it as a
    // bare citation. Asserts the strictly-increasing-bidIds gate at
    // LiqQueue.sol:767 — duplicate or non-increasing ids revert with
    // `BidIdsNotStrictlyIncreasing()`.
    function test_ClaimLiquidations_RejectsDuplicates() public {
        _addQueue();
        // Place two bids so the ids array has live targets.
        vm.prank(ALICE);
        uint256 id1 = q.submitBid(ATOM, 1, 100_000, address(0));
        vm.prank(ALICE);
        uint256 id2 = q.submitBid(ATOM, 2, 100_000, address(0));
        // Duplicate id at index 1 (id1, id1) — must revert.
        uint256[] memory dup = new uint256[](2);
        dup[0] = id1;
        dup[1] = id1;
        vm.prank(ALICE);
        vm.expectRevert(LiqQueue.BidIdsNotStrictlyIncreasing.selector);
        q.claimLiquidations(ATOM, dup);
        // Out-of-order (id2, id1) — also reverts.
        uint256[] memory unsorted = new uint256[](2);
        unsorted[0] = id2;
        unsorted[1] = id1;
        vm.prank(ALICE);
        vm.expectRevert(LiqQueue.BidIdsNotStrictlyIncreasing.selector);
        q.claimLiquidations(ATOM, unsorted);
        // Strictly-increasing succeeds (no pending → returns 0).
        uint256[] memory ok = new uint256[](2);
        ok[0] = id1;
        ok[1] = id2;
        vm.prank(ALICE);
        uint256 paid = q.claimLiquidations(ATOM, ok);
        assertEq(paid, 0);
    }

    // LQ-D-04 (§5 row 1146) — named `test_RetractBid_RejectsDustResidue`
    // in the spec but the named test does not exist. Asserts the dust-
    // residue gate at LiqQueue.sol:557 — partial retract leaving
    // 0 < residue < minimumBid reverts with `InvalidWithdrawal`.
    function test_RetractBid_RejectsDustResidue() public {
        _addQueue();
        // minimumBid = 1_000 per setUp. Bid 1_500; retract 1_000 → residue
        // 500 < 1_000 → revert. Caller must either retract less (leaving
        // residue >= 1_000) or retract in full.
        vm.prank(ALICE);
        uint256 id = q.submitBid(ATOM, 1, 1_500, address(0));
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(LiqQueue.InvalidWithdrawal.selector, uint256(500), uint256(1_000))
        );
        q.retractBid(ATOM, id, 1_000);
        // Retract leaving residue == minimumBid succeeds (boundary).
        vm.prank(ALICE);
        uint256 r = q.retractBid(ATOM, id, 500);
        assertEq(r, 500);
        // Residue 1_000 still in the bid.
        (uint256 total,,,,,,) = q.getSlot(ATOM, 1);
        assertEq(total, 1_000);
    }

    // -----------------------------------------------------------------
    // CL-5 regression tests — close the three named-but-missing tests
    // CL-4 flagged in `specs/verbose/01-credit-core.md` §5 LiqQueue.sol:
    //   - LQ-D-01 (row 1143): `test_DrainSlot_PreservesPending`
    //   - LQ-D-03 (row 1145): `test_WaitingBids_PromoteOnLiquidate`
    //   - LQ-D-08 / Finding #16 (row 1148): `test_SubmitBid_RejectsBelowMinimum`
    //
    // Each test pins the named §5 invariant directly so a future regression
    // is caught at the named-test granularity, not by an unrelated suite-
    // wide failure.
    // -----------------------------------------------------------------

    // LQ-D-01 / Finding #1 (§5 row 1143).
    //
    // SPEC: when a slot is fully drained, the per-bidder pending collateral
    // claim is preserved across the drain via the
    // `claimableCollateral[asset][bidder]` aggregate (M1-LQ-1 fix). The
    // drain must (a) pre-accrue each bid's share, (b) migrate the pre-drain
    // pending into the aggregate, (c) pop the bid records out of
    // `s.bids[]` + `bidIndex` (so future liquidations don't walk dead bids).
    //
    // BUG (legacy): pre-CL-1 `_drainSlot` deleted both the record and the
    // index; the bidder lost the accrued collateral.
    //
    // SHAPE: place a single bid, fully drain by passing maxAmount equal to
    // the bid principal, then assert the aggregate is exactly the
    // `sentAmount` of the drain (single-bidder slot ⇒ 100% share) and that
    // a subsequent `claimLiquidations` returns the same value.
    function test_DrainSlot_PreservesPending() public {
        _addQueue();
        // Single bid in slot 1 — ALICE owns the entire slot supply.
        vm.prank(ALICE);
        uint256 aliceId = q.submitBid(ATOM, 1, 100_000, address(0));
        // Pre-drain: aggregate is zero, bid is live.
        assertEq(q.claimableCollateral(ATOM, ALICE), 0, "pre-drain aggregate");
        assertTrue(q.getBidLoc(ATOM, aliceId).exists, "bid exists pre-drain");
        // Drain: maxAmount = 100k (exactly the bid principal) → drain branch.
        // sentAmount = 1e18 collateral → ALICE's share is 100% of 1e18.
        vm.prank(POSITIONS);
        (uint256 sold, uint256 received) = q.liquidate(ATOM, 100_000, 1e18, address(0));
        assertEq(received, 100_000);
        assertEq(sold, 1e18);
        // Post-drain, PROPOSAL D15: the record + index SURVIVE as a dead
        // old-epoch entry and carry the full pre-drain share themselves. The
        // property this test exists for — that a drain never loses a bidder's
        // accrued collateral — is unchanged; only the ledger it lands on moved.
        assertTrue(q.getBidLoc(ATOM, aliceId).exists, "D15: bid index survives the drain");
        (,,,,, uint256 nb,) = q.getSlot(ATOM, 1);
        assertEq(nb, 1, "D15: dead record survives the drain");
        assertEq(q.getActiveBidLive(ATOM, 1, 0), 0, "dead record is worth no principal");
        assertEq(q.claimableCollateral(ATOM, ALICE), 0, "D15: aggregate is write-never");
        assertEq(q.pendingCollateral(ATOM, aliceId), 1e18, "record == pre-drain pending");
        // The claim goes by id and delivers the exact pre-drain pending.
        uint256 balBefore = coll.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 paid = q.claimLiquidations(ATOM, _u1(aliceId));
        assertEq(paid, 1e18, "claim returns the full pre-drain share");
        assertEq(coll.balanceOf(ALICE) - balBefore, 1e18, "ALICE received pre-drain share");
        // D15 LAZY COMPACTION: popped by the claim, so this is the
        // `!loc.exists` early return, not a zeroed field.
        assertEq(q.pendingCollateral(ATOM, aliceId), 0, "record pays out and is compacted away");
        assertFalse(q.getBidLoc(ATOM, aliceId).exists, "D15 compaction: claim popped it");
    }

    // LQ-D-03 (§5 row 1145).
    //
    // SPEC: `_processWaitingBids` lazy-promotes waiting bids to active at
    // the head of every `liquidate(...)` slot walk. Promotion fires when
    // either (a) the bid's `waitEnd` has elapsed OR (b) the slot's
    // `totalBidAmount <= q.bidThreshold` (capacityAvailable). The bid's
    // `waitEnd` is zeroed and `waiting` flag flipped to false; its index
    // moves from `s.waitingBids[]` into `s.bids[]`.
    //
    // SHAPE: fill the slot active list ABOVE `bidThreshold` (so the
    // `capacityAvailable` predicate is false), park a second bid in
    // waiting with `waitEnd` in the future. First call liquidate while
    // BOTH predicates are still false — promotion must NOT fire (negative
    // branch). Then `vm.warp` past `waitEnd` and re-call — promotion fires
    // (waitElapsed branch).
    function test_WaitingBids_PromoteOnLiquidate() public {
        _addQueue();
        // Active fill in slot 1 ABOVE bidThreshold (5_000_000). submitBid's
        // `fitsActive` predicate is `slot.total + amount < threshold + minBid`
        // ⇒ 5_000_999 active is the maximum that still lands as active.
        vm.prank(ALICE);
        uint256 activeId = q.submitBid(ATOM, 1, 5_000_999, address(0));
        // Slot-1 total (5_000_999) > bidThreshold (5_000_000) so BOB's bid
        // is parked in waiting.
        vm.prank(BOB);
        uint256 waitId = q.submitBid(ATOM, 1, 2_000_000, address(0));
        LiqQueue.BidLoc memory locPre = q.getBidLoc(ATOM, waitId);
        assertTrue(locPre.waiting, "waiting pre-liquidate");
        LiqQueue.Bid memory wbPre = q.getWaitingBid(ATOM, 1, 0);
        assertGt(wbPre.waitEnd, block.timestamp, "waitEnd in future");
        assertTrue(wbPre.waiting, "waiting flag pre");
        // Independent consumption supply at premium 0 (consumed first by the
        // ascending-walk in `liquidate`; slot-1 stays untouched while head-
        // of-walk promotion still runs across every premium).
        vm.prank(CAROL);
        uint256 consumeId = q.submitBid(ATOM, 0, 1_000, address(0));
        // ---- Negative branch ----
        // BOTH `_processWaitingBids` predicates false: slot.total (5_000_999)
        // > threshold (5M) AND waitEnd > block.timestamp. The head-of-walk
        // promotion runs for every premium but BOB's bid stays in waiting.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 1_000, 1e10, address(0));
        // Slot-0 consumed CAROL's bid (full drain). Slot-1 untouched; BOB
        // still in waiting; waitEnd still in future.
        // PROPOSAL D15: the drained slot-0 bid survives as a dead record until
        // CAROL acts; the property under test here is BOB's waiting bid.
        assertTrue(q.getBidLoc(ATOM, consumeId).exists, "D15: drained record survives");
        assertEq(q.getActiveBidLive(ATOM, 0, 0), 0, "slot-0 bid drained to zero principal");
        LiqQueue.BidLoc memory locMid = q.getBidLoc(ATOM, waitId);
        assertTrue(locMid.waiting, "still waiting (waitEnd not elapsed, no capacity)");
        (uint256 slot1TotalMid,,,,, , uint256 waitingMid) = q.getSlot(ATOM, 1);
        assertEq(waitingMid, 1, "waiting list unchanged");
        assertEq(slot1TotalMid, 5_000_999, "slot-1 active total untouched");
        // ---- Positive branch (waitElapsed) ----
        // Warp past the waiting period. The waitElapsed predicate fires
        // even with slot-1 still above threshold.
        vm.warp(uint256(wbPre.waitEnd) + 1);
        // Fresh consumption supply at premium 0.
        vm.prank(CAROL);
        q.submitBid(ATOM, 0, 1_000, address(0));
        assertTrue(q.getBidLoc(ATOM, activeId).exists, "active bid still in place");
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 1_000, 1e10, address(0));
        // BOB's waiting bid is now active in slot 1.
        LiqQueue.BidLoc memory locPost = q.getBidLoc(ATOM, waitId);
        assertFalse(locPost.waiting, "promoted: waiting flag false");
        assertEq(locPost.premium, 1, "still slot 1");
        (uint256 total,,,,, uint256 activeBids, uint256 waitingBids) = q.getSlot(ATOM, 1);
        assertEq(waitingBids, 0, "waitingBids[] empty after promotion");
        // Slot-1 had ALICE active + BOB promoted → 2 active records.
        assertEq(activeBids, 2, "promoted into bids[]");
        // totalBidAmount = ALICE 5_000_999 + BOB promoted 2_000_000 (no
        // consumption touched slot 1).
        assertEq(total, 5_000_999 + 2_000_000, "totalBidAmount += promoted principal");
        // Bid record now active: waitEnd == 0, waiting == false. ALICE was
        // pushed first, so BOB lands at index 1.
        LiqQueue.Bid memory wbPost = q.getActiveBid(ATOM, 1, 1);
        assertEq(wbPost.id, waitId, "same bid id");
        assertEq(wbPost.waitEnd, 0, "waitEnd zeroed on promote");
        assertFalse(wbPost.waiting, "waiting flag flipped");
        assertEq(wbPost.amount, 2_000_000, "principal preserved across promotion");
    }

    // -----------------------------------------------------------------
    // STREAM5 — Rust-parity compute-on-read tests
    //
    // Each test below pins a property of the Rust-port `_partialDraw`
    // O(1) flow + `calculateRemainingBid` + two-portion claim recovery
    // (`_calculateLiquidatedCollateral`). Source-of-truth Rust citations
    // are inline. Closes CL-5 + LQ-D-12 deferred items.
    // -----------------------------------------------------------------

    // STREAM5 / CL-5: `_partialDraw` is O(1) regardless of bid count.
    //
    // Rust ref: bid.rs:591-680. The Rust `execute_pool_liquidation` does
    // NOT iterate over bids; it only updates the slot snapshots. The
    // Solidity port must match — assertion is that the gas delta between
    // 5 bids and 100 bids is bounded (eager-walk path was O(N) and would
    // bloat with bid count).
    function test_PartialDraw_O1_NoIterationCost() public {
        _addQueue();
        // Helper: measure gas of a partial draw over N bids of 5_000 each.
        // First with 5 bids, then with 100 bids; gas should be ~constant.
        uint256 gas5 = _measurePartialDrawGas(5, 5_000);
        uint256 gas100 = _measurePartialDrawGas(100, 5_000);
        // Per-call overhead is dominated by slot-snapshot writes,
        // event emission, and invariant checks; the bid count contributes
        // O(1). Allow a generous 200k delta to cover keccak/SLOAD jitter
        // and the bigger `wantTotal=N*5_000` calldata footprint, while
        // still being far below the >1M gas regression that the prior
        // eager walk introduced at 100 bids.
        if (gas100 > gas5) {
            assertLt(gas100 - gas5, 200_000, "partial draw must be O(1) in bid count");
        }
    }

    function _measurePartialDrawGas(uint256 nBids, uint256 perBid) internal returns (uint256 gasUsed) {
        // Disjoint asset key per call so the second measurement starts
        // from a fresh slot.
        bytes32 asset = keccak256(abi.encode("stream5-", nBids));
        MembraneToken c = new MembraneToken("CC", "CC", OWNER);
        // Cache the role selector OUTSIDE the prank block — view reads
        // consume the next-call prank in Foundry.
        bytes32 minterRole = c.MINTER_ROLE();
        vm.startPrank(OWNER);
        c.grantRole(minterRole, OWNER);
        c.mint(address(q), 1e30);
        q.addQueue(asset, 5, 5_000_000, IERC20(address(c)));
        vm.stopPrank();
        // The `cdt.mint(...)` call requires the MINTER role on CDT, which
        // OWNER holds per the test setUp. Submit N bids of `perBid` each
        // at premium 1 — these all land active because we sized them
        // well under the queue's bidThreshold (5_000_000).
        for (uint256 i = 0; i < nBids; ++i) {
            address u = address(uint160(0xC0DE0000 + i));
            vm.prank(OWNER);
            cdt.mint(u, perBid * 2);
            vm.prank(u);
            cdt.approve(address(esc), type(uint256).max);
            vm.prank(u);
            q.submitBid(asset, 1, perBid, address(0));
        }
        uint256 total = nBids * perBid;
        // Consume 50% so the partial-draw branch is taken (cdtToConsume < total).
        uint256 consume = total / 2;
        vm.prank(POSITIONS);
        uint256 gBefore = gasleft();
        q.liquidate(asset, consume, 1e18, address(0));
        gasUsed = gBefore - gasleft();
    }

    // STREAM5 / CL-5: compute-on-read live amounts match the eager
    // scaling the prior implementation would have produced.
    //
    // Rust ref: bid.rs:862-913. `calculate_remaining_bid` returns
    // `b.amount * P_now / P_snap` in the same-scale path. The bid record
    // is left STALE post-draw (b.amount unchanged); only the live read
    // diverges. Compose two partial draws: 30% then 50% of the remaining.
    function test_PartialDraw_LiveAmountsMatchEagerScaling() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 aliceId = q.submitBid(ATOM, 1, 1_000_000, address(0));
        // Slot total = 1_000_000. Partial draw consuming 300_000 (30%).
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 300_000, 1e17, address(0));
        // After 30% draw: live principal = 700_000.
        LiqQueue.BidLoc memory loc = q.getBidLoc(ATOM, aliceId);
        assertTrue(loc.exists, "bid still live");
        uint256 live1 = q.getActiveBidLive(ATOM, loc.premium, loc.indexPlusOne - 1);
        assertEq(live1, 700_000, "live principal after 30% draw");
        // Raw `b.amount` is STILL the snapshot principal (Rust parity).
        LiqQueue.Bid memory raw = q.getActiveBid(ATOM, loc.premium, loc.indexPlusOne - 1);
        assertEq(raw.amount, 1_000_000, "bid.amount stays at snapshot principal");
        // Second partial draw: consume 50% of the slot total (now 700_000)
        // → live should be 350_000.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 350_000, 1e17, address(0));
        uint256 live2 = q.getActiveBidLive(ATOM, loc.premium, loc.indexPlusOne - 1);
        assertEq(live2, 350_000, "live principal after second 50% draw");
    }

    // STREAM5 / LQ-D-12: cross-epoch claim recovery via two-portion math.
    //
    // Rust ref: bid.rs:785-821 + bid.rs:651-658. When a slot is drained
    // (full empty → epoch++), a bidder still pointing at the OLD epoch
    // recovers their share of the closing sum via
    // `epoch_scale_sum[(old_epoch, old_scale)]`. The Solidity port stores
    // this on every consumption — pre-drain `claimableCollateral` should
    // exactly match the drain's allocated collateral (single-bidder slot
    // → 100% share).
    function test_LQ_D_12_TwoPortionClaim_AcrossEpoch() public {
        _addQueue();
        vm.prank(ALICE);
        uint256 aliceId = q.submitBid(ATOM, 1, 500_000, address(0));
        // Pre-drain: epochScaleSum is unset for (asset, premium=1, e=0, s=0).
        // Single bidder → drain the slot fully.
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 500_000, 1e18, address(0));
        // PROPOSAL D15: no aggregate; the two-portion recovery now runs on the
        // SURVIVING dead record, reading the closing `epochScaleSum[(e, s)]` the
        // fold wrote. That is precisely the cross-epoch path LQ-D-12 is about,
        // so this test now exercises it more directly than it used to.
        assertEq(q.claimableCollateral(ATOM, ALICE), 0, "D15: aggregate is write-never");
        assertTrue(q.getBidLoc(ATOM, aliceId).exists, "D15: record survives the drain");
        assertEq(q.getActiveBidLive(ATOM, 1, 0), 0, "cross-epoch read gives zero principal");
        assertEq(q.pendingCollateral(ATOM, aliceId), 1e18, "two-portion cross-epoch share");
        uint256 balBefore = coll.balanceOf(ALICE);
        vm.prank(ALICE);
        uint256 paid = q.claimLiquidations(ATOM, _u1(aliceId));
        assertEq(paid, 1e18, "two-portion path resolves to drain share");
        assertEq(coll.balanceOf(ALICE) - balBefore, 1e18);
        // epochScaleSum for the closed epoch was persisted at the drain.
        // We can't directly read the key without recomputing, but the
        // aggregate's correctness implies the snapshot was usable.
    }

    // STREAM5 / LQ-D-12: scale-bump path is exercised on long-lived slots.
    //
    // Rust ref: bid.rs:672-680. When `s.productSnapshot * (1 - q/d) < 1e9`,
    // the slot bumps `currentScale` and re-scales the product by 1e9
    // before applying the factor. The Solidity port mirrors this.
    //
    // We engineer the scale-bump with a single near-empty partial draw:
    // a 2e12-sized bid with residue 1 wei pushes newProduct = 1e18 * 1 /
    // 2e12 = 5e5, well below the 1e9 SCALE_FACTOR threshold. Post-bump
    // newProduct = (1e18 * 1e9) * 1 / 2e12 = 5e14, comfortably above 1e9.
    function test_LQ_D_12_ScaleBumpDuringPartialDraw() public {
        _addQueue();
        // 2e12-sized bid at premium 1; leaves residue of 1 wei after draw.
        vm.prank(ALICE);
        uint256 aliceId = q.submitBid(ATOM, 1, 2_000_000_000_000, address(0));
        // Drive remaining down to 1 wei.
        uint256 consume = 2_000_000_000_000 - 1;
        vm.prank(POSITIONS);
        q.liquidate(ATOM, consume, 1e18, address(0));
        (uint256 totalPost, uint256 prodPost,, , uint256 scalePost,,) = q.getSlot(ATOM, 1);
        assertEq(totalPost, 1, "slot residue = 1 wei");
        assertEq(scalePost, 1, "scale bumped on sub-1e9 product");
        // Post-bump product = (1e18 * 1e9) * 1 / 2e12 = 5e14.
        assertEq(prodPost, 500_000_000_000_000);
        assertGt(prodPost, q.SCALE_FACTOR(), "product above SCALE_FACTOR after bump");
        // Live read of ALICE's principal goes through the scale_diff == 1
        // branch (bid.rs:871-876): scaled = b.amount * P_now / P_snap,
        // remaining = scaled / SCALE_FACTOR.
        //   scaled  = 2e12 * 5e14 / 1e18 = 1_000
        //   live    = 1_000 / 1e9 = 0 (floored)
        // Two-portion math will recover the residue at claim time via
        // epochScaleSum entries written by `_partialDraw` (bid.rs:651-658).
        LiqQueue.BidLoc memory loc = q.getBidLoc(ATOM, aliceId);
        assertTrue(loc.exists, "bid survives partial draw");
        uint256 live = q.getActiveBidLive(ATOM, loc.premium, loc.indexPlusOne - 1);
        // With floor rounding through the scale_diff=1 path, the live read
        // can underestimate by up to SCALE_FACTOR-1 wei. The slot's
        // authoritative total is `totalPost`, so live ∈ [0, 1].
        assertLe(live, 1);
        // `pendingCollateral` is the load-bearing claim-time read; it must
        // be > 0 (ALICE earned a share of the 1e18 sentAmount).
        uint256 pending = q.pendingCollateral(ATOM, aliceId);
        assertGt(pending, 0, "two-portion claim recovers collateral across scale bump");
    }

    // STREAM5: partial draw consuming exactly the slot total triggers
    // the epoch-advance branch.
    //
    // Rust ref: bid.rs:662-667. When `expense_per_bid == Decimal::one()`
    // the slot's snapshots reset (P=1, S=0, scale=0, epoch++). The
    // Solidity port mirrors this inside `_partialDraw` as a defensive
    // port (the canonical `liquidate(...)` wrapper routes full-empty to
    // `_drainSlot`, so this branch is reached by symmetry only when a
    // caller hands `cdtToConsume == slotTotal` directly).
    function test_PartialDraw_EpochAdvanceOnFullEmpty() public {
        _addQueue();
        // Use the canonical `liquidate(...)` wrapper which routes full-
        // empty to `_drainSlot`. Verify post-empty state matches the
        // Rust epoch-advance semantics (P=1, S=0, epoch=1, scale=0).
        vm.prank(ALICE);
        q.submitBid(ATOM, 1, 100_000, address(0));
        (,uint256 prodPre,, uint256 epochPre, uint256 scalePre,,) = q.getSlot(ATOM, 1);
        assertEq(prodPre, 1e18);
        assertEq(epochPre, 0);
        assertEq(scalePre, 0);
        vm.prank(POSITIONS);
        q.liquidate(ATOM, 100_000, 1e18, address(0));
        (uint256 totalPost, uint256 prodPost, uint256 sumPost, uint256 epochPost, uint256 scalePost,,) = q.getSlot(ATOM, 1);
        assertEq(totalPost, 0, "slot fully drained");
        assertEq(prodPost, 1e18, "productSnapshot reset to 1.0");
        assertEq(sumPost, 0, "sumSnapshot reset to 0");
        assertEq(epochPost, 1, "epoch advanced");
        assertEq(scalePost, 0, "scale reset");
    }

    // LQ-D-08 / Finding #16 (§5 row 1148).
    //
    // SPEC: `submitBid` enforces `bidAmount >= config.minimumBid`. The
    // floor exists because pre-fix attackers could place 1-wei bids that
    // STILL claim a pro-rata share in `_partialDraw`, gas-griefing the
    // bid walk. The error is `BidTooSmall(amount, minimumBid)`.
    //
    // SHAPE: with `minimumBid = 1_000` (per setUp), 999-wei bid reverts;
    // boundary 1_000 succeeds; 999_999 succeeds.
    function test_SubmitBid_RejectsBelowMinimum() public {
        _addQueue();
        // bidAmount strictly below the configured floor → revert.
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(LiqQueue.BidTooSmall.selector, uint256(999), uint256(1_000))
        );
        q.submitBid(ATOM, 1, 999, address(0));
        // Boundary: bidAmount == minimumBid → succeeds.
        vm.prank(ALICE);
        uint256 idBoundary = q.submitBid(ATOM, 1, 1_000, address(0));
        assertTrue(q.getBidLoc(ATOM, idBoundary).exists, "boundary bid lands");
        // Comfortably above floor → succeeds.
        vm.prank(ALICE);
        uint256 idLarge = q.submitBid(ATOM, 1, 999_999, address(0));
        assertTrue(q.getBidLoc(ATOM, idLarge).exists, "large bid lands");
        // Sanity: zero amount still reverts via the prior ZeroAmount gate.
        vm.prank(ALICE);
        vm.expectRevert(LiqQueue.ZeroAmount.selector);
        q.submitBid(ATOM, 1, 0, address(0));
    }

    // =====================================================================
    // STRESS PORT — `product_stress_tests.rs` (membrane-core) Solidity port
    //
    // Mirrors `contracts/liq-queue/src/testing/product_stress_tests.rs:1-268`
    // which exercises the Liquity-style product/sum/scale arithmetic over 100
    // iterations of (submitBid → liquidate) and asserts that the aggregate
    // recovered collateral (`pendingLiquidatedCollateral` + retired bid
    // aggregate) drifts from the physically-consumed collateral by less than
    // the Rust TOLERANCE of 0.00001 (0.001%).
    //
    // Eight regimes are ported verbatim; two additional regimes scale the
    // iteration count to 1k and 10k to stress the O(1) compute-on-read flow
    // beyond the Rust-default 100. The Solidity port faces three caveats vs
    // the Rust source that we document inline:
    //
    //   1. `MAX_BID_THRESHOLD = 1e7` in LiqQueue.sol caps the active-bid
    //      threshold. Each iteration's bid lands in waiting; the lazy
    //      promotion path (LQ-D-03, `_processWaitingBids`) inside the next
    //      iteration's `liquidate(...)` head-of-walk activates it before the
    //      slot is walked. We size `maximumWaitingBids` per-test to absorb
    //      the per-iteration one-bid-in-flight (we use `iterations`).
    //   2. Asset price in 1e18 wad. The Rust `Decimal::percent(N)` maps to
    //      `N * 1e16` in 1e18 wad (e.g., `percent(2000) → 20e18`). The Rust
    //      test passes a `Decimal::percent(N)` directly to `Liquidate`'s
    //      `collateral_price` — the queue then computes
    //      `max_amount = collateral_amount × asset_price / credit_price`.
    //      The Solidity port pre-computes `maxAmount` in CDT for us.
    //   3. We aggregate `totalClaimed` across:
    //        a. Every active bid's `pendingCollateral(asset, bidId)` view —
    //           the canonical claim-time read which composes
    //           `b.pendingLiquidatedCollateral + _calculateLiquidatedCollateral`.
    //        b. The per-bidder `claimableCollateral[asset][bidder]` aggregate
    //           which `_drainSlot` (M1-LQ-1) populates as bids are popped.
    //      The Rust test only enumerates bids via `BidsByUser` — Solidity's
    //      direct `bidIndex` + drain-aggregate split is equivalent.
    //
    // Per the Rust file (line 264), the precision assertion is:
    //
    //   error = 1 - total_claimed / total_liquidated
    //   require(error < TOLERANCE)
    //
    // We mirror this with `(totalLiquidated - totalClaimed) × 1e18 /
    // totalLiquidated < toleranceWad` (toleranceWad = 1e13 → 0.001%).
    // =====================================================================

    /// @dev Stress-helper: ports the Rust `simulate_bids_with_2_liq_amounts`.
    ///      Deploys a fresh queue per regime so each regime's slot starts
    ///      from a known clean state. Cites `product_stress_tests.rs:145-267`.
    /// @param iterations  Number of (submitBid → liquidate) cycles.
    /// @param assetPriceWad  Collateral price as 1e18 wad. `Decimal::percent(N)`
    ///        ⇒ `N × 1e16`. E.g., `Decimal::percent(2000) = 20.00 → 20e18`.
    /// @param bidAmount  CDT principal per bid (raw int — 6-dec parity with Rust).
    /// @param liqAmount1 Collateral amount on even-indexed iterations.
    /// @param liqAmount2 Collateral amount on odd-indexed iterations.
    /// @param toleranceWad  Max allowed drift between `totalClaimed` and
    ///        `totalLiquidated` as a fraction in 1e18 wad. Rust's 0.00001 →
    ///        `1e13`.
    /// @param measureGas  When true, asserts every iteration's `liquidate`
    ///        call stays under `MAX_LIQUIDATE_GAS` (a tight O(1) bound).
    function _simulateBidsWith2LiqAmounts(
        uint256 iterations,
        uint256 assetPriceWad,
        uint256 bidAmount,
        uint256 liqAmount1,
        uint256 liqAmount2,
        uint256 toleranceWad,
        bool measureGas
    ) internal {
        // [STEP 1: deploy a fresh queue tailored to the regime.
        //          - `maximumWaitingBids` sized to absorb the per-iteration
        //            one-bid-in-flight (each new bid lands waiting until the
        //            next liquidate's lazy promotion fires).
        //          - `minimumBid` is 1 (lowest possible non-zero floor); the
        //            Rust `bid_threshold = 1e13` cannot be reached because
        //            the Solidity port caps `MAX_BID_THRESHOLD = 1e7`. We use
        //            the maximum allowed threshold; the waiting/promotion
        //            machinery handles the gap (see contract note at
        //            LiqQueue.sol:95-100).]
        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: POSITIONS,
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1,
            // +4 padding to absorb in-flight transitions across promotion.
            maximumWaitingBids: iterations + 4
        });
        LiquidationEscrow escS = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue qs = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), cfg, address(escS));
        escS.setQueue(address(qs));
        vm.prank(OWNER);
        qs.initialize(POSITIONS);
        // Mint+approve CDT for the burner role of the fresh queue.
        bytes32 burnerRole = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(burnerRole, address(qs));
        vm.prank(OWNER);
        cdt.grantRole(burnerRole, address(escS));
        // [/STEP 1]

        // [STEP 2: collateral wiring. A fresh ERC20 keeps the queue's pre-fund
        //          balance isolated from the suite-wide `coll` token; this
        //          contains state pollution across stress regimes.]
        MembraneToken sColl = new MembraneToken("SCOLL", "SCOLL", OWNER);
        bytes32 sCollMinter = sColl.MINTER_ROLE();
        vm.prank(OWNER);
        sColl.grantRole(sCollMinter, OWNER);
        // Pre-fund the queue with collateral big enough for every iteration's
        // `sentAmount` (M1-LE-1 / LQ-D-02). Generous over-fund — refunds via
        // step 6 of `liquidate` send unused residue back to msg.sender.
        uint256 maxLiqPerIter = liqAmount1 > liqAmount2 ? liqAmount1 : liqAmount2;
        uint256 collMint = (iterations + 1) * maxLiqPerIter * 2;
        vm.prank(OWNER);
        sColl.mint(address(qs), collMint);
        // Register the queue. `MAX_BID_THRESHOLD = 1e7` per LiqQueue.sol:100.
        // Use the maximum to minimise the number of new bids that land
        // waiting (regimes with bidAmount ≤ 1e7 land directly active on the
        // first iteration; bigger regimes promote via the lazy head-of-walk).
        bytes32 sAsset = keccak256(abi.encode("stress-", iterations, assetPriceWad, bidAmount));
        // Cache the view OUTSIDE the prank — Foundry consumes the next-call
        // prank on view reads too (see `test_LiqQueue_DoesNotDoublePull` for
        // the same pattern with `MINTER_ROLE`).
        uint256 maxThreshold = qs.MAX_BID_THRESHOLD();
        vm.prank(OWNER);
        qs.addQueue(sAsset, 10, maxThreshold, IERC20(address(sColl)));
        // [/STEP 2]

        // [STEP 3: mint CDT for the single bidder (ALICE — single-bidder
        //          regime, mirroring Rust's `owner0000`). Approve the fresh
        //          queue. Total CDT needed: `iterations * bidAmount`. The
        //          OWNER MINTER_ROLE was granted in `setUp`.]
        uint256 cdtNeeded = iterations * bidAmount + 1;
        vm.prank(OWNER);
        cdt.mint(ALICE, cdtNeeded);
        // Cache the view OUTSIDE the prank — Foundry consumes the next-call
        // prank on view reads too.
        address qsEscrow = address(qs.escrow());
        vm.prank(ALICE);
        cdt.approve(qsEscrow, type(uint256).max);
        // [/STEP 3]

        // [STEP 4: the (submitBid → liquidate) loop.
        //          Mirrors `product_stress_tests.rs:161-224`.]
        uint256 totalLiquidated;
        for (uint256 i = 0; i < iterations; ++i) {
            // 4.a — submit at premium 0 (mirrors Rust). Each bid has a fresh
            //       bid id (1..iterations). When bid > threshold, the bid
            //       lands waiting and the NEXT liquidate's head-of-walk
            //       promotes it (LQ-D-03).
            vm.prank(ALICE);
            qs.submitBid(sAsset, 0, bidAmount, address(0));

            // 4.b — alternating liquidations. `maxAmount` is the CDT cap
            //       implied by `liqAmount × assetPrice` (Rust passes raw
            //       Decimal price; the engine computes `maxAmount` from it).
            uint256 liqAmount = (i % 2 == 0) ? liqAmount1 : liqAmount2;
            uint256 maxAmount = OZMath_mulDiv(liqAmount, assetPriceWad, 1e18);
            // Sanity: avoid passing 0 into `liquidate` (regimes are sized
            //          so this never happens, but a defensive bound).
            if (maxAmount == 0) maxAmount = 1;

            vm.prank(POSITIONS);
            if (measureGas) {
                uint256 gBefore = gasleft();
                qs.liquidate(sAsset, maxAmount, liqAmount, address(0));
                uint256 gUsed = gBefore - gasleft();
                // O(1) bound: `_partialDraw` does not iterate `s.bids[]`
                // and `_processWaitingBids` only promotes the single bid in
                // flight. Generous ceiling accommodates token burn, event
                // emission, and the per-call invariant checks; an O(N)
                // regression at large bid count would blow past 1M gas
                // long before this bound.
                assertLt(gUsed, 600_000, "liquidate must be O(1) in bid count");
            } else {
                qs.liquidate(sAsset, maxAmount, liqAmount, address(0));
            }
            totalLiquidated += liqAmount;
        }
        // [/STEP 4]

        // [STEP 5: aggregate `totalClaimed`. Walks bid ids 1..iterations and
        //          adds the live `pendingCollateral` view. Drained bids
        //          (whose `bidIndex` was cleared) contribute via the
        //          `claimableCollateral` aggregate (M1-LQ-1).]
        uint256 totalClaimed;
        uint256 nextId = qs.getQueue(sAsset).currentBidId;
        for (uint256 bidId = 1; bidId < nextId; ++bidId) {
            // `pendingCollateral` returns 0 for cleared/waiting bidIndex —
            // safe to call across the full range.
            totalClaimed += qs.pendingCollateral(sAsset, bidId);
        }
        // Aggregate from drained bids.
        totalClaimed += qs.claimableCollateral(sAsset, ALICE);
        // [/STEP 5]

        // [STEP 6: precision assertions. Mirrors
        //          `product_stress_tests.rs:259-266`.
        //          The Rust file asserts `total_claimed < total_liquidated`
        //          BEFORE the relative-error check. Same here.]
        assertLe(totalClaimed, totalLiquidated, "claimed exceeds liquidated (impossible)");
        uint256 drift = totalLiquidated - totalClaimed;
        // `drift × 1e18 / totalLiquidated` is the error in 1e18 wad.
        uint256 errorWad = OZMath_mulDiv(drift, 1e18, totalLiquidated);
        assertLt(errorWad, toleranceWad, "precision drift exceeds tolerance");
        // [/STEP 6]
    }

    // -----------------------------------------------------------------
    // Regime 1 — `product_stress_tests.rs:23-32` (100 iters, 1M USD bids,
    //            asset price 20.00, tight alternating liquidations that
    //            constantly reset the product).
    // -----------------------------------------------------------------
    function test_StressRegime1_1MBids_20Price_TightAlt() public {
        _simulateBidsWith2LiqAmounts({
            iterations: 100,
            assetPriceWad: 20e18, // Decimal::percent(2000) = 20.00
            bidAmount: 1_000_000_000_000, // 1e12 (1M USD @ 6-dec)
            liqAmount1: 49_999_999_999,
            liqAmount2: 49_999_999_990,
            toleranceWad: 1e13, // 0.001%
            measureGas: false
        });
    }

    // -----------------------------------------------------------------
    // Regime 2 — `product_stress_tests.rs:34-44` (100 iters, 10 USD bids,
    //            asset price 20.00, tight flat liquidations).
    // -----------------------------------------------------------------
    function test_StressRegime2_10Bids_20Price_TightFlat() public {
        _simulateBidsWith2LiqAmounts({
            iterations: 100,
            assetPriceWad: 20e18,
            bidAmount: 10_000_000, // 1e7 (10 USD @ 6-dec)
            liqAmount1: 499_999,
            liqAmount2: 499_999,
            toleranceWad: 1e13,
            measureGas: false
        });
    }

    // -----------------------------------------------------------------
    // Regime 3 — `product_stress_tests.rs:47-58` (100 iters, 1M USD bids,
    //            asset price 10_000.00, high flat liquidations).
    // -----------------------------------------------------------------
    function test_StressRegime3_1MBids_10kPrice_HighFlat() public {
        _simulateBidsWith2LiqAmounts({
            iterations: 100,
            assetPriceWad: 10_000e18, // Decimal::percent(1_000_000) = 10000.00
            bidAmount: 1_000_000_000_000,
            liqAmount1: 99_999_999,
            liqAmount2: 99_999_999,
            toleranceWad: 1e13,
            measureGas: false
        });
    }

    // -----------------------------------------------------------------
    // Regime 4 — `product_stress_tests.rs:60-70` (100 iters, 10_001 USD bids,
    //            asset price 10_000.00, very high flat liquidations).
    // -----------------------------------------------------------------
    function test_StressRegime4_10kBids_10kPrice_HighFlat() public {
        _simulateBidsWith2LiqAmounts({
            iterations: 100,
            assetPriceWad: 10_000e18,
            bidAmount: 10_001_000_000, // 10001 USD @ 6-dec
            liqAmount1: 1_000_000,
            liqAmount2: 1_000_000,
            toleranceWad: 1e13,
            measureGas: false
        });
    }

    // -----------------------------------------------------------------
    // Regime 5 — `product_stress_tests.rs:74-84` (100 iters, 1M USD bids,
    //            asset price 50.00, alternating two-scale liquidations).
    // -----------------------------------------------------------------
    function test_StressRegime5_1MBids_50Price_TwoScaleAlt() public {
        _simulateBidsWith2LiqAmounts({
            iterations: 100,
            assetPriceWad: 50e18, // Decimal::percent(5000) = 50.00
            bidAmount: 1_000_000_000_000,
            liqAmount1: 19_999_999_999,
            liqAmount2: 19_900_000_000,
            toleranceWad: 1e13,
            measureGas: false
        });
    }

    // -----------------------------------------------------------------
    // Regime 6 — `product_stress_tests.rs:86-96` (100 iters, 100 USD bids,
    //            asset price 50.00, alternating two-scale liquidations).
    // -----------------------------------------------------------------
    function test_StressRegime6_100Bids_50Price_TwoScaleAlt() public {
        _simulateBidsWith2LiqAmounts({
            iterations: 100,
            assetPriceWad: 50e18,
            bidAmount: 100_000_000, // 1e8 (100 USD @ 6-dec)
            liqAmount1: 1_999_999,
            liqAmount2: 1_900_000,
            toleranceWad: 1e13,
            measureGas: false
        });
    }

    // -----------------------------------------------------------------
    // Regime 7 — `product_stress_tests.rs:99-109` (100 iters, 100k USD bids,
    //            asset price 100.00, very tight liquidations).
    // -----------------------------------------------------------------
    function test_StressRegime7_100kBids_100Price_TightFlat() public {
        _simulateBidsWith2LiqAmounts({
            iterations: 100,
            assetPriceWad: 100e18, // Decimal::percent(10000) = 100.00
            bidAmount: 100_000_000_000, // 1e11 (100k USD @ 6-dec)
            liqAmount1: 999_999_999,
            liqAmount2: 999_999_999,
            toleranceWad: 1e13,
            measureGas: false
        });
    }

    // -----------------------------------------------------------------
    // Regime 8 — `product_stress_tests.rs:112-122` (100 iters, 100k USD bids,
    //            asset price 0.10, very tight liquidations at tiny price).
    // -----------------------------------------------------------------
    function test_StressRegime8_100kBids_lowPrice_VeryTight() public {
        _simulateBidsWith2LiqAmounts({
            iterations: 100,
            assetPriceWad: 1e17, // Decimal::percent(10) = 0.10
            bidAmount: 100_000_000_000,
            liqAmount1: 999_999_999_900,
            liqAmount2: 999_999_999_999,
            toleranceWad: 1e13,
            measureGas: false
        });
    }

    // -----------------------------------------------------------------
    // Mega-scale: 1000 iters of regime 1's tight-alt profile. Exercises
    // the compute-on-read O(1) flow at 10× the Rust ceiling. The Rust
    // file caps at 100 iters; the user flagged 100 as not a meaningful
    // production scale, so this and the 10k regime below extend coverage.
    //
    // Gas budget is measured per call — the partial-draw helper is
    // O(1) in bid count, so per-iteration `liquidate` gas should stay
    // bounded as the bid set grows.
    // -----------------------------------------------------------------
    function test_StressMega_1000Iters_1MBids_TightAlt() public {
        _simulateBidsWith2LiqAmounts({
            iterations: 1_000,
            assetPriceWad: 20e18,
            bidAmount: 1_000_000_000_000,
            liqAmount1: 49_999_999_999,
            liqAmount2: 49_999_999_990,
            toleranceWad: 1e13,
            measureGas: true
        });
    }

    // -----------------------------------------------------------------
    // Ultra-scale: 10000 iters. The point: prove `_partialDraw` IS O(1)
    // at production scale (this is the queue depth a chain-wide cascade
    // could realistically see across multiple liquidations). The Rust
    // file does NOT have an equivalent — this is a Solidity-port-only
    // regime confirming the Stream5 invariant survives a 100× scale-up.
    //
    // NOTE: this regime consumes ~2.9e9 gas total, exceeding Foundry's
    //       prior default block_gas_limit of ~1e9. `foundry.toml` lifts
    //       the cap to 1e13 to accommodate the cumulative wall budget.
    //       Per-call `liquidate` gas is bounded by `measureGas: true`
    //       inside the helper which asserts each call stays ≤ 600k —
    //       that's the actual O(1) proof. The block_gas_limit bump
    //       only accommodates the 10k loop's cumulative cost.
    // -----------------------------------------------------------------
    function test_StressUltra_10000Iters_1MBids_TightAlt() public {
        _simulateBidsWith2LiqAmounts({
            iterations: 10_000,
            assetPriceWad: 20e18,
            bidAmount: 1_000_000_000_000,
            liqAmount1: 49_999_999_999,
            liqAmount2: 49_999_999_990,
            toleranceWad: 1e13,
            measureGas: true
        });
    }
}
