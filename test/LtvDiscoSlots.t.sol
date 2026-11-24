// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// Q89 merge (2026-11-15). On the PR #40 line `Collateral.currentMaxLTV` WAS the
// Disco reading (no Collateral glide existed there). On the merged branch the
// same read is `Collateral.targetMaxLTV` — `master` renamed the old body and
// put its own 5 pp / 14 days glide in front of `currentMaxLTV`. Every assertion
// in this file is about the value Collateral TAKES FROM Disco, so each reads
// `targetMaxLTV`. The applied line (`currentMaxLTV`) then also passes
// `master`'s glide: two rate limits in series, which the owner ruled against
// on 2026-11-15 ("keep one"). That is flagged on the board (Q89) and is not
// resolved here.
import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../contracts/LtvDisco.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneMath} from "../contracts/lib/Math.sol";

contract SlotsMockAuction is IAuctionForLtvDisco {
    function startMBRNSale(uint256, bytes32, uint256) external {}
}

/// @title  LtvDiscoSlotsTest
/// @notice Q83 / R57 — unit tests for the LTV slot ladder: stored slots,
///         per-slot pools, the stake-weighted and rate-limited reading, real
///         moves with the lower-LTV delay, the slot-ordered slash, per-slot
///         revenue, and the manipulation bounds.
///         Memo: docs/Q83-DISCO-LTV-SLOTS-DESIGN.md.
/// @dev    The real `Collateral` is wired (no mock stands in for it): ATOM is
///         a registered genesis asset (temp_ltv 60%), OSMO is NOT registered,
///         so its reading is seeded at the target (the unit-fixture path).
///         Clock reads use `vm.getBlockTimestamp()` — under via_ir two
///         `block.timestamp` reads in one test body can fold into one value.
contract LtvDiscoSlotsTest is Test {
    LtvDisco internal disco;
    Collateral internal collateral;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;
    SlotsMockAuction internal auction;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant BOB = address(0xB2);
    address internal constant CAROL = address(0xC3);
    address internal constant MALLORY = address(0xBAD);
    address internal constant ACQ = address(0xACC);
    address internal constant CDP = address(0xCD9);
    address internal constant REVDIST = address(0xDEC);
    address internal constant BUYER = address(0xBEEF);

    bytes32 internal constant ATOM = bytes32("uatom");
    bytes32 internal constant OSMO = bytes32("uosmo");
    uint256 internal constant TEMP_LTV = 60e16;
    uint256 internal constant PP = 1e16;

    function setUp() public {
        vm.warp(1_700_000_000);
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
            affiliateFee: 0,
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        auction = new SlotsMockAuction();

        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0] = Collateral.AssetParams({
            denom: ATOM,
            temp_ltv: TEMP_LTV,
            max_threshold_to_delay: 0,
            oracle_source: address(0),
            enabled: true,
            onboarding_window_end: 0,
            max_ltv_cap: 0 // Q89 merge: master field; 0 = the 90 % default cap
        });
        collateral = new Collateral(OWNER, GOV, genesis);

        vm.startPrank(OWNER);
        collateral.initialize(address(disco), address(disco));
        address[] memory noQuotes;
        disco.initialize(
            ACQ, address(auction), CDP, address(collateral), address(0), address(0), address(0), address(0),
            noQuotes, REVDIST, address(0), address(0)
        );
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        address[5] memory users = [ALICE, BOB, CAROL, MALLORY, ACQ];
        for (uint256 i = 0; i < users.length; ++i) {
            mbrn.mint(users[i], 10_000_000e18);
        }
        cdt.mint(REVDIST, 10_000_000e18);
        vm.stopPrank();

        for (uint256 i = 0; i < users.length; ++i) {
            vm.prank(users[i]);
            mbrn.approve(address(disco), type(uint256).max);
        }
        vm.prank(REVDIST);
        cdt.approve(address(disco), type(uint256).max);
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

    function _dep(address who, bytes32 asset, uint256 slot, uint256 amount) internal returns (bytes32 key) {
        vm.prank(who);
        key = disco.submitDeposit(asset, slot, amount, address(0), address(0));
    }

    function _skip(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
    }

    function _auctionFill(bytes32 asset, uint256 mbrnSold) internal {
        vm.prank(CDP);
        disco.queueAuction(asset, mbrnSold);
        vm.prank(address(auction));
        disco.sendMBRNForSale(asset, mbrnSold, BUYER);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(asset, mbrnSold);
    }

    function _addRevenue(bytes32 asset, uint256 amount) internal {
        vm.prank(REVDIST);
        disco.addRevenue(asset, amount);
    }

    function _slotMbrn(bytes32 asset, uint256 slot) internal view returns (uint256 m) {
        (m,,,) = disco.slotOf(asset, slot);
    }

    /// @dev Book invariants, both directions (equalities).
    function _assertBook(bytes32 asset) internal view {
        uint256 sum;
        uint256 weighted;
        uint256 bm = disco.slotBitmap(asset);
        for (uint256 s = 1; s <= MembraneConstants.MAX_DISCO_SLOT; ++s) {
            uint256 m = _slotMbrn(asset, s);
            sum += m;
            weighted += m * s;
            assertEq((bm >> s) & 1 == 1, m > 0, "bitmap bit <=> slot holds MBRN");
        }
        assertEq(sum, disco.assetTotalMbrn(asset), "sum(slot mbrn) == assetTotalMbrn");
        assertEq(weighted, disco.ltvWeightedMbrn(asset), "sum(slot * mbrn) == ltvWeightedMbrn");
    }

    // -----------------------------------------------------------------
    // 1. stored slot + per-slot totals
    // -----------------------------------------------------------------

    function test_Slot_isStoredAndBooked() public {
        bytes32 key = _dep(ALICE, OSMO, 60, 2_000e18);
        (uint8 slot, uint64 epoch) = disco.depositSlotOf(key);
        assertEq(slot, 60, "deposit slot stored");
        assertEq(epoch, 0);
        (uint256 m, uint256 vt,,) = disco.slotOf(OSMO, 60);
        assertEq(m, 2_000e18);
        assertEq(vt, 2_000e18);
        assertEq(disco.slotBitmap(OSMO), 1 << 60);
        assertEq(disco.ltvWeightedMbrn(OSMO), 60 * 2_000e18);
        assertEq(disco.depositBalanceOf(key), 2_000e18);
        _assertBook(OSMO);
    }

    function test_Slot_invalidSlotReverts() public {
        vm.startPrank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.InvalidSlot.selector, OSMO, 0));
        disco.submitDeposit(OSMO, 0, 10e18, address(0), address(0));
        // R134: the range is 1 to 100 (was 1 to 90).
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.InvalidSlot.selector, OSMO, 101));
        disco.submitDeposit(OSMO, 101, 10e18, address(0), address(0));
        vm.stopPrank();
    }

    function test_Slot_queueBandIsEnforced() public {
        vm.prank(OWNER);
        disco.createQueue(OSMO, 50e16, 80e16);
        vm.startPrank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.InvalidSlot.selector, OSMO, 49));
        disco.submitDeposit(OSMO, 49, 10e18, address(0), address(0));
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.InvalidSlot.selector, OSMO, 81));
        disco.submitDeposit(OSMO, 81, 10e18, address(0), address(0));
        disco.submitDeposit(OSMO, 50, 10e18, address(0), address(0));
        disco.submitDeposit(OSMO, 80, 10e18, address(0), address(0));
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // 2. the reading: stake-weighted, floored, seeded, rate-limited
    // -----------------------------------------------------------------

    function test_TargetLtv_isStakeWeightedMean() public {
        _dep(ALICE, OSMO, 40, 1_000e18);
        _dep(BOB, OSMO, 80, 3_000e18);
        assertEq(disco.targetAverageLTV(OSMO), 70e16);
        // OSMO is not registered in Collateral ⇒ seeded at the first valid
        // target (40%, when Alice's stake reached the floor), gliding to 70.
        assertEq(disco.queryAverageLTV(OSMO), 40e16, "second stake moves the reading by 0 in its block");
        _skip(365 days);
        assertEq(disco.queryAverageLTV(OSMO), 70e16);
    }

    function test_SupplyFloor_noReadingBelowFloor() public {
        _dep(ALICE, OSMO, 90, 999e18);
        assertEq(disco.targetAverageLTV(OSMO), 0, "below the 1,000 MBRN floor: no target");
        assertEq(disco.queryAverageLTV(OSMO), 0, "below the floor: no reading");
        _dep(ALICE, OSMO, 90, 1e18);
        assertEq(disco.targetAverageLTV(OSMO), 90e16);
    }

    function test_SupplyFloor_dustCannotPegRegisteredAsset() public {
        // 1 MBRN at slot 90 on a registered asset: Collateral keeps temp_ltv.
        _dep(MALLORY, ATOM, 90, 1e18);
        assertEq(disco.queryAverageLTV(ATOM), 0);
        assertEq(collateral.targetMaxLTV(ATOM), TEMP_LTV);
    }

    /// @notice The FIRST reading of a registered asset starts at the value
    ///         Collateral already reported (temp_ltv) — crossing the supply
    ///         floor is not a jump either.
    function test_Seed_firstReadingStartsAtTempLtv() public {
        _dep(MALLORY, ATOM, 90, 5_000e18);
        assertEq(disco.targetAverageLTV(ATOM), 90e16, "the vote is 90%");
        assertEq(disco.queryAverageLTV(ATOM), TEMP_LTV, "the reading starts where the asset was");
        assertEq(collateral.targetMaxLTV(ATOM), TEMP_LTV, "Collateral did not move in this block");
        (uint256 applied,, bool seeded) = disco.ltvTrackOf(ATOM);
        assertTrue(seeded);
        assertEq(applied, TEMP_LTV);
    }

    /// @notice R70 — inside the 90-day onboarding window Collateral ignores
    ///         Disco, so the reading must NOT glide there. Otherwise it banks
    ///         up to 32pp that no borrower saw and the asset's LTV steps by
    ///         that much in the block the window ends.
    ///         Attacker direction: UP at the hand-off. Bound, two-sided: the
    ///         value Collateral applies is equal on both sides of the window
    ///         end, then rises by exactly 5pp per 14 days.
    function test_Onboarding_readingIsHeldUntilTheWindowEnds() public {
        disco.bootstrapAssetIfNeeded(OSMO);
        (,,,,, uint64 windowEnd,) = collateral.assets(OSMO);
        assertEq(windowEnd, vm.getBlockTimestamp() + 90 days, "autonomous asset: 90-day window");
        uint256 line = collateral.targetMaxLTV(OSMO);
        assertLe(line, MembraneConstants.MAX_STARTING_LTV);

        _skip(1 days);
        _dep(MALLORY, OSMO, 90, 1_000_000e18);
        (uint256 applied, uint256 checkpointAt, bool seeded) = disco.ltvTrackOf(OSMO);
        assertTrue(seeded);
        assertEq(applied, line, "seeded at the onboarding line");
        assertEq(checkpointAt, windowEnd, "held until the window ends");

        // More stake changes inside the window must not shorten the hold.
        _skip(30 days);
        _dep(ALICE, OSMO, 80, 5_000e18);
        (applied, checkpointAt,) = disco.ltvTrackOf(OSMO);
        assertEq(applied, line, "no glide inside the window");
        assertEq(checkpointAt, windowEnd, "a later stake does not move the hold");

        vm.warp(uint256(windowEnd) - 1);
        assertEq(collateral.targetMaxLTV(OSMO), line, "last second of the window: temp_ltv");
        vm.warp(uint256(windowEnd));
        assertEq(collateral.targetMaxLTV(OSMO), line, "first second after the window: NO step");

        _skip(14 days);
        assertEq(collateral.targetMaxLTV(OSMO), line + 5 * PP, "then exactly 5pp per 14 days");
        _skip(14 days);
        assertEq(collateral.targetMaxLTV(OSMO), line + 10 * PP);
    }

    /// @notice R70, other order — stakers give the asset a reading BEFORE
    ///         Collateral knows it (seed = their vote). When the asset is then
    ///         onboarded the reading is pinned to the onboarding line and
    ///         held, so the hand-off has no step in this order either.
    function test_Onboarding_stakeBeforeRegistrationIsPinnedAtBootstrap() public {
        _dep(MALLORY, OSMO, 90, 1_000_000e18);
        assertEq(disco.queryAverageLTV(OSMO), 90e16, "unregistered asset: the reading is the vote");

        _skip(7 days);
        disco.bootstrapAssetIfNeeded(OSMO);
        (,,,,, uint64 windowEnd,) = collateral.assets(OSMO);
        uint256 line = collateral.targetMaxLTV(OSMO);
        (uint256 applied, uint256 checkpointAt, bool seeded) = disco.ltvTrackOf(OSMO);
        assertTrue(seeded);
        assertEq(applied, line, "pinned to the onboarding line");
        assertEq(checkpointAt, windowEnd);

        vm.warp(uint256(windowEnd));
        assertEq(collateral.targetMaxLTV(OSMO), line, "no step at the hand-off");
        _skip(14 days);
        assertEq(collateral.targetMaxLTV(OSMO), line + 5 * PP);
    }

    /// @notice MANIPULATION — a flash stake cannot RAISE the LTV.
    ///         Attacker direction: UP (borrow more than stakers agreed to
    ///         back). Bound, two-sided: over any `dt` the reading rises by at
    ///         most 5pp * dt / 14d and never falls below where it was.
    function test_Manipulation_flashStakeCannotRaiseLtv() public {
        _dep(ALICE, ATOM, 50, 5_000e18);
        _skip(365 days);
        assertEq(collateral.targetMaxLTV(ATOM), 50e16, "settled at the honest vote");

        // Mallory stakes 200x the honest stake at the top slot.
        _dep(MALLORY, ATOM, 90, 1_000_000e18);
        assertGt(disco.targetAverageLTV(ATOM), 89e16, "the vote itself did move");

        // Same block: nothing.
        assertEq(collateral.targetMaxLTV(ATOM), 50e16, "0 movement in the stake's own block");

        // One hour, one day, one period: at most the allowance, never below.
        _skip(1 hours);
        uint256 r = collateral.targetMaxLTV(ATOM);
        assertLe(r, 50e16 + (5 * PP * 1 hours) / 14 days, "<= 5pp * 1h/14d");
        assertGe(r, 50e16, "never below the pre-stake reading");

        _skip(1 days - 1 hours);
        r = collateral.targetMaxLTV(ATOM);
        assertLe(r, 50e16 + (5 * PP * 1 days) / 14 days, "<= 5pp * 1d/14d");
        assertGe(r, 50e16);

        _skip(13 days);
        assertEq(collateral.targetMaxLTV(ATOM), 55e16, "exactly 5pp after one 14-day period");
    }

    /// @notice MANIPULATION — a flash stake cannot CUT the LTV either.
    ///         Attacker direction: DOWN (push borrowers over their line and
    ///         liquidate them).
    function test_Manipulation_flashStakeCannotCutLtv() public {
        _dep(ALICE, ATOM, 80, 5_000e18);
        _skip(365 days);
        assertEq(collateral.targetMaxLTV(ATOM), 80e16);

        _dep(MALLORY, ATOM, 1, 1_000_000e18);
        assertLt(disco.targetAverageLTV(ATOM), 2e16, "the vote itself collapsed");
        assertEq(collateral.targetMaxLTV(ATOM), 80e16, "0 movement in the stake's own block");

        _skip(1 days);
        uint256 r = collateral.targetMaxLTV(ATOM);
        assertGe(r, 80e16 - (5 * PP * 1 days) / 14 days - 1, ">= reading - 5pp * 1d/14d");
        assertLe(r, 80e16, "never above the pre-stake reading");

        _skip(13 days);
        assertEq(collateral.targetMaxLTV(ATOM), 75e16, "exactly 5pp after one 14-day period");
    }

    /// @notice Idle time banks nothing: a year of quiet does not let the next
    ///         stake jump the reading.
    function test_Glide_idleTimeBanksNothing() public {
        _dep(ALICE, ATOM, 50, 5_000e18);
        _skip(3 * 365 days);
        _dep(MALLORY, ATOM, 90, 1_000_000e18);
        assertEq(collateral.targetMaxLTV(ATOM), 50e16);
        _skip(14 days);
        assertEq(collateral.targetMaxLTV(ATOM), 55e16);
    }

    /// @notice Repeated pokes (each stake is a checkpoint) neither speed the
    ///         glide up nor stall it.
    function test_Glide_pokingDoesNotChangeTheSlope() public {
        _dep(ALICE, ATOM, 50, 5_000e18);
        _skip(365 days);
        _dep(MALLORY, ATOM, 90, 1_000_000e18);
        uint256 target0 = disco.targetAverageLTV(ATOM);
        for (uint256 i = 0; i < 14; ++i) {
            _skip(1 days);
            _dep(BOB, ATOM, target0 / PP, 1e18); // tiny, at about the average: a pure poke
        }
        uint256 r = collateral.targetMaxLTV(ATOM);
        assertLe(r, 55e16, "pokes cannot exceed 5pp per 14d");
        assertGe(r, 55e16 - 14, "pokes cannot stall it either (1 wei floor per poke)");
    }

    function testFuzz_Manipulation_readingMovesAtMostTheAllowance(
        uint256 honest,
        uint256 attack,
        uint8 honestSlot,
        uint8 attackSlot,
        uint32 dt
    ) public {
        honest = bound(honest, 1_000e18, 1_000_000e18);
        attack = bound(attack, 1e18, 9_000_000e18);
        uint256 hs = bound(honestSlot, 1, 90);
        uint256 as_ = bound(attackSlot, 1, 90);
        uint256 wait = bound(dt, 0, 400 days);

        _dep(ALICE, OSMO, hs, honest);
        uint256 before = disco.queryAverageLTV(OSMO);
        assertEq(before, hs * PP);

        _dep(MALLORY, OSMO, as_, attack);
        assertEq(disco.queryAverageLTV(OSMO), before, "same block: 0");

        _skip(wait);
        uint256 r = disco.queryAverageLTV(OSMO);
        uint256 allowance = (5 * PP * wait) / 14 days;
        uint256 lo = before > allowance ? before - allowance : 0;
        assertLe(r, before + allowance, "upper bound");
        assertGe(r, lo, "lower bound");
        // And it stays between the two votes.
        uint256 loSlot = (hs < as_ ? hs : as_) * PP;
        uint256 hiSlot = (hs < as_ ? as_ : hs) * PP;
        assertGe(r, loSlot);
        assertLe(r, hiSlot);
    }

    // -----------------------------------------------------------------
    // 3. moves
    // -----------------------------------------------------------------

    function test_MoveDeposit_upIsRealAndImmediate() public {
        bytes32 key = _dep(ALICE, OSMO, 50, 2_000e18);
        _dep(BOB, OSMO, 50, 2_000e18);
        assertEq(disco.targetAverageLTV(OSMO), 50e16);

        vm.prank(ALICE);
        disco.moveDeposit(key, 70, false);

        (uint8 slot,) = disco.depositSlotOf(key);
        assertEq(slot, 70, "the SAME key now sits in slot 70");
        assertEq(_slotMbrn(OSMO, 50), 2_000e18);
        assertEq(_slotMbrn(OSMO, 70), 2_000e18);
        assertEq(disco.targetAverageLTV(OSMO), 60e16, "the vote moved");
        assertEq(disco.queryAverageLTV(OSMO), 50e16, "the reading did not, in this block");
        assertEq(disco.depositBalanceOf(key), 2_000e18, "no value lost in the move");
        _assertBook(OSMO);
    }

    /// @notice The direction comes from the stored slot — a caller cannot
    ///         skip the delay by passing `isLowerLTV = false`.
    function test_MoveDeposit_lowerDirectForbidden() public {
        bytes32 key = _dep(ALICE, OSMO, 80, 2_000e18);
        vm.startPrank(ALICE);
        vm.expectRevert(LtvDisco.LowerLTVMoveDirectForbidden.selector);
        disco.moveDeposit(key, 40, false);
        vm.expectRevert(LtvDisco.LowerLTVMoveDirectForbidden.selector);
        disco.moveDeposit(key, 40, true);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.InvalidSlot.selector, OSMO, 80));
        disco.moveDeposit(key, 80, false);
        vm.stopPrank();
    }

    function test_LowerMove_waitsThenMovesTheStake() public {
        bytes32 key = _dep(ALICE, OSMO, 80, 2_000e18);
        vm.prank(ALICE);
        uint256 id = disco.requestLowerLTVMove(key, OSMO, 80, 40, 0);

        // During the wait: still in slot 80 for the vote.
        assertEq(disco.targetAverageLTV(OSMO), 80e16);
        assertEq(_slotMbrn(OSMO, 80), 2_000e18);

        // Too early.
        vm.expectRevert();
        disco.executeLowerLTVMove(id);

        _skip(14 days);
        disco.executeLowerLTVMove(id); // permissionless
        (uint8 slot,) = disco.depositSlotOf(key);
        assertEq(slot, 40);
        assertEq(_slotMbrn(OSMO, 80), 0);
        assertEq(_slotMbrn(OSMO, 40), 2_000e18);
        assertEq(disco.targetAverageLTV(OSMO), 40e16);
        _assertBook(OSMO);
    }

    function test_LowerMove_expiresAfterTheWindow() public {
        bytes32 key = _dep(ALICE, OSMO, 80, 2_000e18);
        vm.prank(ALICE);
        uint256 id = disco.requestLowerLTVMove(key, OSMO, 80, 40, 0);
        _skip(16 days + 1);
        vm.expectRevert();
        disco.executeLowerLTVMove(id);
        (uint8 slot,) = disco.depositSlotOf(key);
        assertEq(slot, 80, "an expired intent moves nothing");
    }

    function test_LowerMove_rejectsWrongAssetSlotOrPartial() public {
        bytes32 key = _dep(ALICE, OSMO, 80, 2_000e18);
        vm.startPrank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.IntentMismatch.selector, key));
        disco.requestLowerLTVMove(key, ATOM, 80, 40, 0);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.IntentMismatch.selector, key));
        disco.requestLowerLTVMove(key, OSMO, 70, 40, 0);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.InvalidSlot.selector, OSMO, 85));
        disco.requestLowerLTVMove(key, OSMO, 80, 85, 0);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.PartialMoveUnsupported.selector, 1e18, 2_000e18));
        disco.requestLowerLTVMove(key, OSMO, 80, 40, 1e18);
        vm.stopPrank();
    }

    /// @notice A staker who voted high stays FIRST-LOSS in the high slot until
    ///         the lower move executes — the intent is not an exit.
    ///         Attacker direction: out of the slash order before the loss.
    function test_LowerMove_stillFirstLossUntilExecuted() public {
        bytes32 aKey = _dep(ALICE, OSMO, 80, 1_000e18);
        bytes32 bKey = _dep(BOB, OSMO, 50, 1_000e18);
        vm.prank(ALICE);
        uint256 id = disco.requestLowerLTVMove(aKey, OSMO, 80, 40, 0);

        _skip(7 days);
        // Bad debt lands during the wait. Alice is still in slot 80.
        vm.prank(CDP);
        disco.queueAuction(OSMO, 600e18);

        // She cannot execute while the auction is active, even in-window.
        _skip(7 days);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, OSMO));
        disco.executeLowerLTVMove(id);

        vm.prank(address(auction));
        disco.sendMBRNForSale(OSMO, 600e18, BUYER);

        assertEq(disco.depositBalanceOf(aKey), 400e18, "the high voter took the whole loss");
        assertEq(disco.depositBalanceOf(bKey), 1_000e18, "the low voter lost nothing");
    }

    function test_Move_blockedWhilePendingUnstake() public {
        bytes32 key = _dep(ALICE, OSMO, 50, 2_000e18);
        vm.startPrank(ALICE);
        disco.requestUnstake(key, 500e18);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.DepositHasPendingUnstake.selector, key));
        disco.moveDeposit(key, 70, false);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // 4. the slot-ordered slash
    // -----------------------------------------------------------------

    /// @notice The highest LTV slot loses first; a lower slot is touched only
    ///         once every higher slot is empty (Rust execute.rs:1789-1807).
    function test_Slash_highestSlotLosesFirst() public {
        bytes32 aKey = _dep(ALICE, OSMO, 80, 1_000e18);
        bytes32 bKey = _dep(BOB, OSMO, 50, 1_000e18);
        bytes32 cKey = _dep(CAROL, OSMO, 20, 1_000e18);

        _auctionFill(OSMO, 600e18);
        assertEq(disco.depositBalanceOf(aKey), 400e18);
        assertEq(disco.depositBalanceOf(bKey), 1_000e18);
        assertEq(disco.depositBalanceOf(cKey), 1_000e18);
        _assertBook(OSMO);

        // 700 more: wipes the rest of slot 80 (400) and takes 300 from slot 50.
        _auctionFill(OSMO, 700e18);
        assertEq(disco.depositBalanceOf(aKey), 0, "slot 80 wiped");
        assertEq(disco.depositBalanceOf(bKey), 700e18);
        assertEq(disco.depositBalanceOf(cKey), 1_000e18, "the lowest voter is last-loss");
        assertEq(disco.assetTotalMbrn(OSMO), 1_700e18);
        assertEq(mbrn.balanceOf(address(disco)), 1_700e18, "balance == book (no stranded MBRN)");
        _assertBook(OSMO);
    }

    /// @notice After a slash the vote falls: the top voters lost their weight.
    function test_Slash_lowersTheVote() public {
        _dep(ALICE, OSMO, 80, 1_000e18);
        _dep(BOB, OSMO, 40, 1_000e18);
        assertEq(disco.targetAverageLTV(OSMO), 60e16);
        _auctionFill(OSMO, 1_000e18);
        assertEq(disco.targetAverageLTV(OSMO), 40e16, "only the 40% voters remain");
        // ...and the reading only glides there.
        assertEq(disco.queryAverageLTV(OSMO), 80e16, "seeded at Alice's 80 (first stake); it glides down from here");
    }

    /// @notice A wiped slot restarts 1:1 for the next depositor; the wiped
    ///         deposit stays at zero and cannot ride the newcomer.
    function test_Slash_wipedSlotRestartsAndOldDepositStaysZero() public {
        bytes32 aKey = _dep(ALICE, OSMO, 80, 1_000e18);
        _dep(BOB, OSMO, 50, 5_000e18);
        _auctionFill(OSMO, 1_000e18);
        (,,, uint64 epoch) = disco.slotOf(OSMO, 80);
        assertEq(epoch, 1, "epoch bumped on wipe");

        bytes32 cKey = _dep(CAROL, OSMO, 80, 2_000e18);
        assertEq(disco.depositBalanceOf(cKey), 2_000e18, "newcomer enters 1:1");
        assertEq(disco.depositBalanceOf(aKey), 0, "the wiped deposit does not share the newcomer's MBRN");
        assertEq(disco.userBalanceOf(ALICE, OSMO), 0);
        assertEq(disco.voterStakeIn(OSMO, ALICE), 0, "no stake, no vote weight");

        // Alice can clear her dead deposit; it pays nothing and takes nothing.
        vm.startPrank(ALICE);
        bytes32 req = disco.requestUnstake(aKey, 1_000e18);
        vm.stopPrank();
        _skip(14 days);
        uint256 balBefore = mbrn.balanceOf(ALICE);
        disco.completeUnstake(req);
        assertEq(mbrn.balanceOf(ALICE), balBefore, "nothing paid for a wiped deposit");
        assertEq(disco.depositBalanceOf(cKey), 2_000e18, "Carol untouched");
        _assertBook(OSMO);
    }

    /// @notice A fill chosen to leave 1 wei in a slot does not leave a
    ///         1e21-VT-per-wei pool behind: below 1 MBRN per 1e9 VT the slot
    ///         is wiped.
    function test_Slash_rateFloorWipesSlot() public {
        bytes32 aKey = _dep(ALICE, OSMO, 80, 1_000e18);
        _dep(BOB, OSMO, 50, 5_000e18);
        _auctionFill(OSMO, 1_000e18 - 1);
        (uint256 m, uint256 vt,, uint64 epoch) = disco.slotOf(OSMO, 80);
        assertEq(vt, 0, "vault tokens voided");
        assertEq(epoch, 1);
        assertEq(m, 1, "the 1 wei residue stays booked in the slot");
        assertEq(disco.depositBalanceOf(aKey), 0);
        _assertBook(OSMO);
        // The next depositor mints 1:1 (and inherits the wei).
        bytes32 cKey = _dep(CAROL, OSMO, 80, 100e18);
        assertEq(disco.depositBalanceOf(cKey), 100e18 + 1);
    }

    function test_Slash_frozenDuringAuction_noDepositMoveOrUnstake() public {
        bytes32 key = _dep(ALICE, OSMO, 50, 2_000e18);
        vm.prank(CDP);
        disco.queueAuction(OSMO, 100e18);
        vm.startPrank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, OSMO));
        disco.submitDeposit(OSMO, 90, 10e18, address(0), address(0));
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, OSMO));
        disco.moveDeposit(key, 90, false);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.AssetFrozenForAuction.selector, OSMO));
        disco.requestUnstake(key, 1e18);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // 5. revenue per slot
    // -----------------------------------------------------------------

    function test_Revenue_oneSlotIsProRata() public {
        _dep(ALICE, OSMO, 60, 1_000e18);
        _dep(BOB, OSMO, 60, 3_000e18);
        _addRevenue(OSMO, 400e18);
        assertEq(disco.pendingRevenueOf(ALICE, OSMO), 100e18);
        assertEq(disco.pendingRevenueOf(BOB, OSMO), 300e18);
        uint256 before = cdt.balanceOf(ALICE);
        disco.claimRevenueForUser(ALICE, OSMO);
        assertEq(cdt.balanceOf(ALICE) - before, 100e18, "CDT actually arrived");
        assertEq(disco.pendingRevenueOf(ALICE, OSMO), 0);
    }

    /// @notice First-loss stake earns more per token: two equal slots split
    ///         sqrt(1/2) : 1 - sqrt(1/2).
    function test_Revenue_firstLossSlotEarnsMore() public {
        _dep(ALICE, OSMO, 80, 1_000e18);
        _dep(BOB, OSMO, 50, 1_000e18);
        _addRevenue(OSMO, 1_000e18);
        uint256 a = disco.pendingRevenueOf(ALICE, OSMO);
        uint256 b = disco.pendingRevenueOf(BOB, OSMO);
        assertApproxEqRel(a, 707_106781186547524400, 1e12, "top slot: sqrt(1000)/sqrt(2000)");
        assertApproxEqRel(b, 292_893218813452475600, 1e12);
        assertLe(a + b, 1_000e18, "never pays out more than was booked");
        assertGe(a + b, 1_000e18 - 1e12, "and strands only rounding dust");
    }

    /// @notice The Rust formula gives 1 MBRN alone in a slot above three
    ///         1,000-MBRN slots 31.5% of the revenue. Here it earns the
    ///         first-loss price of 1 MBRN of depth: sqrt(1/3001) = 1.83%.
    ///         Attacker direction: UP (revenue share per unit of stake).
    function test_Revenue_dustSlotEarnsDust() public {
        _dep(ALICE, OSMO, 62, 1_000e18);
        _dep(BOB, OSMO, 61, 1_000e18);
        _dep(CAROL, OSMO, 60, 1_000e18);
        _dep(MALLORY, OSMO, 90, 1e18);
        _addRevenue(OSMO, 1_000e18);
        uint256 m = disco.pendingRevenueOf(MALLORY, OSMO);
        assertApproxEqRel(m, 18_254376440992568000, 1e12, "sqrt(1/3001) of the revenue");
        assertLt(m, 20e18, "far below the 315 CDT the Rust per-slot weight would pay");
    }

    /// @notice Splitting the same top stake over many slots earns exactly what
    ///         one slot earns (to rounding): no reward for slot-sybiling.
    function test_Revenue_splittingStakeOverSlotsEarnsNothingExtra() public {
        // World A: Mallory holds 21 MBRN in ONE slot above 3,000 honest MBRN.
        _dep(ALICE, OSMO, 60, 3_000e18);
        _dep(MALLORY, OSMO, 90, 21e18);
        _addRevenue(OSMO, 1_000e18);
        uint256 oneSlot = disco.pendingRevenueOf(MALLORY, OSMO);

        // World B (other asset): the same 21 MBRN as 1 MBRN in 21 slots.
        _dep(ALICE, ATOM, 60, 3_000e18);
        for (uint256 s = 70; s <= 90; ++s) {
            _dep(MALLORY, ATOM, s, 1e18);
        }
        _addRevenue(ATOM, 1_000e18);
        uint256 manySlots = disco.pendingRevenueOf(MALLORY, ATOM);

        assertApproxEqRel(manySlots, oneSlot, 1e12, "split-invariant");
        assertApproxEqRel(oneSlot, 83_374700077142840000, 1e12, "sqrt(21/3021) = 8.34%");
    }

    /// @notice A fresh deposit earns only revenue booked after it (C2).
    function test_Revenue_freshDepositCannotClaimOldRevenue() public {
        _dep(ALICE, OSMO, 60, 1_000e18);
        _addRevenue(OSMO, 100e18);
        _dep(MALLORY, OSMO, 60, 1_000_000e18);
        assertEq(disco.pendingRevenueOf(MALLORY, OSMO), 0);
        assertEq(disco.pendingRevenueOf(ALICE, OSMO), 100e18);
    }

    /// @notice A deposit wiped by a slash keeps the revenue it had earned and
    ///         earns nothing afterwards.
    function test_Revenue_wipedDepositKeepsWhatItEarnedOnly() public {
        _dep(ALICE, OSMO, 80, 1_000e18);
        _dep(BOB, OSMO, 50, 1_000e18);
        _addRevenue(OSMO, 1_000e18);
        uint256 earned = disco.pendingRevenueOf(ALICE, OSMO);
        assertGt(earned, 700e18);

        _auctionFill(OSMO, 1_000e18); // wipes slot 80
        _addRevenue(OSMO, 1_000e18); // all to Bob now
        assertEq(disco.pendingRevenueOf(ALICE, OSMO), earned, "kept, not grown");

        uint256 before = cdt.balanceOf(ALICE);
        disco.claimRevenueForUser(ALICE, OSMO);
        assertEq(cdt.balanceOf(ALICE) - before, earned);
        assertEq(disco.pendingRevenueOf(ALICE, OSMO), 0, "no double claim");
    }

    function test_Revenue_moveSettlesFirstThenEarnsAtNewSlot() public {
        bytes32 key = _dep(ALICE, OSMO, 50, 1_000e18);
        _dep(BOB, OSMO, 50, 1_000e18);
        _addRevenue(OSMO, 200e18);
        uint256 before = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        disco.moveDeposit(key, 80, false);
        assertEq(cdt.balanceOf(ALICE) - before, 100e18, "revenue earned in the old slot is paid at the move");
        _addRevenue(OSMO, 1_000e18);
        assertGt(disco.pendingRevenueOf(ALICE, OSMO), disco.pendingRevenueOf(BOB, OSMO), "now first-loss, now paid more");
    }

    function test_Revenue_noClaimantsReverts() public {
        vm.prank(REVDIST);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.NoClaimantsForAsset.selector, OSMO));
        disco.addRevenue(OSMO, 1e18);
    }

    function test_SlotRevenueWeights_sumToAtMostOne() public {
        _dep(ALICE, OSMO, 80, 1_000e18);
        _dep(BOB, OSMO, 50, 3_000e18);
        (uint256[] memory ids, uint256[] memory w) = disco.slotRevenueWeights(OSMO);
        assertEq(ids.length, 2);
        assertEq(ids[0], 80);
        assertEq(ids[1], 50);
        assertApproxEqRel(w[0], 5e17, 1e9, "sqrt(1000/4000) = 0.5");
        assertLe(w[0] + w[1], 1e18, "weights never sum above 1");
        assertGe(w[0] + w[1], 1e18 - 2);
    }

    // -----------------------------------------------------------------
    // 6. stake reads (votes, cap votes) are effective MBRN
    // -----------------------------------------------------------------

    /// @notice After a slash, vault tokens are worth different MBRN in
    ///         different slots. Stake must be MBRN, or a deposit into a
    ///         heavily slashed slot would mint cheap weight.
    ///         Attacker direction: UP (vote weight per MBRN at risk).
    function test_VoteStake_isEffectiveMbrnAcrossSlots() public {
        bytes32 aKey = _dep(ALICE, OSMO, 80, 1_000e18);
        _dep(BOB, OSMO, 50, 1_000e18);
        _auctionFill(OSMO, 990e18); // slot 80 keeps 10 MBRN for 1,000 VT

        assertEq(disco.voterStakeIn(OSMO, ALICE), 10e18, "Alice: what she has left");
        assertEq(disco.voterStakeIn(OSMO, BOB), 1_000e18);

        // Mallory deposits 10 MBRN into the slashed slot: 1,000 VT, 10 MBRN of stake.
        bytes32 mKey = _dep(MALLORY, OSMO, 80, 10e18);
        (,,, uint256 vt,,,) = disco.backingDeposits(mKey);
        assertEq(vt, 1_000e18, "vault tokens are cheap in a slashed slot...");
        assertEq(disco.voterStakeIn(OSMO, MALLORY), 10e18, "...but stake is MBRN");
        assertEq(disco.depositVotingBalanceOf(mKey), 10e18);
        assertEq(disco.depositBalanceOf(aKey), 10e18, "Alice is not diluted by the newcomer");
    }

    function test_VoteStake_netsPendingUnstakePerDeposit() public {
        bytes32 k1 = _dep(ALICE, OSMO, 80, 1_000e18);
        bytes32 k2 = _dep(ALICE, OSMO, 40, 3_000e18);
        assertEq(disco.voterStakeIn(OSMO, ALICE), 4_000e18);
        vm.prank(ALICE);
        bytes32 req = disco.requestUnstake(k2, 1_000e18);
        assertEq(disco.voterStakeIn(OSMO, ALICE), 3_000e18);
        assertEq(disco.depositVotingBalanceOf(k2), 2_000e18);
        assertEq(disco.depositVotingBalanceOf(k1), 1_000e18);
        assertEq(disco.userBalanceOf(ALICE, OSMO), 4_000e18, "still owned until completed");
        vm.prank(ALICE);
        disco.cancelUnstake(req);
        assertEq(disco.voterStakeIn(OSMO, ALICE), 4_000e18);
    }

    // -----------------------------------------------------------------
    // 7. unstake at the slot rate
    // -----------------------------------------------------------------

    function test_Unstake_paysTheSlotRateAndRecordsThePayout() public {
        bytes32 aKey = _dep(ALICE, OSMO, 80, 1_000e18);
        _dep(BOB, OSMO, 50, 1_000e18);
        _auctionFill(OSMO, 250e18); // slot 80: 750 MBRN for 1,000 VT

        vm.prank(ALICE);
        bytes32 req = disco.requestUnstake(aKey, 1_000e18);
        _skip(14 days);
        uint256 before = mbrn.balanceOf(ALICE);
        disco.completeUnstake(req);
        assertEq(mbrn.balanceOf(ALICE) - before, 750e18, "MBRN actually paid at the slot rate");
        assertEq(disco.completedUnstakePayout(req), 750e18);
        assertEq(disco.targetAverageLTV(OSMO), 50e16, "the vote left with the stake");
        _assertBook(OSMO);
    }

    /// @notice MBRN yield from the auction is credited pro-rata to slot MBRN:
    ///         every slot's rate rises by the same factor and the vote does
    ///         not move (Rust execute.rs:1348-1351). MBRN actually arrives.
    function test_DepositTokenRevenue_proRataAcrossSlots_voteUnchanged() public {
        bytes32 aKey = _dep(ALICE, OSMO, 80, 1_000e18);
        bytes32 bKey = _dep(BOB, OSMO, 40, 3_000e18);
        uint256 voteBefore = disco.targetAverageLTV(OSMO);

        vm.prank(OWNER);
        mbrn.mint(address(auction), 400e18);
        vm.startPrank(address(auction));
        mbrn.approve(address(disco), 400e18);
        uint256 held = mbrn.balanceOf(address(disco));
        disco.addDepositTokenRevenue(OSMO, 400e18);
        vm.stopPrank();

        assertEq(mbrn.balanceOf(address(disco)) - held, 400e18, "MBRN arrived");
        assertEq(disco.depositBalanceOf(aKey), 1_100e18, "+10% in slot 80");
        assertEq(disco.depositBalanceOf(bKey), 3_300e18, "+10% in slot 40");
        assertEq(disco.targetAverageLTV(OSMO), voteBefore, "pro-rata yield leaves the vote where it was");
        _assertBook(OSMO);
    }

    // -----------------------------------------------------------------
    // 8. acquisition path, ownership change
    // -----------------------------------------------------------------

    /// @notice `Acquisition.submitDeposit` forwards slot 0. That stake joins
    ///         the slot at the asset's current average: it does not move the vote.
    function test_Acquisition_slotZeroIsNeutral() public {
        _dep(ALICE, OSMO, 40, 1_000e18);
        _dep(BOB, OSMO, 80, 3_000e18);
        assertEq(disco.targetAverageLTV(OSMO), 70e16);
        vm.prank(ACQ);
        disco.depositOnBehalf(OSMO, 0, 1_000_000e18, CAROL, address(0));
        assertEq(disco.targetAverageLTV(OSMO), 70e16, "a huge acquisition deposit left the vote where it was");
        assertEq(_slotMbrn(OSMO, 70), 1_000_000e18);
    }

    function test_UpdateDeposit_paysOldOwnerAndBlocksWithPendingUnstake() public {
        bytes32 key = _dep(ALICE, OSMO, 60, 1_000e18);
        _addRevenue(OSMO, 50e18);
        uint256 before = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        disco.updateDeposit(key, BOB, address(0), false);
        assertEq(cdt.balanceOf(ALICE) - before, 50e18, "revenue earned before the hand-over goes to the old owner");
        assertEq(disco.pendingRevenueOf(BOB, OSMO), 0);
        assertEq(disco.userBalanceOf(BOB, OSMO), 1_000e18);
        assertEq(disco.userBalanceOf(ALICE, OSMO), 0);

        vm.startPrank(BOB);
        disco.requestUnstake(key, 100e18);
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.DepositHasPendingUnstake.selector, key));
        disco.updateDeposit(key, ALICE, address(0), false);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // 9. differential — a transliteration of the Rust reference
    // -----------------------------------------------------------------

    /// @dev Rust `query_average_ltvs` (query.rs:613-647), integer form:
    ///      floor( Σ(pct * 1e16 * dep) / Σ dep ).
    function _rustAverage(uint256[] memory pct, uint256[] memory dep) internal pure returns (uint256) {
        uint256 num;
        uint256 den;
        for (uint256 i = 0; i < pct.length; ++i) {
            if (dep[i] == 0) continue;
            num += pct[i] * 1e16 * dep[i];
            den += dep[i];
        }
        return den == 0 ? 0 : num / den;
    }

    /// @dev Rust `add_bad_debt` slot walk (execute.rs:1789-1807): slots are
    ///      sorted DESCENDING by LTV; each is emptied before the next.
    function _rustSlash(uint256[] memory pct, uint256[] memory dep, uint256 amount)
        internal
        pure
        returns (uint256[] memory out)
    {
        out = new uint256[](dep.length);
        for (uint256 i = 0; i < dep.length; ++i) {
            out[i] = dep[i];
        }
        uint256 remaining = amount;
        for (uint256 s = 100; s >= 1 && remaining > 0; --s) {
            for (uint256 i = 0; i < pct.length; ++i) {
                if (pct[i] != s || out[i] == 0) continue;
                uint256 take = remaining < out[i] ? remaining : out[i];
                out[i] -= take;
                remaining -= take;
            }
        }
    }

    function testFuzz_Differential_averageAndSlashMatchRust(
        uint256[6] memory amounts,
        uint8[6] memory slotSeeds,
        uint256 slashSeed
    ) public {
        uint256[] memory pct = new uint256[](6);
        uint256[] memory dep = new uint256[](6);
        uint256 total;
        // Six distinct slots so each maps to one Rust slot.
        for (uint256 i = 0; i < 6; ++i) {
            pct[i] = 1 + (uint256(slotSeeds[i]) % 15) + i * 15; // 1..15, 16..30, ...
            dep[i] = bound(amounts[i], 1e18, 500_000e18);
            total += dep[i];
            _dep(ALICE, OSMO, pct[i], dep[i]);
        }
        if (total >= MembraneConstants.MIN_DISCO_LTV_SUPPLY) {
            assertEq(disco.targetAverageLTV(OSMO), _rustAverage(pct, dep), "average == Rust query_average_ltvs");
        }

        uint256 slash = bound(slashSeed, 1, total);
        uint256[] memory expected = _rustSlash(pct, dep, slash);
        _auctionFill(OSMO, slash);
        uint256 left;
        for (uint256 i = 0; i < 6; ++i) {
            assertEq(_slotMbrn(OSMO, pct[i]), expected[i], "slot MBRN after slash == Rust add_bad_debt walk");
            left += expected[i];
        }
        assertEq(left, total - slash);
        _assertBook(OSMO);
        if (left >= MembraneConstants.MIN_DISCO_LTV_SUPPLY) {
            assertEq(disco.targetAverageLTV(OSMO), _rustAverage(pct, expected), "post-slash average == Rust");
        }
    }

    // -----------------------------------------------------------------
    // 10. conservation under a mixed sequence (two-sided)
    // -----------------------------------------------------------------

    /// @notice MBRN: balance == book after every step (equality — above means
    ///         stranded stake, below means an insolvent exit). CDT: claims
    ///         never exceed what was booked and strand only rounding dust.
    function testFuzz_Conservation_mixedSequence(uint256 seed) public {
        address[3] memory who = [ALICE, BOB, CAROL];
        bytes32[] memory keys = new bytes32[](12);
        uint256 nKeys;
        uint256 booked;
        for (uint256 step = 0; step < 24; ++step) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            uint256 op = seed % 5;
            address u = who[(seed >> 8) % 3];
            uint256 slot = 1 + ((seed >> 16) % 90);
            if (op <= 1 && nKeys < 12) {
                keys[nKeys++] = _dep(u, OSMO, slot, 1_000e18 + ((seed >> 32) % 9_000e18));
            } else if (op == 2 && nKeys > 0) {
                bytes32 k = keys[(seed >> 40) % nKeys];
                (address owner_,,,,,, bool exists) = disco.backingDeposits(k);
                (uint8 cur,) = disco.depositSlotOf(k);
                if (exists && slot > cur && disco.depositBalanceOf(k) > 0) {
                    vm.prank(owner_);
                    disco.moveDeposit(k, slot, false);
                }
            } else if (op == 3 && disco.assetTotalMbrn(OSMO) > 0) {
                uint256 amt = 1e18 + ((seed >> 48) % 1_000e18);
                (bool ok,) = address(this).call(abi.encodeWithSelector(this.tryAddRevenue.selector, amt));
                if (ok) booked += amt;
            } else if (op == 4 && disco.assetTotalMbrn(OSMO) > 2e18) {
                _auctionFill(OSMO, 1 + ((seed >> 56) % (disco.assetTotalMbrn(OSMO) / 2)));
            }
            _assertBook(OSMO);
            assertEq(mbrn.balanceOf(address(disco)), disco.assetTotalMbrn(OSMO), "MBRN balance == book");
        }
        // Users start with 0 CDT; a slot move pays earned revenue on the way,
        // so "paid" is everything they hold after a final claim.
        uint256 paid;
        for (uint256 i = 0; i < 3; ++i) {
            disco.claimRevenueForUser(who[i], OSMO);
            paid += cdt.balanceOf(who[i]);
        }
        assertLe(paid, booked, "claims <= booked revenue");
        assertGe(paid + 1e12, booked, "only rounding dust is stranded");
        assertEq(cdt.balanceOf(address(disco)), booked - paid, "CDT left == booked - paid");
    }

    function tryAddRevenue(uint256 amt) external {
        require(msg.sender == address(this));
        _addRevenue(OSMO, amt);
    }

    // -----------------------------------------------------------------
    // 11. gas bounds (worst case: every slot occupied)
    // -----------------------------------------------------------------

    function _fillAllSlots(bytes32 asset) internal {
        for (uint256 s = 1; s <= MembraneConstants.MAX_DISCO_SLOT; ++s) {
            _dep(ALICE, asset, s, 100e18);
        }
    }

    /// @notice One auction fill that walks ALL 90 slots. Bounded by the slot
    ///         count, not by the number of deposits.
    function test_Gas_slashAcrossAllNinetySlots() public {
        _fillAllSlots(OSMO);
        vm.prank(CDP);
        disco.queueAuction(OSMO, 9_000e18);
        vm.prank(address(auction));
        uint256 g = gasleft();
        disco.sendMBRNForSale(OSMO, 9_000e18 - 1, BUYER);
        g -= gasleft();
        emit log_named_uint("gas: sendMBRNForSale over 90 occupied slots", g);
        assertLt(g, 4_000_000, "worst-case slash stays far inside a block");
    }

    function test_Gas_slashSingleSlot() public {
        _fillAllSlots(OSMO);
        vm.prank(CDP);
        disco.queueAuction(OSMO, 50e18);
        vm.prank(address(auction));
        uint256 g = gasleft();
        disco.sendMBRNForSale(OSMO, 50e18, BUYER);
        g -= gasleft();
        emit log_named_uint("gas: sendMBRNForSale, loss inside the top slot", g);
        assertLt(g, 250_000);
    }

    function test_Gas_revenueSplitAcrossAllNinetySlots() public {
        _fillAllSlots(OSMO);
        vm.prank(REVDIST);
        uint256 g = gasleft();
        disco.addRevenue(OSMO, 1_000e18);
        g -= gasleft();
        emit log_named_uint("gas: addRevenue over 90 occupied slots", g);
        assertLt(g, 4_000_000);
    }

    function test_Gas_queryAverageLtvIsOneDivision() public {
        _fillAllSlots(OSMO);
        uint256 g = gasleft();
        disco.queryAverageLTV(OSMO);
        g -= gasleft();
        emit log_named_uint("gas: queryAverageLTV with 90 occupied slots", g);
        assertLt(g, 30_000, "no loop over slots or deposits in the read");
    }
}
