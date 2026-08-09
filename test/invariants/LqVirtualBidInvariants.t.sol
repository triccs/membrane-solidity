// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {LiqQueue} from "../../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../../contracts/LiquidationEscrow.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {LqProfileRegistry} from "../../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../../contracts/TranchePotAdapter.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MockCollateralI} from "./TransmuterInvariants.t.sol";

/// @title  LqVirtualBidHandler
/// @notice W6 Stage 3 (HP-49) gate handler. Drives the REAL LiqQueue + REAL
///         Transmuter + REAL LqProfileRegistry through random bid / election /
///         pot-drain / liquidation sequences, and records the ghosts the
///         LQ-native invariants below assert on.
///
///         The LiquidationQueue is far more delicate than the engine — it holds
///         other people's escrowed CDT and owes them collateral through Liquity
///         P/S snapshots — so the gate is: (a) bid conservation, (b) the
///         never-overstate seam extended into the queue, and (c) equal pro-rata
///         treatment of a native bid and a transmuter VIRTUAL bid sitting at the
///         SAME premium slot (the owner's requirement).
contract LqVirtualBidHandler is Test {
    LiqQueue internal immutable q;
    Transmuter internal immutable tr;
    LqProfileRegistry internal immutable registry;
    MembraneToken internal immutable cdt;
    MembraneToken internal immutable coll;
    address internal immutable owner;
    address internal immutable positions;

    bytes32 internal constant ATOM = bytes32("uatom");
    uint256 internal constant MAX_PREMIUM = 2;

    address[2] public bidders; // native, escrowed bidders
    address[2] public electors; // tranche depositors (junior / senior)

    uint256 public lastBidId;

    // --- ghosts -------------------------------------------------------
    /// @notice Σ CDT physically escrowed by `submitBid`.
    uint256 public escrowedIn;
    /// @notice Σ CDT refunded by `retractBid`.
    uint256 public retractedOut;
    /// @notice Σ CDT consumed across every slot (native + virtual legs).
    uint256 public consumedTotal;
    /// @notice Σ CDT the virtual (transmuter) leg contributed.
    uint256 public virtualFilledTotal;
    /// @notice Σ CDT measurably pulled out of the transmuter pot by fills.
    uint256 public potDrawnTotal;
    /// @notice Σ collateral delivered INTO the queue for liquidations.
    uint256 public collateralIn;
    /// @notice Σ collateral refunded to the caller as un-allocated residue.
    uint256 public collateralRefunded;

    /// @notice Ghost: fills where the virtual leg's collateral-per-CDT rate
    ///         DIFFERED from the native leg's rate in the SAME premium slot.
    uint256 public rateViolations;
    /// @notice Ghost: fills where the queue believed more CDT at a slot than
    ///         `escrowed + pot x 80%`.
    uint256 public overstateViolations;
    /// @notice Ghost: fills where the virtual leg consumed more than the live
    ///         never-overstate ceiling allowed.
    uint256 public clampViolations;
    /// @notice Count of liquidations that actually mixed a native and a virtual
    ///         bid in the same slot (coverage witness for `rateViolations`).
    uint256 public mixedFills;

    constructor(
        LiqQueue q_,
        Transmuter tr_,
        LqProfileRegistry registry_,
        MembraneToken cdt_,
        MembraneToken coll_,
        address owner_,
        address positions_
    ) {
        q = q_;
        tr = tr_;
        registry = registry_;
        cdt = cdt_;
        coll = coll_;
        owner = owner_;
        positions = positions_;

        bidders[0] = address(0xB1D1);
        bidders[1] = address(0xB1D2);
        electors[0] = address(0xE1E1); // junior
        electors[1] = address(0xE2E2); // senior

        vm.startPrank(owner);
        cdt.grantRole(cdt.MINTER_ROLE(), address(this));
        coll.grantRole(coll.MINTER_ROLE(), address(this));
        vm.stopPrank();

        // N4: bidders approve the ESCROW, which is what pulls the CDT.
        // Cached outside the prank — a view read consumes it.
        address escrowAddr = address(q.escrow());
        for (uint256 i = 0; i < bidders.length; ++i) {
            cdt.mint(bidders[i], 1e27);
            vm.prank(bidders[i]);
            cdt.approve(escrowAddr, type(uint256).max);
        }
    }

    function _bidder(uint256 seed) internal view returns (address) {
        return bidders[seed % bidders.length];
    }

    // -----------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------

    function submitBid(uint256 userSeed, uint256 premiumSeed, uint256 amount) external {
        amount = bound(amount, 1e18, 50e18);
        uint256 premium = bound(premiumSeed, 0, MAX_PREMIUM);
        address u = _bidder(userSeed);
        vm.prank(u);
        try q.submitBid(ATOM, premium, amount, address(0)) returns (uint256 id) {
            lastBidId = id;
            escrowedIn += amount;
        } catch {}
    }

    function retractBid(uint256 userSeed, uint256 idSeed, uint256 amount) external {
        if (lastBidId == 0) return;
        uint256 id = bound(idSeed, 1, lastBidId);
        amount = bound(amount, 0, 50e18);
        address u = _bidder(userSeed);
        vm.prank(u);
        try q.retractBid(ATOM, id, amount) returns (uint256 got) {
            retractedOut += got;
        } catch {}
    }

    function claim(uint256 userSeed, uint256 idSeed) external {
        if (lastBidId == 0) return;
        uint256 id = bound(idSeed, 1, lastBidId);
        address u = _bidder(userSeed);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(u);
        try q.claimLiquidations(ATOM, ids) returns (uint256) {} catch {}
    }

    /// @notice The transmuter depositors elect (or retract) LQ bid depth at a
    ///         tier of their choosing — that tier IS the queue's premium slot.
    function elect(uint256 whoSeed, uint256 tierSeed, uint256 amount, bool up) external {
        bool junior = whoSeed % 2 == 0;
        address u = electors[junior ? 0 : 1];
        uint256 tier = bound(tierSeed, 0, MAX_PREMIUM);
        amount = bound(amount, 1e18, 50e18);
        vm.prank(u);
        if (up) {
            try tr.toggleLqBid(ATOM, junior, ATOM, tier, amount) {} catch {}
        } else {
            try tr.untoggleLqBid(ATOM, junior, ATOM, tier, amount) {} catch {}
        }
    }

    /// @notice Deliberately seat a NATIVE bid and a transmuter ELECTION at the
    ///         SAME premium slot. Purely random `submitBid`/`elect` pairs collide
    ///         on a slot too rarely to make the same-rate invariant meaningful,
    ///         so this action manufactures the interesting state and lets the
    ///         rest of the fuzzer decide when and how deeply to consume it.
    function seatMixedSlot(uint256 premiumSeed, uint256 bidAmt, uint256 electAmt, bool junior) external {
        uint256 premium = bound(premiumSeed, 0, MAX_PREMIUM);
        bidAmt = bound(bidAmt, 1e18, 50e18);
        electAmt = bound(electAmt, 1e18, 50e18);

        address elector = electors[junior ? 0 : 1];
        vm.prank(elector);
        try tr.toggleLqBid(ATOM, junior, ATOM, premium, electAmt) {} catch {}

        vm.prank(bidders[0]);
        try q.submitBid(ATOM, premium, bidAmt, address(0)) returns (uint256 id) {
            lastBidId = id;
            escrowedIn += bidAmt;
        } catch {}
    }

    /// @notice The pot moves under the queue's feet (swaps / exits). The HP-51
    ///         clamp is re-queried at fill, so a drained pot must deflate the
    ///         fill rather than mint a phantom one.
    function movePot(uint256 amount, bool drain) external {
        amount = bound(amount, 1e18, 300e18);
        if (drain) {
            uint256 bal = cdt.balanceOf(address(tr));
            if (amount > bal) amount = bal;
            if (amount == 0) return;
            vm.prank(address(tr));
            cdt.transfer(address(0xDEAD), amount);
        } else {
            cdt.mint(address(tr), amount);
        }
    }

    /// @notice The engine's Step 3 + Step 4: deliver collateral into the queue,
    ///         then walk the slots.
    function liquidate(uint256 maxAmount, uint256 sentAmount) external {
        maxAmount = bound(maxAmount, 1e18, 5_000e18);
        sentAmount = bound(sentAmount, 1e18, 5_000e18);

        // Pre-fund exactly `sentAmount` (LiqQueue STEP 2 balance check).
        coll.mint(address(q), sentAmount);
        collateralIn += sentAmount;

        uint256 potBefore = cdt.balanceOf(address(tr));
        uint256 callerCollBefore = coll.balanceOf(positions);

        // Snapshot the believed depth per slot BEFORE the walk, so the
        // never-overstate check has an "advertised" number to test.
        uint256 ceiling = q.escrowedBidSupply(ATOM) + registry.potUsable();
        if (q.totalBidSupply(ATOM) > ceiling) overstateViolations++;
        uint256 clampBefore = registry.potUsable();

        vm.recordLogs();
        vm.prank(positions);
        try q.liquidate(ATOM, maxAmount, sentAmount, address(0)) returns (uint256, uint256) {
            _accountWalk(clampBefore);
        } catch {
            // Reverted walk: the collateral is still in the queue; unwind the
            // delivered ghost so conservation stays exact.
            collateralIn -= sentAmount;
            return;
        }

        potDrawnTotal += potBefore - cdt.balanceOf(address(tr));
        collateralRefunded += coll.balanceOf(positions) - callerCollBefore;
    }

    /// @notice A tranche depositor claims the collateral their OWN bid won —
    ///         the ordinary `claimLiquidations` path, exactly as a native bidder
    ///         uses it. (Bid ids are unknown to the fuzzer, so the aggregate
    ///         branch is exercised; per-bid claims are covered in the unit
    ///         suite.)
    function claimElector(uint256 whoSeed) external {
        address u = electors[whoSeed % electors.length];
        uint256[] memory none = new uint256[](0);
        vm.prank(u);
        try q.claimLiquidations(ATOM, none) returns (uint256) {} catch {}
    }

    /// @dev Read the walk's per-slot events and check the two per-slot
    ///      properties that only the event pair can witness.
    function _accountWalk(uint256 clampBefore) internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 slotTopic = keccak256("SlotConsumed(bytes32,uint256,uint256,uint256)");
        bytes32 virtTopic = keccak256("LqVirtualFilled(bytes32,uint256,uint256,uint256,uint256)");

        uint256 virtInWalk;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics[0] != slotTopic) continue;
            uint256 premium = uint256(logs[i].topics[2]);
            (uint256 slotCdt, uint256 slotColl) = abi.decode(logs[i].data, (uint256, uint256));
            consumedTotal += slotCdt;

            // Find this slot's virtual leg, if any.
            uint256 vFilled;
            uint256 vColl;
            for (uint256 j = 0; j < logs.length; ++j) {
                if (logs[j].topics[0] != virtTopic) continue;
                if (uint256(logs[j].topics[2]) != premium) continue;
                (, uint256 filled, uint256 c) = abi.decode(logs[j].data, (uint256, uint256, uint256));
                vFilled = filled;
                vColl = c;
            }
            if (vFilled == 0) continue;

            virtualFilledTotal += vFilled;
            virtInWalk += vFilled;

            uint256 nFilled = slotCdt - vFilled;
            uint256 nColl = slotColl - vColl;
            if (nFilled == 0) continue; // virtual-only slot: nothing to compare
            mixedFills++;

            // SAME PREMIUM => SAME RATE. Cross-multiplied to stay in integers:
            //   vColl / vFilled  ==  nColl / nFilled
            // The only admissible gap is the single floor-division applied when
            // the slot collateral was split, which is strictly < slotCdt.
            uint256 lhs = vColl * nFilled;
            uint256 rhs = nColl * vFilled;
            uint256 gap = lhs > rhs ? lhs - rhs : rhs - lhs;
            if (gap > slotCdt) rateViolations++;
        }

        // The virtual leg may never consume more than the live never-overstate
        // ceiling that governed at the head of the walk.
        if (virtInWalk > clampBefore) clampViolations++;
    }

    function tick(uint256 dt) external {
        dt = bound(dt, 1, 1 days);
        skip(dt);
    }

    // -----------------------------------------------------------------
    // Ghost readers
    // -----------------------------------------------------------------

    /// @notice Σ of every outstanding collateral claim the queue owes: per-bid
    ///         pending (escrowed bids on the live P/S snapshots, PLUS the
    ///         per-depositor virtual bids in the shadow slots) plus every
    ///         claimant's drained aggregate.
    function outstandingClaims() external view returns (uint256 total) {
        for (uint256 p = 0; p <= MAX_PREMIUM; ++p) {
            (,,,,, uint256 nb,) = q.getSlot(ATOM, p);
            for (uint256 i = 0; i < nb; ++i) {
                LiqQueue.Bid memory b = q.getActiveBid(ATOM, p, i);
                total += q.pendingCollateral(ATOM, b.id);
            }
            // The leg book moved to `LqProfileRegistry` (2026-07-25); counting
            // it here is what keeps this reader from UNDERCOUNTING and letting
            // `invariant_collateral_claims_are_covered` pass vacuously.
            uint256 vb = registry.legBidCount(ATOM, p, false);
            for (uint256 i = 0; i < vb; ++i) {
                (,,, uint256 pending,,) = registry.legBidAt(ATOM, p, false, i);
                total += pending;
            }
        }
        for (uint256 i = 0; i < bidders.length; ++i) {
            total += q.claimableCollateral(ATOM, bidders[i]);
            total += registry.legClaimable(ATOM, bidders[i]);
        }
        for (uint256 i = 0; i < electors.length; ++i) {
            total += q.claimableCollateral(ATOM, electors[i]);
            total += registry.legClaimable(ATOM, electors[i]);
        }
        total += q.claimableCollateral(ATOM, address(q));
    }

    function nativeConsumedTotal() external view returns (uint256) {
        return consumedTotal - virtualFilledTotal;
    }
}

