// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../contracts/LtvDisco.sol";
import {ICdpAuctionShortfallHandler} from "../contracts/interfaces/IPhaseD.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {DiscoCapVoting} from "../contracts/DiscoCapVoting.sol";

/// @notice Minimal auction stub (LtvDisco.initialize wiring).
contract MockAuctionCV is IAuctionForLtvDisco {
    function startMBRNSale(uint256, bytes32, uint256) external {}
}

/// @notice Minimal LtvDisco→CDP shortfall sink.
contract MockCdpSink is ICdpAuctionShortfallHandler {
    function handleAuctionShortfall(bytes32, uint256) external {}
}

/// @notice CDP cap-sink mock that faithfully mirrors the real
///         `Cdp.setVotedSupplyCap` seam (voter gate + overflow-sanity bound +
///         upsert) so the voting contract is exercised against realistic
///         acceptance semantics. `seedCap` simulates a pre-existing owner-set
///         cap for the rate-limit guardrail.
contract MockCapCdp {
    struct SupplyCap {
        bytes32 asset_denom;
        uint256 cap;
        uint256 current;
        uint256 debt_total;
    }

    SupplyCap[] public supplyCaps;
    mapping(bytes32 => uint256) public supplyCapIndex;
    address public supplyCapVoter;

    error NotSupplyCapVoter(address caller);
    error SupplyCapAboveSanityBound(uint256 cap, uint256 bound);

    function wireVoter(address v) external {
        supplyCapVoter = v;
    }

    function seedCap(bytes32 denom, uint256 cap) external {
        _write(denom, cap);
    }

    function setVotedSupplyCap(bytes32 denom, uint256 cap) external {
        if (msg.sender != supplyCapVoter) revert NotSupplyCapVoter(msg.sender);
        if (cap > MembraneConstants.SUPPLY_CAP_SANITY_BOUND) {
            revert SupplyCapAboveSanityBound(cap, MembraneConstants.SUPPLY_CAP_SANITY_BOUND);
        }
        _write(denom, cap);
    }

    function capOf(bytes32 denom) external view returns (uint256) {
        uint256 idx = supplyCapIndex[denom];
        if (idx == 0) return 0;
        return supplyCaps[idx - 1].cap;
    }

    function _write(bytes32 denom, uint256 cap) internal {
        if (supplyCapIndex[denom] == 0) {
            supplyCaps.push(SupplyCap({asset_denom: denom, cap: cap, current: 0, debt_total: 0}));
            supplyCapIndex[denom] = supplyCaps.length;
        } else {
            supplyCaps[supplyCapIndex[denom] - 1].cap = cap;
        }
    }
}

