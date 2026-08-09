// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../contracts/LtvDisco.sol";
import {FrontendLens} from "../contracts/lens/FrontendLens.sol";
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
    FrontendLens internal lens;
    MockCapCdp internal cdp;
    DiscoCapVoting internal voting;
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

        MockAuctionCV auction = new MockAuctionCV();
        MockCdpSink sink = new MockCdpSink();

        vm.startPrank(OWNER);
        address[] memory emptyQuotes;
        disco.initialize(
            ACQ, address(auction), address(sink), address(0), address(0), address(0),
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

        lens = new FrontendLens(address(0), address(0), address(0));
        cdp = new MockCapCdp();
        voting = new DiscoCapVoting(address(disco), address(cdp), address(lens));
        cdp.wireVoter(address(voting));
    }

    // ----- helpers -----

    /// @dev `user` deposits `amount` of MBRN into `asset`, self-managed
    ///      (user == manager so the deposit both confers voting weight to
    ///      `user` and counts as that manager's skin).
    function _deposit(address user, bytes32 asset, uint256 amount) internal returns (bytes32 key) {
        vm.prank(user);
        key = disco.submitDeposit(asset, 0, amount, address(0), user, address(0));
    }

    /// @dev deposit managed by `manager` on behalf of owner `user`.
    function _depositManaged(address user, address manager, bytes32 asset, uint256 amount)
        internal
        returns (bytes32 key)
    {
        vm.prank(user);
        key = disco.submitDeposit(asset, 0, amount, address(0), manager, address(0));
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
        (uint256 cap,,,,) = voting.voteOf(ATOM, ALICE);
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
    // Guardrail (d): HP-40 skin metric retrievable alongside the vote.
    // -----------------------------------------------------------------

    function test_d_skinPublishedAlongsideVote() public {
        // ALICE stakes 100 of her own capital and manages 300 of BOB's.
        _deposit(ALICE, ATOM, 100e18); // user==manager==ALICE (skin)
        _depositManaged(BOB, ALICE, ATOM, 300e18); // managed by ALICE, owned by BOB
        _commit();

        vm.prank(ALICE);
        voting.castVote(ATOM, 1000e18);

        (uint256 cap, uint256 weight, uint256 own, uint256 tvl, uint256 ratio) = voting.voteOf(ATOM, ALICE);
        assertEq(cap, 1000e18, "proposal readable");
        assertEq(weight, 100e18, "weight = ALICE's own committed VT");
        // Skin mirrors FrontendLens.managerSkin: own=100, managed TVL=400.
        (uint256 lensOwn, uint256 lensTvl, uint256 lensRatio) = lens.managerSkin(address(disco), ALICE);
        assertEq(own, lensOwn, "skin own matches lens");
        assertEq(tvl, lensTvl, "skin tvl matches lens");
        assertEq(ratio, lensRatio, "skin ratio matches lens");
        assertApproxEqAbs(ratio, 25e16, 1e12, "100/400 = 25% skin");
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

    function test_apply_revertsWithNoLiveVotes() public {
        vm.expectRevert(abi.encodeWithSelector(DiscoCapVoting.NoLiveVotes.selector, ATOM));
        voting.applyCap(ATOM);
    }

    function test_constructor_rejectsZeroWiring() public {
        vm.expectRevert(DiscoCapVoting.ZeroAddress.selector);
        new DiscoCapVoting(address(0), address(cdp), address(lens));
        vm.expectRevert(DiscoCapVoting.ZeroAddress.selector);
        new DiscoCapVoting(address(disco), address(0), address(lens));
        vm.expectRevert(DiscoCapVoting.ZeroAddress.selector);
        new DiscoCapVoting(address(disco), address(cdp), address(0));
    }
}
