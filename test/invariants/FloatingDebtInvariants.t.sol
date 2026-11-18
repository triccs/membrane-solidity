// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {Cdp} from "../../contracts/Cdp.sol";
import {Debt} from "../../contracts/Debt.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {CdpInvariants} from "../../contracts/invariants/CdpInvariants.sol";
import {Q85Fixture, Q85RateSource} from "../Q85Support.sol";

/// @notice Handler for the floating-debt invariants (board Q85 / R58). It
///         drives the REAL Cdp and keeps an INDEPENDENT model built only from
///         what an outside observer can read: the rate `currentAdaptiveRate`
///         published after each refresh, block time, and each position's
///         principal. The model never reads `rateIndex` or a position's
///         accrued interest.
///
///         Model: between two refreshes every floating borrower pays the
///         published rate.
///           ghostIndex += publishedRate × seconds          (per refresh)
///           ghostAccrued[pid] += floor(principal × ΔghostIndex / (1e18 × YEAR))   (per accrual of pid)
///
/// @dev    `fail_on_revert = false` (foundry.toml), so every action counts
///         its successes; `test_Q85_Invariant_ActionsLand` proves each one
///         lands (validation §7.4: an invariant is only as strong as the
///         states its handler can reach).
contract FloatingDebtHandler is Test {
    uint256 internal constant YEAR = 365 days;
    uint256 internal constant D = 1e18 * YEAR;
    bytes32 internal constant WETH = bytes32("WETH");

    Cdp public cdp;
    Q85RateSource public src;
    MembraneToken public cdt;
    address public revdist;

    uint256[] public pids;
    mapping(uint256 => address) public ownerOf;
    mapping(uint256 => bool) public drawable; // the depth-seeding whale is accrue-only

    // ---- independent model ----
    uint256 public ghostIndex; // ∫ published rate dt
    uint256 public ghostRate; // rate published after the last refresh
    uint256 public ghostTs; // time of the last model step
    mapping(uint256 => uint256) public ghostSnap;
    mapping(uint256 => uint256) public ghostPrincipal;
    mapping(uint256 => uint256) public ghostAccrued; // == total_interest_accrued
    mapping(uint256 => uint256) public ghostPending; // == pending_interest
    uint256 public ghostInterestPaid; // interest paid in cash through repay

    // ---- landing counters ----
    uint256 public draws;
    uint256 public repays;
    uint256 public accrues;
    uint256 public pokes;
    uint256 public rateMoves;
    uint256 public heldAccruals; // accruals that landed while the source was down
    uint256 public strictReverts; // draws refused because the source was down

    constructor(Cdp cdp_, Q85RateSource src_, MembraneToken cdt_, address revdist_) {
        cdp = cdp_;
        src = src_;
        cdt = cdt_;
        revdist = revdist_;
        ghostTs = block.timestamp;
        ghostRate = cdp.currentAdaptiveRate();
        ghostIndex = cdp.rateIndex() + ghostRate * (block.timestamp - cdp.rateLastAccruedAt());
    }

    function track(uint256 pid, address owner_, bool drawable_, uint256 principal) external {
        pids.push(pid);
        ownerOf[pid] = owner_;
        drawable[pid] = drawable_;
        ghostPrincipal[pid] = principal;
        ghostSnap[pid] = ghostIndex;
    }

    function pidCount() external view returns (uint256) {
        return pids.length;
    }

    // ---- model steps ----

    /// @dev Before a call that refreshes: the published rate ran since the
    ///      last model step. A reverted call leaves the Cdp's rate and clock
    ///      untouched, so stepping the model here is still exact.
    function _step() internal {
        ghostIndex += ghostRate * (block.timestamp - ghostTs);
        ghostTs = block.timestamp;
    }

    function _observe() internal {
        ghostRate = cdp.currentAdaptiveRate();
    }

    /// @dev A successful accrual of `pid` at the current model index.
    function _modelAccrue(uint256 pid) internal {
        uint256 interest = ghostPrincipal[pid] * (ghostIndex - ghostSnap[pid]) / D;
        ghostSnap[pid] = ghostIndex;
        ghostAccrued[pid] += interest;
        ghostPending[pid] += interest;
    }

    function _pick(uint256 seed, bool needDrawable) internal view returns (uint256 pid) {
        uint256 n = pids.length;
        for (uint256 i = 0; i < n; ++i) {
            pid = pids[(seed + i) % n];
            if (!needDrawable || drawable[pid]) return pid;
        }
    }

    // ---- actions ----

    function draw(uint256 seed, uint256 amount) external {
        uint256 pid = _pick(seed, true);
        if (ghostPrincipal[pid] >= 8_000e18) return; // keep the position far from its LTV
        amount = bound(amount, 1e18, 500e18);
        _step();
        bool down = src.down();
        vm.prank(ownerOf[pid]);
        try cdp.increaseDebt(pid, WETH, amount) {
            _modelAccrue(pid);
            ghostPrincipal[pid] += amount;
            ++draws;
        } catch {
            if (down) ++strictReverts;
        }
        _observe();
    }

    function repay(uint256 seed, uint256 amount) external {
        uint256 pid = _pick(seed, true);
        if (ghostPrincipal[pid] == 0) return;
        _step();
        // model the accrual first, to bound the amount by the true debt
        uint256 pendingAfter = ghostPending[pid] + ghostPrincipal[pid] * (ghostIndex - ghostSnap[pid]) / D;
        amount = bound(amount, 1, ghostPrincipal[pid] + pendingAfter);
        bool down = src.down();
        vm.prank(ownerOf[pid]);
        try cdp.repay(pid, ownerOf[pid], amount, WETH) {
            _modelAccrue(pid);
            uint256 interestPaid = amount < ghostPending[pid] ? amount : ghostPending[pid];
            ghostPending[pid] -= interestPaid;
            ghostPrincipal[pid] -= amount - interestPaid;
            ghostInterestPaid += interestPaid;
            ++repays;
            if (down) ++heldAccruals;
        } catch {}
        _observe();
    }

    function accrue(uint256 seed) external {
        uint256 pid = _pick(seed, false);
        _step();
        bool down = src.down();
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        try cdp.accrue(ownerOf[pid], ids) {
            _modelAccrue(pid);
            ++accrues;
            if (down) ++heldAccruals;
        } catch {}
        _observe();
    }

    function poke() external {
        _step();
        try cdp.accrue(address(this), new uint256[](0)) {
            ++pokes;
        } catch {}
        _observe();
    }

    function warp(uint256 dt) external {
        dt = bound(dt, 1, 20 days);
        vm.warp(block.timestamp + dt);
    }

    function moveRate(uint256 rate) external {
        src.setRate(bound(rate, 0, 1e18));
        ++rateMoves;
    }

    function setSourceDown(bool down_) external {
        src.setDown(down_);
    }
}