contract DiscoCapVotingTest is Test {
    LtvDisco internal disco;
    MockCapCdp internal cdp;
    DiscoCapVoting internal voting;
    MockAuctionCV internal auction;
    MockCdpSink internal cdpSink;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant BOB = address(0xB2);
    address internal constant CARL = address(0xC3);
    address internal constant REVDIST = address(0xDEC);
    address internal constant ACQ = address(0xACC);

    bytes32 internal constant ATOM = bytes32("uatom");
    /// @dev Second denom — the path-independence test needs two independent
    ///      glide clocks running under identical votes and identical elapsed
    ///      time, differing only in how often the crank was called.
    bytes32 internal constant OSMO = bytes32("uosmo");
    bytes32 internal constant JUNO = bytes32("ujuno");

    function setUp() public {
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        cdt = new MembraneToken("CDT", "CDT", OWNER);

        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16,
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);

        auction = new MockAuctionCV();
        cdpSink = new MockCdpSink();

        vm.startPrank(OWNER);
        address[] memory emptyQuotes;
        disco.initialize(
            ACQ, address(auction), address(cdpSink), address(0), address(0), address(0),
            address(0), address(0), emptyQuotes, REVDIST, address(0), address(0)
        );
        bytes32 minter = mbrn.MINTER_ROLE();
        mbrn.grantRole(minter, OWNER);
        mbrn.mint(ALICE, 10_000_000e18);
        mbrn.mint(BOB, 10_000_000e18);
        mbrn.mint(CARL, 10_000_000e18);
        vm.stopPrank();

        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(BOB);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(CARL);
        mbrn.approve(address(disco), type(uint256).max);

        cdp = new MockCapCdp();
        voting = new DiscoCapVoting(address(disco), address(cdp));
        cdp.wireVoter(address(voting));
        // R136: the LtvDisco tells the vote when a deposit changes. Set once.
        vm.prank(OWNER);
        disco.setCapVoteHook(address(voting));
        // One cap row exists already, so every asset's first `applyCap` does
        // the same storage work (the gas comparisons need that).
        cdp.seedCap(bytes32("seed"), 1);
    }

    // ----- helpers -----

    /// @dev `user` deposits `amount` of MBRN into `asset`; the deposit confers
    ///      voting weight to `user` (owner defaults to msg.sender).
    function _deposit(address user, bytes32 asset, uint256 amount) internal returns (bytes32 key) {
        vm.prank(user);
        key = disco.submitDeposit(asset, 90, amount, address(0), address(0));
    }

    function _commit() internal {
        // Age all deposits past COMMITMENT_PERIOD_S.
        vm.warp(block.timestamp + voting.COMMITMENT_PERIOD_S() + 1);
    }

    // -----------------------------------------------------------------
    // Guardrail (a): only time-committed deposits carry weight.
    // -----------------------------------------------------------------

    function test_a_freshDepositCarriesNoWeight() public {
        _deposit(ALICE, ATOM, 100e18);
        // Immediately after depositing, the stake is not yet committed.
        assertEq(voting.committedWeight(ALICE, ATOM), 0, "fresh deposit weight must be 0");

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(DiscoCapVoting.NoCommittedStake.selector, ALICE, ATOM));
        voting.castVote(ATOM, 1000e18);

        // After the commitment period the same stake now counts.
        _commit();
        assertEq(voting.committedWeight(ALICE, ATOM), 100e18, "committed weight = raw VT");
        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);
        (uint256 cap,) = voting.voteOf(ATOM, ALICE);
        assertEq(cap, 1000e18);
    }

    function test_a_whaleDepositVoteExitCarriesNoWeight() public {
        // A committed small holder votes.
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);

        // A whale deposits fresh right before an apply — carries no weight and
        // cannot even cast a vote.
        _deposit(BOB, ATOM, 5_000_000e18);
        assertEq(voting.committedWeight(BOB, ATOM), 0, "fresh whale has no weight");
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(DiscoCapVoting.NoCommittedStake.selector, BOB, ATOM));
        voting.castVote(ATOM, 999_999e18);

        // Applied cap reflects ONLY the committed voter (genesis, no prior cap).
        uint256 applied = voting.applyCap(ATOM);
        assertEq(applied, 1000e18, "whale weight excluded");
    }

    function test_a_pendingUnstakeRemovesWeight() public {
        bytes32 key = _deposit(ALICE, ATOM, 100e18);
        _commit();
        assertEq(voting.committedWeight(ALICE, ATOM), 100e18);

        // Requesting an unstake reserves the VT → weight drops to zero.
        vm.prank(ALICE);
        disco.requestUnstake(key, 100e18);
        assertEq(voting.committedWeight(ALICE, ATOM), 0, "exiting stake confers no weight");
    }

    // -----------------------------------------------------------------
    // Guardrail (b): CONTINUOUS SYMMETRIC GLIDE — 20% per 7 days, in BOTH
    // directions, accruing with wall-clock time, with NO cadence gate.
    //
    // Owner ruling 2026-07-25 (superseding the asymmetric clamp shipped
    // earlier the SAME day): "shouldnt it work like the LTVs that accrue
    // overtime. I dont think we can make the decreases instant, if the manager
    // wants to exit they're gonna have to withdraw. Any instant changes make
    // the mechanism risky and having slow accrual simply means managers can't
    // vote near the edge of risk in the first place."
    //
    // The cap was never the risk-EXIT tool — WITHDRAWAL is. Cutting a cap only
    // blocks NEW borrowing and never touches existing debt, so instant
    // decreases bought little and armed a weapon (vote low, fire the cut,
    // revote high). Slow movement in BOTH directions is the DISCIPLINING
    // mechanism. Do NOT re-introduce instant decreases.
    // -----------------------------------------------------------------

    function test_b_glideClampsUpwardMove() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        cdp.seedCap(ATOM, 1000e18); // pre-existing cap

        vm.prank(ALICE);
        voting.castVote(ATOM, 100_000e18); // wildly above +20%

        uint256 applied = voting.applyCap(ATOM);
        // +20% of 1000e18 = 1200e18 — one period's worth of allowance.
        assertEq(applied, 1200e18, "upward move glides at most +20%/period");
        assertEq(cdp.capOf(ATOM), 1200e18);
    }

    /// @dev SYMMETRY: the SAME magnitude bound applies up and down. The
    ///      allowance is a function of the live cap and elapsed time only —
    ///      the SIGN of the move is not an input to it.
    function test_b_glideIsSymmetricInBothDirections() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        cdp.seedCap(ATOM, 1000e18);

        // UP from 1000: a wildly high vote buys +20% and no more.
        vm.prank(ALICE);
        voting.castVote(ATOM, 100_000e18);
        uint256 up = voting.applyCap(ATOM);
        assertEq(up, 1200e18, "up move bounded at +20%/period");

        // Reset to the same prior and let a full period accrue again.
        cdp.seedCap(ATOM, 1000e18);
        skip(voting.GLIDE_PERIOD_S());

        // DOWN from 1000: a 99.9999% cut buys -20% and no more. The old
        // asymmetric build landed this at 1 in a single call.
        vm.prank(ALICE);
        voting.castVote(ATOM, 1);
        uint256 down = voting.applyCap(ATOM);
        assertEq(down, 800e18, "down move bounded at -20%/period - NOT unclamped");
        assertEq(cdp.capOf(ATOM), 800e18);

        assertEq(up - 1000e18, 1000e18 - down, "identical magnitude bound both ways");
    }

    /// @dev There is no cadence and no slot to consume: `applyCap` never
    ///      reverts for being "too soon", it simply moves by whatever has
    ///      accrued — which at zero elapsed is zero. Movement is strictly
    ///      pro-rata in elapsed time.
    function test_b_glideAllowanceAccruesProRataWithTime() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        cdp.seedCap(ATOM, 1000e18);
        vm.prank(ALICE);
        voting.castVote(ATOM, 100_000e18);

        // Consume the standing allowance; the clock is now anchored at `now`.
        assertEq(voting.applyCap(ATOM), 1200e18);

        // Immediately again: zero elapsed ⇒ zero allowance ⇒ no movement, and
        // crucially NO REVERT (the old EpochNotElapsed gate is gone).
        assertEq(voting.applyCap(ATOM), 1200e18, "zero elapsed moves nothing");
        assertEq(cdp.capOf(ATOM), 1200e18, "CDP untouched");
        assertEq(voting.accruedElapsed(ATOM), 0, "no allowance accrued yet");

        // A QUARTER period ⇒ a quarter of the 20% allowance = +5%.
        skip(voting.GLIDE_PERIOD_S() / 4);
        assertEq(voting.accruedElapsed(ATOM), voting.GLIDE_PERIOD_S() / 4, "elapsed tracked");
        assertEq(voting.applyCap(ATOM), 1200e18 + 1200e18 / 20, "quarter period => +5%");

        // HALF a period ⇒ +10% off the new live cap.
        uint256 mid = cdp.capOf(ATOM);
        skip(voting.GLIDE_PERIOD_S() / 2);
        assertEq(voting.applyCap(ATOM), mid + mid / 10, "half period => +10%");
    }

    /// @dev INVERTED from `test_b_crisisCapCollapsesInOneCall` (deleted design).
    ///      A unanimous swing to ~0 does NOT collapse the cap: it glides, one
    ///      bounded step per period. The cap is not the crisis lever —
    ///      withdrawal is — and instant cuts were a manipulation weapon.
    function test_b_crisisCapGlidesItDoesNotCollapse() public {
        _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();

        // Establish a live cap of 1,000,000 the honest way (genesis apply).
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 1_000_000e18);
        assertEq(voting.applyCap(ATOM), 1_000_000e18, "cap seeded at X");

        // The asset depegs. Both risk-bearers swing to ~0.
        vm.prank(ALICE);
        voting.castVote(ATOM, 1);
        vm.prank(BOB);
        voting.castVote(ATOM, 1);

        // One period buys exactly -20%, no matter how far the target is.
        skip(voting.GLIDE_PERIOD_S());
        assertEq(voting.applyCap(ATOM), 800_000e18, "one period => at most -20%");
        assertEq(cdp.capOf(ATOM), 800_000e18, "CDP sees the GLIDED cap, not the target");

        // Reaching the target takes MANY periods: the cap tracks 0.8^n.
        for (uint256 i = 0; i < 10; ++i) {
            skip(voting.GLIDE_PERIOD_S());
            voting.applyCap(ATOM);
        }
        // 0.8^11 = 0.08589934592.
        assertEq(cdp.capOf(ATOM), 85_899_345_920_000_000_000_000, "cap follows 0.8^n, 11 periods in");
        assertGt(cdp.capOf(ATOM), 1, "11 periods (77 days) still has not reached the target");
    }

    /// @dev ACCRUAL CAP (`MAX_ACCRUAL_S`): idling does not bank allowance.
    ///      Without this clamp an asset left un-cranked for a year would let
    ///      ONE call move the cap by a year's worth — exactly the instant jump
    ///      the glide exists to prevent.
    function test_b_idlingCannotBuyABigJump() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        cdp.seedCap(ATOM, 1000e18);
        vm.prank(ALICE);
        voting.castVote(ATOM, 100_000e18);
        assertEq(voting.applyCap(ATOM), 1200e18); // clock anchored at now

        // Idle a full YEAR (52 periods) without cranking.
        skip(52 * voting.GLIDE_PERIOD_S());
        assertEq(voting.accruedElapsed(ATOM), voting.MAX_ACCRUAL_S(), "accrual clamps at ONE period");
        assertEq(voting.MAX_ACCRUAL_S(), voting.GLIDE_PERIOD_S(), "MAX_ACCRUAL_S is one period");

        // The single call that follows still buys ONE period of movement.
        uint256 applied = voting.applyCap(ATOM);
        assertEq(applied, 1440e18, "a year idle => still only +20%");
        // Unclamped this would have been 1200 + 52·20% = 13,680e18.
        assertLt(applied, 13_680e18, "a year of idling did NOT bank a year of allowance");
    }

    /// @dev PATH INDEPENDENCE / ANTI-GRIEF. Two identical assets, identical
    ///      votes, identical elapsed time; one is cranked 20 times across the
    ///      period, the other exactly once at the end. They land within ~2%.
    ///      Spamming the crank can never PREVENT movement (that was the whole
    ///      griefing surface a cadence gate created) and never buys a
    ///      materially bigger move either.
    function test_b_spammedCranksArePathIndependent() public {
        _deposit(ALICE, ATOM, 100e18);
        _deposit(ALICE, OSMO, 100e18);
        _commit();
        cdp.seedCap(ATOM, 1000e18);
        cdp.seedCap(OSMO, 1000e18);

        vm.prank(ALICE);
        voting.castVote(ATOM, 100_000e18);
        vm.prank(ALICE);
        voting.castVote(OSMO, 100_000e18);

        // Consume the standing allowance on BOTH at the same instant so the two
        // clocks start together.
        assertEq(voting.applyCap(ATOM), 1200e18);
        assertEq(voting.applyCap(OSMO), 1200e18);

        uint256 start = cdp.capOf(ATOM);
        uint256 period = voting.GLIDE_PERIOD_S();

        // ATOM: 20 cranks spread evenly across one period.
        uint256 prev = start;
        for (uint256 i = 0; i < 20; ++i) {
            skip(period / 20);
            uint256 now_ = voting.applyCap(ATOM);
            assertGt(now_, prev, "every crank still moves the cap - spam cannot freeze it");
            prev = now_;
        }
        uint256 spammed = cdp.capOf(ATOM);

        // OSMO: ONE crank, same wall-clock instant.
        uint256 single = voting.applyCap(OSMO);
        assertEq(single, 1440e18, "single call => +20% of 1200e18");

        // Same period, same votes ⇒ ~the same cap. Continuous re-accrual
        // compounds slightly (e^0.2 = 1.2214 vs 1.20), so spamming buys a
        // little MORE, never less, and never zero. Measured here:
        // 1464.228047937560189374e18 spammed vs 1440e18 single = +1.68%.
        assertGe(spammed, single, "spamming never LOSES movement");
        assertApproxEqRel(spammed, single, 3e16, "20 cranks ~= 1 crank, within 3%");
    }

    /// @dev THE HEADLINE — TRANSIENT VOTE MANIPULATION IS WORTHLESS. The
    ///      applied cap is a TIME-INTEGRAL of the vote: swinging hard, cranking
    ///      immediately and reverting buys only the allowance that has actually
    ///      elapsed. Only SUSTAINED conviction moves a cap.
    function test_b_transientVoteManipulationIsWorthless() public {
        _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18); // BOB is 75% of the weight
        _commit();

        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 1_000_000e18);
        assertEq(voting.applyCap(ATOM), 1_000_000e18, "cap established, clock anchored");

        // One hour later BOB swings to ~0, cranks, and reverts in the same
        // breath. Under the previous (instant-decrease) design this single
        // sequence dragged the cap to the weighted average — a 75% cut — and
        // then let him revote it straight back up.
        skip(1 hours);
        vm.prank(BOB);
        voting.castVote(ATOM, 1);
        uint256 moved = voting.applyCap(ATOM);
        vm.prank(BOB);
        voting.castVote(ATOM, 1_000_000e18); // vote reverted

        uint256 movement = 1_000_000e18 - moved;
        // Exactly one hour of allowance: 20% · 1h/7d = 0.119% of the cap.
        assertEq(
            movement, 1_000_000e18 * 2 / 10 * 1 hours / voting.GLIDE_PERIOD_S(), "exactly one hour of allowance"
        );
        assertLt(movement * 1e18 / 1_000_000e18, 12e14, "the swing bought < 0.12% of the cap");

        // And it is not even sticky: with the vote reverted the cap glides
        // straight back. (It takes marginally MORE than the hour it took to
        // move, because the allowance is a fraction of the now-smaller live
        // cap — manipulation is never even free to undo.)
        skip(2 hours);
        assertEq(voting.applyCap(ATOM), 1_000_000e18, "reverted vote => cap glides back");
    }

    /// @dev The no-op early return is still LOAD-BEARING, for a NEW reason: it
    ///      protects ACCRUAL. Stamping `lastApplyAt` on a call that moved
    ///      nothing would discard the glide allowance earned since the last
    ///      real move, so anyone could FREEZE a cap by spamming zero-movement
    ///      cranks every block.
    function test_b_noOpApplyDoesNotMoveAccrualClock() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        cdp.seedCap(ATOM, 1000e18);

        // Vote exactly the live cap → every apply is a no-op.
        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);

        assertEq(voting.lastApplyAt(ATOM), 0, "clock unset at genesis");
        for (uint256 i = 0; i < 5; ++i) {
            assertEq(voting.applyCap(ATOM), 1000e18, "no-op returns the live cap");
            assertEq(voting.lastApplyAt(ATOM), 0, "no-op must not stamp the clock");
        }

        // A legitimate move therefore still lands with its FULL allowance.
        vm.prank(ALICE);
        voting.castVote(ATOM, 1200e18);
        assertEq(voting.applyCap(ATOM), 1200e18, "grief attempts did not eat the accrual");
        uint256 stamped = voting.lastApplyAt(ATOM);
        assertEq(stamped, vm.getBlockTimestamp(), "a real move does stamp the clock");

        // Now the load-bearing case: spam no-ops for a whole period. If they
        // stamped, the allowance would reset every block and the cap could
        // never move again.
        for (uint256 i = 0; i < 7; ++i) {
            skip(1 days);
            assertEq(voting.applyCap(ATOM), 1200e18, "still a no-op");
            assertEq(voting.lastApplyAt(ATOM), stamped, "clock unchanged by no-ops");
        }
        assertEq(voting.accruedElapsed(ATOM), voting.MAX_ACCRUAL_S(), "a full period survived the spam");

        // ...and the full period's allowance is intact.
        vm.prank(ALICE);
        voting.castVote(ATOM, 100_000e18);
        assertEq(voting.applyCap(ATOM), 1440e18, "+20% of 1200e18 after one un-eaten period");
    }

    // -----------------------------------------------------------------
    // Guardrail (c): the SANITY bound (not an economic ceiling) is never
    // votable. Owner ruling 2026-07-25 dropped the 1e30 economic ceiling.
    // -----------------------------------------------------------------

    function test_c_votedValueCappedToSanityBound() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        // Genesis (no prior cap) so the rate limit does not bind — isolates the
        // sanity clamp. Vote above the bound but under MAX_VOTE_PROPOSAL.
        uint256 aboveBound = MembraneConstants.SUPPLY_CAP_SANITY_BOUND * 5;
        vm.prank(ALICE);
        voting.castVote(ATOM, aboveBound);

        uint256 applied = voting.applyCap(ATOM);
        assertEq(applied, MembraneConstants.SUPPLY_CAP_SANITY_BOUND, "applied cap clamped at the sanity bound");
        assertEq(cdp.capOf(ATOM), MembraneConstants.SUPPLY_CAP_SANITY_BOUND);
    }

    /// @dev The bound is an overflow guard, not a risk parameter: it sits far
    ///      above any economically meaningful cap, so it can never be the thing
    ///      that limits a real asset.
    function test_c_sanityBoundIsNotAnEconomicCeiling() public pure {
        assertEq(MembraneConstants.SUPPLY_CAP_SANITY_BOUND, type(uint128).max, "bound is the uint128 overflow edge");
        // > 1e20 whole units of an 18-decimal asset — unreachable by any market.
        assertGt(MembraneConstants.SUPPLY_CAP_SANITY_BOUND, 1e20 * 1e18, "bound cannot bind economically");
    }

    function test_c_proposalOverflowGuardBound() public {
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        uint256 tooBig = voting.MAX_VOTE_PROPOSAL() + 1;
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(DiscoCapVoting.ProposalTooLarge.selector, tooBig, voting.MAX_VOTE_PROPOSAL())
        );
        voting.castVote(ATOM, tooBig);
    }

    // -----------------------------------------------------------------
    // Happy path: deposit-weighted average (mirrors LTV averaging).
    // -----------------------------------------------------------------

    function test_happy_depositWeightedAverage() public {
        // Two committed depositors of different weight.
        _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();

        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2000e18);

        // (100·1000 + 300·2000) / 400 = 1750.
        uint256 expected = (100e18 * 1000e18 + 300e18 * 2000e18) / (400e18);
        assertEq(voting.weightedAverage(ATOM), expected, "raw weighted average");
        assertEq(expected, 1750e18, "arithmetic check");

        // Genesis apply (no prior cap, under ceiling) pushes the exact average.
        uint256 applied = voting.applyCap(ATOM);
        assertEq(applied, 1750e18, "applied = deposit-weighted average");
        assertEq(cdp.capOf(ATOM), 1750e18);
    }

    function test_happy_recomputesAfterVoteChange() public {
        _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2000e18);
        voting.applyCap(ATOM); // 1750e18

        // BOB clears his vote → only ALICE's proposal remains.
        vm.prank(BOB);
        voting.clearVote(ATOM);
        assertEq(voting.weightedAverage(ATOM), 1000e18, "only ALICE remains");

        // From prior 1750e18, target 1000e18 is a -43% move — more than one
        // period of glide, so it takes two. Immediately after the genesis apply
        // nothing has accrued, so the crank is a silent no-op (no revert).
        assertEq(voting.applyCap(ATOM), 1750e18, "no allowance accrued yet");

        // One period ⇒ -20% = 1400e18, still short of the target.
        skip(voting.GLIDE_PERIOD_S());
        assertEq(voting.applyCap(ATOM), 1400e18, "first period glides -20%");
        assertEq(cdp.capOf(ATOM), 1400e18);

        // A second period: 1400·0.8 = 1120, still above the 1000 target, so the
        // glide (not the target) is what binds.
        skip(voting.GLIDE_PERIOD_S());
        assertEq(voting.applyCap(ATOM), 1120e18, "second period glides another -20%");

        // A third period finally lands on the target.
        skip(voting.GLIDE_PERIOD_S());
        assertEq(voting.applyCap(ATOM), 1000e18, "target reached on the third period");
        assertEq(cdp.capOf(ATOM), 1000e18);
    }

    // -----------------------------------------------------------------
    // R61 — `applyCap` cannot be frozen or slowed by dead voters.
    // -----------------------------------------------------------------

    /// @dev The per-transaction gas cap (EIP-7825).
    uint256 internal constant TX_GAS_CAP = 16_777_216;

    function _applyGas(bytes32 asset) internal returns (uint256 used) {
        vm.cool(address(voting));
        vm.cool(address(disco));
        vm.cool(address(cdp));
        uint256 g = gasleft();
        voting.applyCap(asset);
        used = g - gasleft();
    }

    /// @notice INSTANCE REGRESSION for board defect R61 (run 2026-11-13). One
    ///         aged minimum deposit is passed from address to address, and
    ///         each address votes. Every address but the last then has no
    ///         stake. Before the R61 fix every one stayed in a voter list
    ///         that `applyCap` read: 3,860 of them put it over the gas cap
    ///         and the asset's supply cap could never move again.
    /// @dev    R136 removed the voter list (and the 512 bound that was the
    ///         first fix). All 4,000 votes are accepted now. `applyCap` reads
    ///         no voter, so its gas is the gas of one voter.
    ///         N10 direction: the attacker wants `applyCap` to cost MORE with
    ///         each dead voter. The bound is the 1-voter gas plus a margin,
    ///         measured on a second asset in the same test.
    function test_R61_cycledDeposit_4000DeadVoters_applyCapGasIsThatOfOneVoter() public {
        // OSMO: one honest voter. The gas reference.
        _deposit(CARL, OSMO, 1_000e18);
        // ATOM: an honest staker, and the attacker's one deposit of 1 MBRN.
        _deposit(ALICE, ATOM, 1_000e18);
        bytes32 key = _deposit(BOB, ATOM, 1e18);
        _commit();
        vm.prank(CARL);
        voting.castVote(OSMO, 1_000_000e18);
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000_000e18);

        address holder = BOB;
        for (uint256 i = 0; i < 4_000; ++i) {
            vm.prank(holder);
            voting.castVote(ATOM, 1e18);
            address next = address(uint160(0x100000 + i));
            vm.prank(holder);
            disco.updateDeposit(key, next, address(0), false);
            holder = next;
        }
        // 4,000 addresses hold a proposal and no stake. The last holder has
        // the deposit and no proposal. Only ALICE's stake is counted.
        assertEq(voting.proposedCap(ATOM, BOB), 1e18, "a dead voter's proposal is still stored");
        assertEq(voting.countedWeight(BOB, ATOM), 0, "and it carries no weight");
        assertEq(voting.weightedAverage(ATOM), 1_000_000e18, "only the stake that is there is counted");

        // A first `applyCap` in a test pays about 5,000 gas of one-time
        // costs that are not the contract's. Spend them on a third asset.
        _deposit(CARL, JUNO, 1_000e18);
        _commit();
        vm.prank(CARL);
        voting.castVote(JUNO, 1_000_000e18);
        _applyGas(JUNO);

        uint256 one = _applyGas(OSMO);
        uint256 dead = _applyGas(ATOM);
        emit log_named_uint("applyCap gas, 1 voter", one);
        emit log_named_uint("applyCap gas, 1 voter and 4,000 dead voters", dead);
        assertApproxEqAbs(dead, one, 1_000, "dead voters add no gas");
        assertLt(dead, TX_GAS_CAP / 100, "applyCap uses under 1 % of a transaction");
        assertEq(cdp.capOf(ATOM), 1_000_000e18, "the cap moved");
    }

    /// @notice `clearVote` takes the caller's stake out of the tally.
    function test_R61_clearVote_leavesTheTally() public {
        bytes32 a = _deposit(ALICE, ATOM, 1_000e18);
        bytes32 b = _deposit(BOB, ATOM, 3_000e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 100e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 500e18);
        assertEq(voting.weightedAverage(ATOM), 400e18, "(1000 x 100 + 3000 x 500) / 4000");

        vm.prank(BOB);
        voting.clearVote(ATOM);
        (uint256 vtB,,,) = voting.countedOf(ATOM, b);
        (uint256 vtA,,,) = voting.countedOf(ATOM, a);
        assertEq(vtB, 0, "BOB's deposit left the tally");
        assertEq(vtA, 1_000e18, "ALICE's deposit is counted");
        assertEq(voting.weightedAverage(ATOM), 100e18, "only ALICE's vote counts");
    }

    // -----------------------------------------------------------------
    // R136 — the tally: running sums per slot, kept right by the LtvDisco
    // hook. Every test drives the REAL LtvDisco.
    // -----------------------------------------------------------------

    function _depositAt(address user, bytes32 asset, uint256 slot, uint256 amount) internal returns (bytes32 key) {
        vm.prank(user);
        key = disco.submitDeposit(asset, slot, amount, address(0), address(0));
    }

    /// @dev Sell `mbrnSold` MBRN of `asset` in a bad-debt auction (a slash).
    function _slash(bytes32 asset, uint256 mbrnSold) internal {
        vm.prank(address(cdpSink));
        disco.queueAuction(asset, mbrnSold);
        vm.prank(address(auction));
        disco.sendMBRNForSale(asset, mbrnSold, address(0xBEEF));
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(asset, mbrnSold);
    }

    /// The sums of a slot hold exactly what the counted deposits add up to.
    function test_R136_sums_holdVaultTokensTimesCap() public {
        bytes32 a = _depositAt(ALICE, ATOM, 80, 100e18);
        bytes32 b = _depositAt(BOB, ATOM, 80, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);
        (uint256 sumVtCap, uint256 sumVt) = voting.slotTally(ATOM, 80, 0);
        assertEq(sumVt, 400e18, "sum of counted vault tokens");
        assertEq(sumVtCap, 100e18 * 1_000e18 + 300e18 * 2_000e18, "sum of vault tokens x cap");
        (uint256 vt, uint256 cap, uint8 slot, uint64 epoch) = voting.countedOf(ATOM, a);
        assertEq(vt, 100e18);
        assertEq(cap, 1_000e18);
        assertEq(slot, 80);
        assertEq(epoch, 0);
        (vt, cap,,) = voting.countedOf(ATOM, b);
        assertEq(vt, 300e18);
        assertEq(cap, 2_000e18);
    }

    /// Stake that asks to leave stops counting in the same transaction. No
    /// call to the vote contract is made by anyone.
    /// Attacker direction (N10): a voter wants its stake to stay counted
    /// after it asked to leave, so the average must MOVE at once.
    function test_R136_requestUnstake_stopsCountingInTheSameTransaction() public {
        bytes32 a = _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);
        assertEq(voting.weightedAverage(ATOM), 1_750e18);

        // ALICE asks to take out 60 of her 100.
        vm.prank(ALICE);
        bytes32 req = disco.requestUnstake(a, 60e18);
        // (40 x 1000 + 300 x 2000) / 340
        assertEq(voting.weightedAverage(ATOM), (uint256(40e18) * 1_000e18 + uint256(300e18) * 2_000e18) / 340e18);
        assertEq(voting.countedWeight(ALICE, ATOM), 40e18, "only the stake that stays is counted");

        // The exit completes 14 days later: MBRN is paid, the count is unchanged.
        vm.warp(block.timestamp + 14 days);
        uint256 m0 = mbrn.balanceOf(ALICE);
        disco.completeUnstake(req);
        assertEq(mbrn.balanceOf(ALICE) - m0, 60e18, "ALICE received her 60 MBRN");
        assertEq(voting.weightedAverage(ATOM), (uint256(40e18) * 1_000e18 + uint256(300e18) * 2_000e18) / 340e18);
        assertEq(voting.countedWeight(ALICE, ATOM), 40e18);
    }

    /// A full exit: the deposit leaves the tally at the request, and its
    /// record is gone after the completion.
    function test_R136_fullUnstake_leavesNothingBehind() public {
        bytes32 a = _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);

        vm.prank(ALICE);
        bytes32 req = disco.requestUnstake(a, 100e18);
        assertEq(voting.weightedAverage(ATOM), 2_000e18, "only BOB is counted");
        vm.warp(block.timestamp + 14 days);
        uint256 m0 = mbrn.balanceOf(ALICE);
        disco.completeUnstake(req);
        assertEq(mbrn.balanceOf(ALICE) - m0, 100e18, "ALICE received her stake");
        (uint256 vt,,,) = voting.countedOf(ATOM, a);
        assertEq(vt, 0, "no record of the removed deposit");
        (, uint256 sumVt) = voting.slotTally(ATOM, 90, 0);
        assertEq(sumVt, 300e18, "the slot's sum holds BOB only");
        assertEq(voting.weightedAverage(ATOM), 2_000e18);
    }

    /// A cancelled request counts again at once.
    function test_R136_cancelUnstake_countsAgainInTheSameTransaction() public {
        bytes32 a = _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);
        vm.prank(ALICE);
        bytes32 req = disco.requestUnstake(a, 100e18);
        assertEq(voting.weightedAverage(ATOM), 2_000e18);
        vm.prank(ALICE);
        disco.cancelUnstake(req);
        assertEq(voting.weightedAverage(ATOM), 1_750e18, "ALICE's stake counts again");
    }

    /// A slash changes the result with no call to the vote contract. The
    /// highest slot loses first, so its voters lose weight.
    function test_R136_slotSlash_movesTheResult_withNoSync() public {
        _depositAt(ALICE, ATOM, 90, 100e18); // first-loss
        _depositAt(BOB, ATOM, 50, 100e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);
        assertEq(voting.weightedAverage(ATOM), 1_500e18, "equal stake: the mean of the two");

        // 60 MBRN is sold. It all comes out of slot 90: ALICE holds 40.
        _slash(ATOM, 60e18);
        assertEq(voting.committedWeight(ALICE, ATOM), 40e18, "ALICE's stake at risk is 40");
        // (40 x 1000 + 100 x 2000) / 140
        assertEq(voting.weightedAverage(ATOM), (uint256(40e18) * 1_000e18 + uint256(100e18) * 2_000e18) / 140e18);
        (, uint256 sumVt) = voting.slotTally(ATOM, 90, 0);
        assertEq(sumVt, 100e18, "the sums were not touched: the slot's rate did the work");
    }

    /// A slash that wipes a slot removes its votes. The slot starts a new
    /// epoch, and stake that enters it later is not counted until it has
    /// aged and is synced.
    function test_R136_slotWipe_removesItsVotes_andTheNewEpochStartsEmpty() public {
        bytes32 a = _depositAt(ALICE, ATOM, 90, 100e18);
        _depositAt(BOB, ATOM, 50, 100e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);

        _slash(ATOM, 100e18); // all of slot 90
        (,,, uint64 epoch) = disco.slotOf(ATOM, 90);
        assertEq(epoch, 1, "slot 90 is in a new epoch");
        assertEq(voting.weightedAverage(ATOM), 2_000e18, "the wiped stake has no vote");

        // CARL enters slot 90 in the new epoch. ALICE's old record is in the
        // dead epoch and gives CARL's stake no vote for her cap.
        _depositAt(CARL, ATOM, 90, 500e18);
        assertEq(voting.weightedAverage(ATOM), 2_000e18, "new stake is not counted for an old vote");
        (uint256 vtDead,) = voting.slotTally(ATOM, 90, 0);
        assertGt(vtDead, 0, "the dead epoch keeps its sums, unread");
        (, uint256 sumVtLive) = voting.slotTally(ATOM, 90, 1);
        assertEq(sumVtLive, 0, "the live epoch starts empty");

        // A sync of ALICE's wiped deposit clears its record.
        bytes32[] memory keys = new bytes32[](1);
        keys[0] = a;
        voting.sync(ATOM, keys);
        (uint256 vt,,,) = voting.countedOf(ATOM, a);
        assertEq(vt, 0, "the wiped deposit's record is cleared");
    }

    /// A deposit younger than the commitment period has no weight. It gains
    /// weight after it has aged and after a sync, which anyone may call.
    function test_R136_unagedDeposit_hasNoWeight_thenCountsAfterAgingAndASync() public {
        _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);

        // ALICE adds 900 MBRN. It is not committed.
        bytes32 fresh = _deposit(ALICE, ATOM, 900e18);
        assertEq(voting.weightedAverage(ATOM), 1_750e18, "the fresh deposit has no weight");
        // A sync before it has aged counts nothing.
        voting.syncVoter(ATOM, ALICE);
        (uint256 vt,,,) = voting.countedOf(ATOM, fresh);
        assertEq(vt, 0, "a sync cannot count an unaged deposit");
        assertEq(voting.weightedAverage(ATOM), 1_750e18);

        // 14 days later it is committed. Until someone syncs, the tally
        // undercounts ALICE: that harms only ALICE.
        _commit();
        assertEq(voting.committedWeight(ALICE, ATOM), 1_000e18, "all of ALICE's stake is committed");
        assertEq(voting.countedWeight(ALICE, ATOM), 100e18, "the tally still counts the first deposit only");
        assertEq(voting.weightedAverage(ATOM), 1_750e18);

        // Anyone syncs. CARL does.
        vm.prank(CARL);
        voting.syncVoter(ATOM, ALICE);
        assertEq(voting.countedWeight(ALICE, ATOM), 1_000e18);
        // (1000 x 1000 + 300 x 2000) / 1300
        assertEq(voting.weightedAverage(ATOM), (uint256(1_000e18) * 1_000e18 + uint256(300e18) * 2_000e18) / 1_300e18);
    }

    /// A deposit that changes owner stops counting for the old owner's
    /// proposal at once. It counts for the new owner's proposal if it has one.
    function test_R136_transfer_movesTheStakeToTheNewOwnersProposal() public {
        bytes32 a = _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);

        // To CARL, who has no proposal: the stake is not counted.
        vm.prank(ALICE);
        disco.updateDeposit(a, CARL, address(0), false);
        assertEq(voting.weightedAverage(ATOM), 2_000e18, "ALICE's proposal has no stake behind it");
        assertEq(voting.proposedCap(ATOM, ALICE), 1_000e18, "her proposal is stored, with no weight");

        // To BOB, who has a proposal: the stake counts for BOB's cap.
        vm.prank(CARL);
        disco.updateDeposit(a, BOB, address(0), false);
        (uint256 vt, uint256 cap,,) = voting.countedOf(ATOM, a);
        assertEq(vt, 100e18, "counted for the new owner");
        assertEq(cap, 2_000e18, "at the new owner's cap");
        assertEq(voting.weightedAverage(ATOM), 2_000e18);
        assertEq(voting.countedWeight(BOB, ATOM), 400e18);
    }

    /// A move to another slot moves the deposit's part of the sums.
    function test_R136_moveDeposit_movesTheSums() public {
        bytes32 a = _depositAt(ALICE, ATOM, 60, 100e18);
        _depositAt(BOB, ATOM, 60, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);

        vm.prank(ALICE);
        disco.moveDeposit(a, 70, false);
        (, uint256 sum60) = voting.slotTally(ATOM, 60, 0);
        (, uint256 sum70) = voting.slotTally(ATOM, 70, 0);
        assertEq(sum60, 300e18, "slot 60 holds BOB only");
        assertEq(sum70, 100e18, "slot 70 holds ALICE");
        assertEq(voting.weightedAverage(ATOM), 1_750e18, "the result is unchanged by the move");
    }

    /// A vote can be cast only on an LtvDisco that calls this contract.
    function test_R136_unwiredDisco_refusesVotes() public {
        DiscoCapVoting other = new DiscoCapVoting(address(disco), address(cdp));
        _deposit(ALICE, ATOM, 100e18);
        _commit();
        vm.prank(ALICE);
        vm.expectRevert(DiscoCapVoting.HookNotWired.selector);
        other.castVote(ATOM, 1_000e18);
        vm.expectRevert(DiscoCapVoting.HookNotWired.selector);
        other.syncVoter(ATOM, ALICE);
    }

    /// Only the LtvDisco may call the hook. The wiring is set once.
    function test_R136_hook_isForTheDiscoOnly_andWiredOnce() public {
        vm.prank(ALICE);
        vm.expectRevert(DiscoCapVoting.NotDisco.selector);
        voting.onDepositChange(ATOM, bytes32(uint256(1)), ALICE);

        assertEq(disco.capVoteHook(), address(voting), "wired in setUp");
        vm.prank(OWNER);
        vm.expectRevert(LtvDisco.CapVoteHookAlreadySet.selector);
        disco.setCapVoteHook(address(cdp));
        vm.prank(ALICE);
        vm.expectRevert();
        disco.setCapVoteHook(address(cdp));
    }

    // -----------------------------------------------------------------
    // R136 — a failing hook cannot block an exit, and a caller cannot make
    // the hook fail by its choice of gas.
    // -----------------------------------------------------------------

    /// The hook is made to revert (fault injected at the call boundary; both
    /// contracts are the real ones). The exit goes through and pays. The
    /// tally is stale until anyone calls `sync`.
    function test_R136_revertingHook_cannotBlockAnExit_andASyncRepairs() public {
        bytes32 a = _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);
        assertEq(voting.weightedAverage(ATOM), 1_750e18);

        vm.mockCallRevert(
            address(voting), abi.encodeWithSelector(DiscoCapVoting.onDepositChange.selector), "hook is broken"
        );
        vm.expectEmit(true, true, false, false, address(disco));
        emit LtvDisco.CapVoteHookFailed(ATOM, a);
        vm.prank(ALICE);
        bytes32 req = disco.requestUnstake(a, 100e18);
        assertEq(disco.depositVotingBalanceOf(a), 0, "the request went through");
        assertEq(voting.weightedAverage(ATOM), 1_750e18, "the tally is stale: this is the failure being shown");

        // The exit completes and pays while the hook is still broken.
        vm.warp(block.timestamp + 14 days);
        uint256 m0 = mbrn.balanceOf(ALICE);
        disco.completeUnstake(req);
        assertEq(mbrn.balanceOf(ALICE) - m0, 100e18, "ALICE received her stake with the hook broken");

        // Even stale, the slot's weight is capped at the MBRN the slot holds:
        // the tally cannot count more stake than is there.
        vm.clearMockedCalls();
        (uint256 slotMbrn,,,) = disco.slotOf(ATOM, 90);
        assertEq(slotMbrn, 300e18, "only BOB's stake is in the slot");
        // sums: 100 x 1000 + 300 x 2000 over 400 VT, on a slot of 300 MBRN.
        assertEq(voting.weightedAverage(ATOM), 1_750e18, "stale record still read, weight capped at 300 MBRN");

        // Anyone repairs it, by the key of the deposit that no longer exists.
        bytes32[] memory keys = new bytes32[](1);
        keys[0] = a;
        vm.prank(CARL);
        voting.sync(ATOM, keys);
        (uint256 vt,,,) = voting.countedOf(ATOM, a);
        assertEq(vt, 0, "the stale record is gone");
        assertEq(voting.weightedAverage(ATOM), 2_000e18, "only BOB is counted");
    }

    /// The next hook call on the same deposit repairs a stale record too.
    function test_R136_staleRecord_isRepairedByTheNextHookCall() public {
        bytes32 a = _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);

        vm.mockCallRevert(
            address(voting), abi.encodeWithSelector(DiscoCapVoting.onDepositChange.selector), "hook is broken"
        );
        vm.prank(ALICE);
        bytes32 req = disco.requestUnstake(a, 100e18);
        assertEq(voting.weightedAverage(ATOM), 1_750e18, "stale");
        vm.clearMockedCalls();

        vm.warp(block.timestamp + 14 days);
        disco.completeUnstake(req); // its hook call works again
        assertEq(voting.weightedAverage(ATOM), 2_000e18, "the completion's hook call repaired the record");
    }

    /// No gas limit lets an exit succeed while its stake stays counted.
    /// A call forwards at most 63/64 of its gas (EIP-150). A voter could try
    /// a limit that starves the hook and still finishes the exit on the rest.
    /// Attacker direction (N10): the voter wants (request landed) AND (stake
    /// still counted). The sweep asserts that pair never occurs.
    function test_R136_noGasLimit_keepsLeavingStakeCounted() public {
        bytes32 a = _deposit(ALICE, ATOM, 100e18);
        _deposit(BOB, ATOM, 300e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(ATOM, 1_000e18);
        vm.prank(BOB);
        voting.castVote(ATOM, 2_000e18);

        uint256 landed;
        uint256 starved;
        uint256 firstLanded;
        uint256 snap = vm.snapshotState();
        for (uint256 gasLimit = 60_000; gasLimit <= 700_000; gasLimit += 1_000) {
            vm.cool(address(voting));
            vm.cool(address(disco));
            vm.prank(ALICE);
            try disco.requestUnstake{gas: gasLimit}(a, 100e18) {
                ++landed;
                if (firstLanded == 0) firstLanded = gasLimit;
                (uint256 vt,,,) = voting.countedOf(ATOM, a);
                assertEq(vt, 0, "the request landed and the stake is still counted");
                assertEq(voting.weightedAverage(ATOM), 2_000e18, "the leaving stake still moves the result");
            } catch (bytes memory err) {
                if (err.length >= 4 && bytes4(err) == LtvDisco.CapVoteHookStarved.selector) ++starved;
            }
            vm.revertToState(snap);
        }
        emit log_named_uint("gas limits tried", 641);
        emit log_named_uint("requests that landed", landed);
        emit log_named_uint("requests refused as starved", starved);
        emit log_named_uint("lowest gas limit that landed", firstLanded);
        assertGt(landed, 0, "with enough gas the request lands");
    }

    /// Worst-case work of the hook, and of `applyCap` with every slot in use.
    function test_R136_gas_hookAndApplyCap_worstCases() public {
        // (1) `applyCap` with a voter in each of the slots 1 to 90.
        for (uint256 s = 1; s <= 90; ++s) {
            _depositAt(ALICE, OSMO, s, 10e18);
        }
        bytes32 a = _depositAt(BOB, ATOM, 60, 100e18);
        _commit();
        vm.prank(ALICE);
        voting.castVote(OSMO, 1_000e18);
        uint256 g = _applyGas(OSMO);
        emit log_named_uint("applyCap gas, 90 occupied slots", g);
        assertLt(g, TX_GAS_CAP / 4, "the slot walk fits in a quarter of a transaction");

        // (2) The hook alone, on the path that writes the most: a counted
        //     deposit moved to an empty slot (two sums cleared, two sums
        //     created, the record rewritten). The move is made with the hook
        //     switched off, so the hook's whole work is left to measure.
        vm.prank(BOB);
        voting.castVote(ATOM, 1_000e18);
        vm.mockCallRevert(
            address(voting), abi.encodeWithSelector(DiscoCapVoting.onDepositChange.selector), "hook is broken"
        );
        vm.prank(BOB);
        disco.moveDeposit(a, 70, false);
        vm.clearMockedCalls();
        vm.cool(address(voting));
        vm.cool(address(disco));
        vm.prank(address(disco));
        uint256 g0 = gasleft();
        voting.onDepositChange(ATOM, a, BOB);
        uint256 hook = g0 - gasleft();
        emit log_named_uint("onDepositChange gas, worst write path, all storage cold", hook);
        (, uint256 sum60) = voting.slotTally(ATOM, 60, 0);
        (, uint256 sum70) = voting.slotTally(ATOM, 70, 0);
        assertEq(sum60, 0, "the old slot's sum is cleared");
        assertEq(sum70, 100e18, "the new slot's sum holds the deposit");
        // `LtvDisco.CAP_VOTE_HOOK_MIN_GAS` is 300,000: a failed hook is
        // accepted only if it had at least that much. The hook needs less
        // than half of it, so a starved hook is always told from a broken one.
        assertLt(hook, 150_000, "the hook needs under half of CAP_VOTE_HOOK_MIN_GAS");

        // (3) An exit path with the hook, as a staker pays it.
        vm.cool(address(voting));
        vm.cool(address(disco));
        vm.prank(BOB);
        g0 = gasleft();
        disco.requestUnstake(a, 100e18);
        emit log_named_uint("requestUnstake gas, counted deposit (hook included)", g0 - gasleft());
    }

    function test_apply_revertsWithNoLiveVotes() public {
        vm.expectRevert(abi.encodeWithSelector(DiscoCapVoting.NoLiveVotes.selector, ATOM));
        voting.applyCap(ATOM);
    }

    function test_constructor_rejectsZeroWiring() public {
        vm.expectRevert(DiscoCapVoting.ZeroAddress.selector);
        new DiscoCapVoting(address(0), address(cdp));
        vm.expectRevert(DiscoCapVoting.ZeroAddress.selector);
        new DiscoCapVoting(address(disco), address(0));
    }
}