/// @title  LqVirtualBidInvariantsTest
/// @notice The W6 Stage 3 (HP-49) GATE. Every invariant here is about the
///         LiquidationQueue's own accounting once transmuter-backed VIRTUAL
///         bids sit inside its premium slots as ordinary peers.
contract LqVirtualBidInvariantsTest is Test {
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    Transmuter internal tr;
    LqProfileRegistry internal registry;
    TranchePotAdapter internal adapter;
    MembraneToken internal cdt;
    MembraneToken internal paired;
    MembraneToken internal coll;
    MockCollateralI internal collateralContract;
    LqVirtualBidHandler internal handler;

    address internal constant OWNER = address(uint160(uint256(keccak256("lqvb.owner"))));
    address internal constant GOV = address(uint160(uint256(keccak256("lqvb.governance"))));
    address internal constant POSITIONS = address(uint160(uint256(keccak256("lqvb.positions"))));

    bytes32 internal constant ATOM = bytes32("uatom");

    function setUp() public {
        vm.warp(1_700_000_000);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("Paired", "PAIR", OWNER);
        coll = new MembraneToken("ATOM", "ATOM", OWNER);
        collateralContract = new MockCollateralI();

        Transmuter.TConfig memory tcfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: address(collateralContract),
            acquisition_contract: address(0xACC),
            revenue_distributor: address(0xDDD),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        tr = new Transmuter(OWNER, GOV, tcfg, IERC20(address(cdt)), IERC20(address(paired)));
        registry = new LqProfileRegistry(OWNER, GOV);
        adapter = new TranchePotAdapter(address(cdt), address(tr));

        LiqQueue.Config memory cfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1e18,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), cfg, address(esc));
        esc.setQueue(address(q));

        vm.startPrank(OWNER);
        q.initialize(POSITIONS);
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        q.addQueue(ATOM, 3, 1_000_000e18, IERC20(address(coll)));

        // HP-49 wiring: the QUEUE is the registry's liquidator + the
        // transmuter's liquidationConsumer.
        registry.initialize(address(adapter));
        registry.setLiquidator(address(q));
        registry.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(registry));
        tr.setLiquidationConsumer(address(q));
        q.setLqBackstop(address(registry), address(tr));
        vm.stopPrank();

        // Seat the two tranche depositors so elections have real stake behind
        // them (junior 400, senior 600 => pot 1,000 CDT).
        _seat(address(0xE1E1), true, 400e18);
        _seat(address(0xE2E2), false, 600e18);

        handler = new LqVirtualBidHandler(q, tr, registry, cdt, coll, OWNER, POSITIONS);
        targetContract(address(handler));
    }

    function _seat(address u, bool junior, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(u, amount);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ATOM;
        j[0] = junior;
        v[0] = amount;
        vm.startPrank(u);
        cdt.approve(address(tr), amount);
        tr.enterVault(u, amount, 0, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    // =================================================================
    // 1. BID CONSERVATION
    // =================================================================

    /// @notice Every escrowed CDT is accounted for exactly once: what the queue
    ///         still holds equals what was escrowed, minus what was retracted,
    ///         minus what the NATIVE leg consumed. In particular the virtual leg
    ///         never eats escrowed CDT (it burns its own drawn CDT), and no bid
    ///         ever gains CDT it was not allocated.
    function invariant_bid_conservation() public view {
        uint256 expected =
            handler.escrowedIn() - handler.retractedOut() - handler.nativeConsumedTotal();
        // N4: custody moved to `LiquidationEscrow`; the book is unchanged.
        assertEq(cdt.balanceOf(address(esc)), expected, "LQ escrowed-CDT conservation broken");
        assertEq(cdt.balanceOf(address(q)), 0, "the QUEUE must custody no CDT at all");
        esc.assertBacked();
    }

    /// @notice The virtual leg's contribution to every burn is backed 1:1 by CDT
    ///         physically pulled out of the transmuter pot at fill time (HP-51).
    ///         A phantom fill would show up as `virtualFilled > potDrawn`.
    function invariant_virtual_fills_are_pot_backed() public view {
        assertEq(
            handler.virtualFilledTotal(),
            handler.potDrawnTotal(),
            "virtual fill not backed 1:1 by a real pot draw"
        );
    }

    /// @notice THE NEVER-OVERSTATE SEAM, extended into the LiquidationQueue: the
    ///         queue may never believe it can consume more than
    ///         `escrowed + pot x 80%`.
    function invariant_queue_never_overstates_depth() public view {
        assertEq(handler.overstateViolations(), 0, "queue believed more CDT than escrowed + pot x 80%");
        assertEq(handler.clampViolations(), 0, "a virtual fill exceeded the live pot ceiling");
        assertLe(
            q.totalBidSupply(ATOM),
            q.escrowedBidSupply(ATOM) + registry.potUsable(),
            "advertised supply exceeds the never-overstate ceiling"
        );
        assertLe(q.virtualBidSupply(ATOM), registry.potUsable(), "virtual supply exceeds pot x 80%");
    }

    // =================================================================
    // 2. COLLATERAL ATTRIBUTION
    // =================================================================

    /// @notice The queue can always pay every claim it has attributed: the
    ///         collateral it physically holds covers the sum of all outstanding
    ///         claims. Equivalently, the collateral distributed across a slot's
    ///         claimants never exceeds the collateral delivered into that slot.
    function invariant_collateral_claims_are_covered() public view {
        assertGe(
            coll.balanceOf(address(esc)),
            handler.outstandingClaims(),
            "attributed collateral exceeds what the escrow holds"
        );
        assertEq(coll.balanceOf(address(q)), 0, "the QUEUE must custody no collateral at all");
    }

    /// @notice Collateral conservation across the whole queue: everything
    ///         delivered in is either still held, refunded as un-allocated
    ///         residue, or paid out to a claimant — ESCROWED BIDDER OR TRANCHE
    ///         DEPOSITOR ALIKE. There is no sink: a virtual bid's winnings go to
    ///         the depositor who funded it. Nothing is created and nothing leaks.
    function invariant_collateral_conservation() public view {
        uint256 out = handler.collateralRefunded() + coll.balanceOf(handler.bidders(0))
            + coll.balanceOf(handler.bidders(1)) + coll.balanceOf(handler.electors(0))
            + coll.balanceOf(handler.electors(1));
        assertEq(
            handler.collateralIn(),
            coll.balanceOf(address(esc)) + coll.balanceOf(address(q)) + out,
            "collateral leaked or was minted"
        );
    }

    /// @notice OWNER'S MODEL: the collateral a transmuter-backed bid wins is
    ///         attributable to a DEPOSITOR, never parked in the tranche or a
    ///         sink. The queue holds no claim under its own address (the old
    ///         HP-46B recycle parking slot) at any point.
    function invariant_no_recycle_parking() public view {
        assertEq(
            q.claimableCollateral(ATOM, address(q)),
            0,
            "collateral parked under the queue itself: the recycle path is gone"
        );
    }

    /// @notice THE OWNER'S REQUIREMENT: a transmuter VIRTUAL bid and a NATIVE
    ///         bid sitting at the SAME premium slot receive the SAME pro-rata
    ///         collateral rate. They are peers in the slot, not tiers.
    function invariant_same_premium_same_prorata_rate() public view {
        assertEq(
            handler.rateViolations(),
            0,
            "virtual and native bids at the same premium got different collateral rates"
        );
    }

    // =================================================================
    // 3. Coverage witness — the properties above must not be vacuous.
    // =================================================================

    /// @notice ANTI-VACUITY WITNESS. `invariant_same_premium_same_prorata_rate`
    ///         asserts a ghost counter is zero, which would be trivially true if
    ///         the fuzzer never produced a slot holding BOTH a native bid and a
    ///         transmuter virtual bid. Not every random 50-call sequence does, so
    ///         this drives the handler through a scripted mixed-slot fill and
    ///         proves the detector fires (and finds no violation).
    /// @dev    MEASURED: with `seatMixedSlot` in the action set, deeper runs do
    ///         hit the mixed case on their own — an `afterInvariant` asserting
    ///         `mixedFills > 0` passes at 8 runs x 400 depth. It is NOT kept as a
    ///         standing assertion because at the repo's default depth (50) some
    ///         short sequences legitimately never liquidate a mixed slot, which
    ///         would make the gate flaky rather than stronger.
    function test_gate_is_not_vacuous_mixed_slot_witness() public {
        handler.submitBid(0, 1, 30e18); // native bid, premium 1
        handler.elect(0, 1, 40e18, true); // junior election, tier 1
        handler.elect(1, 1, 40e18, true); // senior election, tier 1

        assertEq(q.escrowedBidSupply(ATOM), 30e18, "native leg seated");
        assertEq(q.virtualDepthAt(ATOM, 1), 80e18, "virtual leg seated at the SAME premium slot");
        assertEq(q.virtualBidCount(ATOM, 1), 2, "TWO per-user bids, one per depositor");

        handler.liquidate(1_000e18, 1_000e18);

        assertGt(handler.mixedFills(), 0, "the mixed native+virtual slot detector must fire");
        assertGt(handler.virtualFilledTotal(), 0, "the virtual leg must actually fill");
        assertEq(handler.rateViolations(), 0, "and both peers must get the same pro-rata rate");
        assertEq(handler.overstateViolations(), 0, "and the never-overstate seam must hold");
        assertEq(handler.clampViolations(), 0, "and the live pot clamp must hold");
    }
}