/// @title  FloatingDebtInvariantsTest
/// @notice CLASS DETECTOR for R58 (bug-to-hardening N1): any accrual rule that
///         charges a position something other than the integral of the
///         published rate fails `invariant_Q85_AccrualIsThePublishedRatePath`.
///         The pre-Q85 rule (the draw-day rate for life) is one member of that
///         class. Negative controls are recorded in the PR.
abstract contract FloatingDebtInvariantsBase is Q85Fixture {
    FloatingDebtHandler internal handler;
    uint256 internal revdistStart;

    /// @dev `true` runs with smoothing off (k = 0, every refresh lands on the
    ///      destination); `false` keeps the default k = 1 / yr.
    function _noSmoothing() internal pure virtual returns (bool);

    function setUp() public virtual override {
        super.setUp(); // real system + the depth-seeding whale position (BOB)
        _wireSource(5e16);
        if (_noSmoothing()) _setSpeed(0);

        uint256 a1 = _open(ALICE, 50e18);
        uint256 a2 = _open(ALICE, 50e18);
        uint256 b1 = _open(BOB, 50e18);
        // first refresh after wiring: anchors the published rate
        cdp.accrue(address(this), new uint256[](0));

        handler = new FloatingDebtHandler(cdp, src, cdt, address(revdist));
        handler.track(whalePid, BOB, false, DEPTH);
        handler.track(a1, ALICE, true, 0);
        handler.track(a2, ALICE, true, 0);
        handler.track(b1, BOB, true, 0);
        // the whale accrued nothing yet: bring it to the model's start
        _accrue(BOB, whalePid);
        (,,, uint256 whaleAccrued,,) = cdp.position(whalePid);
        _seedWhaleModel(whaleAccrued);

        revdistStart = cdt.balanceOf(address(revdist));

        bytes4[] memory sels = new bytes4[](7);
        sels[0] = FloatingDebtHandler.draw.selector;
        sels[1] = FloatingDebtHandler.repay.selector;
        sels[2] = FloatingDebtHandler.accrue.selector;
        sels[3] = FloatingDebtHandler.poke.selector;
        sels[4] = FloatingDebtHandler.warp.selector;
        sels[5] = FloatingDebtHandler.moveRate.selector;
        sels[6] = FloatingDebtHandler.setSourceDown.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: sels}));
        targetContract(address(handler));
    }

    /// @dev The whale drew before the handler existed. Its interest up to the
    ///      model's start is taken as the opening balance (the model is then
    ///      independent from that instant on).
    uint256 internal whaleOpening;

    function _seedWhaleModel(uint256 opening) internal {
        whaleOpening = opening;
    }

    function _expectedAccrued(uint256 pid) internal view returns (uint256) {
        return handler.ghostAccrued(pid) + (pid == whalePid ? whaleOpening : 0);
    }

    function _expectedPending(uint256 pid) internal view returns (uint256) {
        return handler.ghostPending(pid) + (pid == whalePid ? whaleOpening : 0);
    }

    // -----------------------------------------------------------------
    // Invariants
    // -----------------------------------------------------------------

    /// @notice The index is the integral of the published rate (two-sided).
    function invariant_Q85_IndexIntegratesThePublishedRate() public view {
        uint256 projected = cdp.rateIndex() + cdp.currentAdaptiveRate() * (block.timestamp - cdp.rateLastAccruedAt());
        uint256 expected = handler.ghostIndex() + handler.ghostRate() * (block.timestamp - handler.ghostTs());
        assertTrue(
            CdpInvariants.inv_rate_index_integrates_published_rate(projected, expected),
            "CDP_rate_index_integrates_published_rate"
        );
    }

    /// @notice THE R58 CLASS DETECTOR. Every position's lifetime interest and
    ///         its unpaid interest equal the model's, to the wei.
    /// @dev    DIRECTION (N10): two-sided equality. Above the model, the
    ///         borrower is over-charged; below it, lenders are under-paid —
    ///         which is what the draw-day rate did whenever the rate rose.
    function invariant_Q85_AccrualIsThePublishedRatePath() public view {
        uint256 n = handler.pidCount();
        for (uint256 i = 0; i < n; ++i) {
            uint256 pid = handler.pids(i);
            (,, uint256 pending, uint256 total,,) = cdp.position(pid);
            assertEq(total, _expectedAccrued(pid), "lifetime interest != integral of the published rate");
            assertEq(pending, _expectedPending(pid), "unpaid interest != model");
        }
    }

    /// @notice Interest accrued == interest booked (two-sided).
    function invariant_Q85_InterestLedgerConserved() public view {
        uint256 n = handler.pidCount();
        uint256 sum;
        for (uint256 i = 0; i < n; ++i) {
            (,, uint256 pending,,,) = cdp.position(handler.pids(i));
            sum += pending;
        }
        (, uint256 pendingRevenue,,,,,) = debt.basket();
        assertTrue(CdpInvariants.inv_interest_ledger_conserved(sum, pendingRevenue), "CDP_interest_ledger_conserved");
    }

    /// @notice Interest paid == interest routed: every wei of interest a
    ///         repay collected arrived at the RevenueDistributor (two-sided:
    ///         less means interest was dropped or burned, more means
    ///         principal was routed as revenue).
    function invariant_Q85_InterestPaidEqualsInterestRouted() public view {
        assertEq(
            cdt.balanceOf(address(revdist)) - revdistStart, handler.ghostInterestPaid(), "interest paid != interest routed"
        );
    }

    function invariant_Q85_RateWithinBounds() public view {
        (, uint256 maxRate, uint256 minRate,) = cdp.ratesConfig();
        assertTrue(
            CdpInvariants.inv_floating_rate_bounded(
                cdp.currentAdaptiveRate(), minRate, maxRate, cdp.rateLastAccruedAt() != 0
            ),
            "CDP_floating_rate_bounded"
        );
    }

    function invariant_Q85_OneFloatingSegmentPerPool() public view {
        uint256 n = handler.pidCount();
        for (uint256 i = 0; i < n; ++i) {
            uint256 pid = handler.pids(i);
            assertTrue(
                CdpInvariants.inv_floating_segments_single(_segments(pid), cdp.pegRateSegmentsLength(pid)),
                "CDP_floating_segments_single"
            );
        }
    }

    // -----------------------------------------------------------------
    // The handler reaches the states the invariants need (§7.4)
    // -----------------------------------------------------------------

    function test_Q85_Invariant_ActionsLand() public {
        handler.draw(0, 300e18);
        handler.draw(1, 200e18);
        handler.warp(3 days);
        handler.moveRate(40e16);
        handler.poke();
        handler.warp(9 days);
        handler.accrue(1);
        handler.accrue(0); // the whale
        handler.repay(1, 5e18);
        handler.setSourceDown(true);
        handler.warp(2 days);
        handler.accrue(2);
        handler.draw(2, 10e18); // strict: must be refused
        handler.setSourceDown(false);
        handler.warp(1 days);
        handler.repay(1, type(uint256).max);

        assertGe(handler.draws(), 2, "draws land");
        assertGe(handler.repays(), 2, "repays land");
        assertGe(handler.accrues(), 3, "accruals land");
        assertGe(handler.pokes(), 1, "pokes land");
        assertGe(handler.heldAccruals(), 1, "an accrual landed with the source down");
        assertGe(handler.strictReverts(), 1, "a draw was refused with the source down");
        assertGt(handler.ghostInterestPaid(), 0, "interest was paid in cash");
        assertGt(handler.ghostRate(), 5e16, "the published rate moved");

        invariant_Q85_IndexIntegratesThePublishedRate();
        invariant_Q85_AccrualIsThePublishedRatePath();
        invariant_Q85_InterestLedgerConserved();
        invariant_Q85_InterestPaidEqualsInterestRouted();
        invariant_Q85_RateWithinBounds();
        invariant_Q85_OneFloatingSegmentPerPool();
    }
}

contract FloatingDebtInvariantsSmoothedTest is FloatingDebtInvariantsBase {
    function _noSmoothing() internal pure override returns (bool) {
        return false;
    }
}

contract FloatingDebtInvariantsUnsmoothedTest is FloatingDebtInvariantsBase {
    function _noSmoothing() internal pure override returns (bool) {
        return true;
    }
}
