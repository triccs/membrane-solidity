// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../../contracts/LtvDisco.sol";
import {ICdpAuctionShortfallHandler} from "../../contracts/interfaces/IPhaseD.sol";
import {LtvDiscoInvariants as Di} from "../../contracts/invariants/LtvDiscoInvariants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @title MockAuctionInv — records startMBRNSale calls; never reverts.
contract MockAuctionInv is IAuctionForLtvDisco {
    function startMBRNSale(uint256, bytes32, uint256) external {}
}

/// @title MockCdpInv
contract MockCdpInv is ICdpAuctionShortfallHandler {
    function handleAuctionShortfall(bytes32, uint256) external {}
}

/// @title LtvDiscoHandler
/// @notice Foundry handler exercising LtvDisco through bounded inputs. Each
///         action wraps the live contract call in `try/catch` so reverts on
///         invalid sequences don't kill the run; the harness asserts the
///         hard-cap invariant against post-state regardless.
contract LtvDiscoHandler is Test {
    LtvDisco internal immutable disco;
    MembraneToken internal immutable mbrn;
    address internal immutable user;
    address internal immutable cdp;
    address internal immutable auction;
    address internal immutable buyer;
    address internal immutable revdist;

    bytes32 internal constant ATOM = bytes32("uatom");
    bytes32 internal constant OSMO = bytes32("uosmo");

    bytes32 internal _lastDepositKey;
    bool internal _hasDepositKey;

    constructor(
        LtvDisco disco_,
        MembraneToken mbrn_,
        address user_,
        address cdp_,
        address auction_,
        address buyer_,
        address revdist_
    ) {
        disco = disco_;
        mbrn = mbrn_;
        user = user_;
        cdp = cdp_;
        auction = auction_;
        buyer = buyer_;
        revdist = revdist_;
    }

    /// @dev Q83: the slot is fuzzed over the whole ladder (1..90) so the
    ///      slot-ordered slash, the per-slot revenue split and the
    ///      stake-weighted target are all reachable.
    function submitDeposit(uint8 sel, uint8 slotSeed, uint256 amount) external observesReading {
        amount = bound(amount, 1e18, 1e22);
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        uint256 slot = 1 + (uint256(slotSeed) % 90);
        vm.prank(user);
        try disco.submitDeposit(asset, slot, amount, address(0), address(0)) returns (bytes32 k) {
            _lastDepositKey = k;
            _hasDepositKey = true;
            _keys.push(k);
            ++depositsLanded;
        } catch {}
    }

    bytes32[] internal _keys;
    bytes32[] internal _requests;
    uint256[] internal _intents;
    // -----------------------------------------------------------------
    // Reading rate-limit ghost (Q83).
    // WHY HERE and not in the invariant function: Foundry does not commit
    // state written by an `invariant_*` function, so a "last reading" kept
    // in the test contract is always 0 and the check is vacuous (found by
    // the negative control: the mutant with `_ltvCheckpoint` disabled
    // survived). Handler calls ARE committed, so the comparison lives here.
    // After EVERY action the reading is compared with the reading after the
    // previous action: it may differ by at most 5pp x elapsed / 14d (+1 wei).
    // A reading of 0 (no reading: below the supply floor) resets the chain.
    // -----------------------------------------------------------------
    mapping(bytes32 => uint256) public lastReading;
    mapping(bytes32 => uint256) public lastSeenAt;
    uint256 public rateLimitBreaches;
    uint256 public readingComparisons;

    modifier observesReading() {
        _;
        uint256 nowTs = vm.getBlockTimestamp();
        for (uint256 i = 0; i < 2; ++i) {
            bytes32 asset = i == 0 ? ATOM : OSMO;
            uint256 r = disco.queryAverageLTV(asset);
            uint256 prev = lastReading[asset];
            if (r != 0 && prev != 0) {
                ++readingComparisons;
                uint256 allowance = (5e16 * (nowTs - lastSeenAt[asset])) / 14 days + 1;
                if (r > prev + allowance || r + allowance < prev) ++rateLimitBreaches;
            }
            lastReading[asset] = r;
            lastSeenAt[asset] = nowTs;
        }
    }

    // Ghost landing counters (read in afterInvariant — `fail_on_revert =
    // false` + try/catch would otherwise make a dead handler look green).
    uint256 public depositsLanded;
    uint256 public movesLanded;
    uint256 public slashesLanded;
    uint256 public unstakesLanded;

    /// @dev Move a deposit to a HIGHER slot (immediate).
    function moveUp(uint256 keySeed, uint8 slotSeed) external observesReading {
        if (_keys.length == 0) return;
        bytes32 k = _keys[keySeed % _keys.length];
        (uint8 cur,) = disco.depositSlotOf(k);
        if (cur >= 90) return;
        uint256 slot = cur + 1 + (uint256(slotSeed) % (90 - cur));
        vm.prank(user);
        try disco.moveDeposit(k, slot, false) {
            ++movesLanded;
        } catch {}
    }

    /// @dev Start a lower-LTV move (the 14-day intent).
    function requestLower(uint256 keySeed, uint8 slotSeed) external observesReading {
        if (_keys.length == 0) return;
        bytes32 k = _keys[keySeed % _keys.length];
        (uint8 cur,) = disco.depositSlotOf(k);
        if (cur <= 1) return;
        uint256 slot = 1 + (uint256(slotSeed) % (cur - 1));
        bytes32 asset = disco.assetOfDeposit(k);
        vm.prank(user);
        try disco.requestLowerLTVMove(k, asset, cur, slot, 0) returns (uint256 id) {
            _intents.push(id);
        } catch {}
    }

    function executeLower(uint256 seed) external observesReading {
        if (_intents.length == 0) return;
        try disco.executeLowerLTVMove(_intents[seed % _intents.length]) {
            ++movesLanded;
        } catch {}
    }

    function completeUnstake(uint256 seed) external observesReading {
        if (_requests.length == 0) return;
        try disco.completeUnstake(_requests[seed % _requests.length]) {
            ++unstakesLanded;
        } catch {}
    }

    // R137 ghosts. A queue that reserved nothing must not freeze the asset,
    // and a queue that reserved something must. Counted here, in the handler,
    // because handler state is committed and the invariant only reads it.
    uint256 public zeroReservationsLanded;
    uint256 public reservationsLanded;
    uint256 public freezesWithNoReservation;
    uint256 public reservationsWithNoFreeze;

    function queueAuction(uint8 sel, uint256 residual) external observesReading {
        residual = bound(residual, 1, 1e22);
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(cdp);
        try disco.queueAuction(asset, residual) returns (uint256 r) {
            bool frozen = disco.isAssetFrozen(asset);
            if (r == 0) {
                ++zeroReservationsLanded;
                if (frozen) ++freezesWithNoReservation;
            } else {
                ++reservationsLanded;
                if (!frozen) ++reservationsWithNoFreeze;
            }
        } catch {}
    }

    function sendMBRNForSale(uint8 sel, uint256 amount) external observesReading {
        amount = bound(amount, 1, 1e22);
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(auction);
        try disco.sendMBRNForSale(asset, amount, buyer) {
            ++slashesLanded;
        } catch {}
    }

    function clearBadDebtFreeze(uint8 sel, uint256 cdtFulfilled) external observesReading {
        cdtFulfilled = bound(cdtFulfilled, 0, 1e22);
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(auction);
        try disco.clearBadDebtFreeze(asset, cdtFulfilled) {} catch {}
    }

    function tick(uint256 dt) external observesReading {
        dt = bound(dt, 1, 7 days);
        vm.warp(vm.getBlockTimestamp() + dt);
    }

    function requestUnstake(uint256 amount) external observesReading {
        if (!_hasDepositKey) return;
        amount = bound(amount, 1, 1e22);
        vm.prank(user);
        try disco.requestUnstake(_lastDepositKey, amount) returns (bytes32 r) {
            _requests.push(r);
        } catch {}
    }

    /// @notice Book CDT revenue into the pool. Real CDT is pulled from the
    ///         revenue distributor INTO the disco (addRevenue does a
    ///         `safeTransferFrom`), so this is what makes the CDT-backing
    ///         invariant actually stressable — without it `revenuePoolOf`
    ///         stays 0 forever and the invariant could never fail.
    function addRevenue(uint8 sel, uint256 amount) external observesReading {
        amount = bound(amount, 1, 1e21);
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(revdist);
        try disco.addRevenue(asset, amount) {} catch {}
    }

    /// @notice Claim revenue for the depositor. Real CDT leaves the disco and
    ///         lands on `user` (or is a no-op when there is nothing owed).
    function claimRevenue(uint8 sel) external observesReading {
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        try disco.claimRevenueForUser(user, asset) returns (uint256) {} catch {}
    }
}

/// @title LtvDiscoInvariantsTest
contract LtvDiscoInvariants is Test {
    LtvDisco internal disco;
    LtvDiscoHandler internal handler;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;
    MockAuctionInv internal auction;
    MockCdpInv internal cdpHandler;

    address internal constant OWNER = address(uint160(uint256(keccak256("owner"))));
    address internal constant GOV = address(uint160(uint256(keccak256("governance"))));
    address internal constant USER = address(uint160(uint256(keccak256("user"))));
    address internal constant CDP = address(uint160(uint256(keccak256("cdp"))));
    address internal constant BUYER = address(uint160(uint256(keccak256("buyer"))));
    address internal constant REVDIST = address(uint160(uint256(keccak256("revenueDistributor"))));
    address internal AUCTION; // assigned to MockAuctionInv address in setUp

    uint256 internal constant CDT_SUPPLY = 1e30;

    bytes32 internal constant ATOM = bytes32("uatom");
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

        auction = new MockAuctionInv();
        cdpHandler = new MockCdpInv();
        AUCTION = address(auction);

        vm.startPrank(OWNER);
        // Phase O Stream 3.A — fold cross-organ setters into `initialize`.
        address[] memory emptyQuotes;
        // REVDIST is wired as the revenue distributor (10th arg) so the
        // handler can pump real CDT revenue through `addRevenue`.
        disco.initialize(
            address(0), AUCTION, CDP, address(0), address(0), address(0),
            address(0), address(0), emptyQuotes, REVDIST, address(0), address(0)
        );

        bytes32 minter = mbrn.MINTER_ROLE();
        mbrn.grantRole(minter, OWNER);
        mbrn.mint(USER, CDT_SUPPLY);

        // Fund the revenue distributor with CDT so `addRevenue` can pull it
        // into the disco. CDT_SUPPLY is the entire CDT float — it lives at
        // REVDIST until booked as revenue, then at the disco (unclaimed) or
        // USER (claimed). No other actor ever holds CDT.
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(REVDIST, CDT_SUPPLY);
        vm.stopPrank();

        vm.prank(USER);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(REVDIST);
        cdt.approve(address(disco), type(uint256).max);

        handler = new LtvDiscoHandler(disco, mbrn, USER, CDP, AUCTION, BUYER, REVDIST);
        targetContract(address(handler));
    }

    // -----------------------------------------------------------------
    // Live-state Foundry invariants
    // -----------------------------------------------------------------

    /// @notice Hard-cap invariant from BAD_DEBT_WATERFALL §2.4:
    ///         `mbrn_used ≤ mbrn_allocated ≤ mbrn_under_asset_snapshot`.
    function invariant_hard_cap() public view {
        for (uint256 i = 0; i < 2; ++i) {
            bytes32 asset = i == 0 ? ATOM : OSMO;
            (uint256 snap, uint256 mAlloc, uint256 mUsed,,,) = disco.assetAuction(asset);
            assertLe(mUsed, mAlloc, "mbrn_used > mbrn_allocated");
            assertLe(mAlloc, snap, "mbrn_allocated > snapshot");
        }
    }

    /// @notice R137 CLASS DETECTOR (bug-to-hardening N1). The class is a
    ///         freeze that nothing can lift. Only the Auction lifts the
    ///         flag, when a sale ends, and the Disco opens a sale only for a
    ///         reservation above 0. So a frozen asset must carry a
    ///         reservation above 0.
    /// @dev    TWO-SIDED (N10). Direction 1, a freeze with no reservation:
    ///         every staker of the asset is locked out for ever (no deposit,
    ///         no exit, no move). An attacker who can cause bad debt on an
    ///         asset with no stake gains a bricked Disco for that asset.
    ///         Direction 2, a reservation with no freeze: stakers leave
    ///         ahead of the slash and the sale sells MBRN that is gone.
    ///         NEGATIVE CONTROL, run 2026-11-23 on the code before the R137
    ///         fix: this invariant and `test_handler_reachesAZeroReservation`
    ///         fail. The log is in the Q101 knowledge page.
    function invariant_frozen_asset_has_a_reservation() public view {
        for (uint256 i = 0; i < 2; ++i) {
            bytes32 asset = i == 0 ? ATOM : OSMO;
            (,,,, uint256 reservedCdt, bool active) = disco.assetAuction(asset);
            if (active) assertGt(reservedCdt, 0, "frozen with nothing reserved: no sale exists that could lift it");
        }
        assertEq(handler.freezesWithNoReservation(), 0, "a queue that reserved nothing froze the asset");
        assertEq(handler.reservationsWithNoFreeze(), 0, "a queue that reserved stake left it unfrozen");
    }

    /// @notice Handler liveness for the R137 detector (validation-and-qa
    ///         §7.4). Both shapes must LAND: a queue on an asset with no
    ///         stake, and a queue on an asset with stake.
    function test_handler_reachesAZeroReservation() public {
        handler.queueAuction(1, 100e18); // OSMO, no stake under it
        assertEq(handler.zeroReservationsLanded(), 1, "a queue with nothing to reserve lands");
        invariant_frozen_asset_has_a_reservation();
        assertFalse(disco.isAssetFrozen(OSMO), "it must not freeze the asset");

        // A staker can still enter, and the next queue reserves that stake.
        handler.submitDeposit(1, 59, 5_000e18); // OSMO, slot 60
        assertEq(handler.depositsLanded(), 1, "a deposit lands after a zero reservation");
        handler.queueAuction(1, 100e18);
        assertEq(handler.reservationsLanded(), 1, "a queue with stake reserves");
        assertTrue(disco.isAssetFrozen(OSMO), "and freezes the asset for the sale");
        invariant_frozen_asset_has_a_reservation();
        invariant_hard_cap();
    }

    // -----------------------------------------------------------------
    // Q83 / R57 — LTV slot ladder invariants (two-sided; the per-asset
    // `deposit_loss_index` and its "saturates at 1.0" invariant are gone).
    // -----------------------------------------------------------------

    function _slots(bytes32 asset) internal view returns (Di.SlotView[] memory v) {
        v = new Di.SlotView[](90);
        for (uint256 s = 1; s <= 90; ++s) {
            (uint256 m,,,) = disco.slotOf(asset, s);
            v[s - 1] = Di.SlotView({slot: s, mbrn: m});
        }
    }

    /// @notice Σ slot MBRN == asset total, Σ slot×MBRN == the LTV numerator,
    ///         and the occupancy bitmap matches the slots. Equalities: a book
    ///         ABOVE the slots is phantom stake / an LTV nobody staked for; a
    ///         book BELOW them is stranded MBRN.
    function invariant_slot_book_is_exact() public view {
        for (uint256 i = 0; i < 2; ++i) {
            bytes32 asset = i == 0 ? ATOM : OSMO;
            Di.SlotView[] memory v = _slots(asset);
            assertTrue(Di.inv_slot_mbrn_sums_to_asset_total(v, disco.assetTotalMbrn(asset)), "slot sum != asset total");
            assertTrue(Di.inv_ltv_numerator_matches_slots(v, disco.ltvWeightedMbrn(asset)), "LTV numerator drift");
            uint256 bm = disco.slotBitmap(asset);
            for (uint256 s = 1; s <= 90; ++s) {
                assertEq((bm >> s) & 1 == 1, v[s - 1].mbrn > 0, "bitmap bit <=> occupied slot");
            }
        }
    }

    /// @notice The stake-weighted target — and the rate-limited reading that
    ///         glides to it — never leave the range of slots that actually
    ///         hold stake... the reading may lag OUTSIDE the currently
    ///         occupied range (it remembers where the vote was), but never
    ///         above the hard cap; the TARGET is always inside.
    ///         Attacker direction: UP.
    function invariant_ltv_target_within_occupied_slots() public view {
        for (uint256 i = 0; i < 2; ++i) {
            bytes32 asset = i == 0 ? ATOM : OSMO;
            assertTrue(
                Di.inv_ltv_target_within_occupied_slots(_slots(asset), disco.targetAverageLTV(asset)),
                "target outside the occupied slots"
            );
            assertLe(disco.queryAverageLTV(asset), 9e17, "reading above the 90% hard cap");
        }
    }

    /// @notice The reading moves at most 5 pp per 14 days, in BOTH
    ///         directions. Attacker directions: UP (borrow more) and DOWN
    ///         (liquidate borrowers). The comparison runs in the handler
    ///         after every action (`observesReading`); this asserts that no
    ///         action ever broke the bound.
    function invariant_reading_is_rate_limited() public view {
        assertEq(handler.rateLimitBreaches(), 0, "the reading moved faster than 5pp per 14d");
    }

    // -----------------------------------------------------------------
    // PHYSICAL-BACKING invariants (T-residue item 1): assert real token
    // custody with balanceOf, not internal accounting alone.
    // -----------------------------------------------------------------

    /// @notice The MBRN the disco physically holds must COVER the outstanding
    ///         deposit principal it owes depositors (`assetTotalMbrn` is the
    ///         raw MBRN booked per asset). `submitDeposit` pulls MBRN in and
    ///         `sendMBRNForSale` pushes it out, each in lockstep with
    ///         `assetTotalMbrn`; a divergence where the balance no longer
    ///         covers the obligation is a backing failure.
    /// @dev    Q83: EQUALITY. Before the slot rewrite this was `>=` and the
    ///         additive loss index (board Q4) hid stranded MBRN behind it —
    ///         the balance was allowed to sit above the book for ever.
    function invariant_mbrn_backs_deposit_principal() public view {
        uint256 obligations = disco.assetTotalMbrn(ATOM) + disco.assetTotalMbrn(OSMO);
        assertEq(
            mbrn.balanceOf(address(disco)),
            obligations,
            "MBRN balance must equal the outstanding deposit book"
        );
    }

    /// @notice The CDT the disco physically holds must COVER the revenue that
    ///         is still claimable by depositors — `revenuePoolOf` (cumulative
    ///         booked) net of the claimant's watermark `revenueClaimedOf`.
    ///         USER is the only depositor, so it holds all VT and its share of
    ///         each pool equals the whole pool; claimable therefore reduces to
    ///         `pool - claimed`. `addRevenue` funds this pool with real CDT and
    ///         `claimRevenueForUser` pays real CDT out.
    function invariant_cdt_backs_claimable_revenue() public view {
        uint256 claimable = _claimable(ATOM) + _claimable(OSMO);
        assertGe(
            cdt.balanceOf(address(disco)),
            claimable,
            "CDT balance must cover claimable revenue (pool net of claims)"
        );
    }

    /// @notice CDT is conserved across the only three addresses that ever hold
    ///         it: REVDIST (revenue not yet booked), the disco (booked but
    ///         unclaimed) and USER (claimed and paid out). Their sum must equal
    ///         total supply — no CDT is minted, burned, or leaked to a fourth
    ///         party anywhere in the reachable action set.
    function invariant_cdt_conserved_across_holders() public view {
        assertEq(
            cdt.balanceOf(REVDIST) + cdt.balanceOf(address(disco)) + cdt.balanceOf(USER),
            cdt.totalSupply(),
            "CDT must be held only by the distributor, the disco, or the depositor"
        );
    }

    /// @dev Q83: what the depositor can actually claim — Σ per-deposit
    ///      accrual against its slot's accumulator.
    function _claimable(bytes32 asset) internal view returns (uint256) {
        return disco.pendingRevenueOf(USER, asset);
    }

    /// @notice The other side of the CDT bound: the disco never holds more
    ///         unclaimed CDT than was booked and not yet paid, and what it
    ///         holds above the claimable amount is rounding dust only.
    function invariant_cdt_unclaimed_matches_booked() public view {
        uint256 booked = disco.revenuePoolOf(ATOM) + disco.revenuePoolOf(OSMO);
        uint256 paid = disco.revenueClaimedOf(USER, ATOM) + disco.revenueClaimedOf(USER, OSMO);
        assertEq(cdt.balanceOf(address(disco)), booked - paid, "CDT held == booked - paid");
        uint256 claimable = _claimable(ATOM) + _claimable(OSMO);
        assertLe(cdt.balanceOf(address(disco)) - claimable, 1e15, "more than dust is unclaimable");
    }

    /// @notice Handler liveness (Q83). `fail_on_revert = false` plus the
    ///         try/catch in every handler action would make a dead action
    ///         look green. This drives each Q83 action once, in an order that
    ///         must succeed, and requires that it LANDED; then the slot
    ///         invariants are checked on the resulting state.
    function test_handler_landsEveryQ83Action() public {
        handler.submitDeposit(0, 59, 5_000e18); // ATOM, slot 60
        handler.submitDeposit(0, 79, 5_000e18); // ATOM, slot 80
        assertEq(handler.depositsLanded(), 2, "deposits land");

        handler.moveUp(0, 0); // first deposit: 60 -> 61
        assertEq(handler.movesLanded(), 1, "an upward move lands");

        handler.requestLower(1, 9); // second deposit: 80 -> 10, after 14 days
        handler.tick(7 days);
        handler.tick(7 days);
        handler.tick(1 hours);
        handler.executeLower(0);
        assertEq(handler.movesLanded(), 2, "a lower-LTV move lands after the delay");

        handler.requestUnstake(1e18);
        handler.tick(7 days);
        handler.tick(7 days);
        handler.tick(1 hours);
        handler.completeUnstake(0);
        assertEq(handler.unstakesLanded(), 1, "an unstake completes");

        handler.addRevenue(0, 10e18);
        handler.queueAuction(0, 100e18);
        handler.sendMBRNForSale(0, 100e18);
        assertEq(handler.slashesLanded(), 1, "a slash lands");

        (uint256 top,,,) = disco.slotOf(ATOM, 61);
        assertEq(top, 5_000e18 - 100e18, "the slash hit the highest occupied slot");
        invariant_slot_book_is_exact();
        invariant_ltv_target_within_occupied_slots();
        invariant_mbrn_backs_deposit_principal();
        assertGt(handler.readingComparisons(), 10, "the rate-limit observer compared readings");
        invariant_reading_is_rate_limited();
    }

    /// @notice The library predicates that depend only on config
    ///         (cheap revert-fail-mode predicates).
    function invariant_config_predicates() public view {
        assertTrue(Di.inv_unstake_cooldown_is_14d(_liveCfg()));
        assertTrue(Di.inv_unstake_execution_window_is_2d(_liveCfg()));
        assertTrue(Di.inv_ltv_switching_period_is_14d(_liveCfg()));
        assertTrue(Di.inv_ltv_switching_window_is_2d(_liveCfg()));
        assertTrue(Di.inv_fee_change_period_is_14d(_liveCfg()));
        assertTrue(Di.inv_fee_change_window_is_2d(_liveCfg()));
        assertTrue(Di.inv_unstaking_period_floor(_liveCfg()));
        assertTrue(Di.inv_max_management_fee_capped(_liveCfg()));
        assertTrue(Di.inv_affiliate_fee_capped(_liveCfg()));
        assertTrue(Di.inv_owner_governance_distinct(_liveCfg()));
        assertTrue(Di.inv_no_unilateral_capital_loss_path_DI(_liveCfg()));
    }

    function _liveCfg() internal view returns (Di.Config memory c) {
        c.owner = disco.owner();
        c.governance = disco.governance();
        c.unstake_cooldown_seconds = 14 days;
        c.unstake_execution_window_seconds = 2 days;
        c.ltv_switching_period_seconds = 14 days;
        c.ltv_switching_window_seconds = 2 days;
        c.fee_change_period_seconds = 14 days;
        c.fee_change_window_seconds = 2 days;
        c.unstaking_period_floor = 14 days;
        c.max_management_fee = 25e16;
        c.affiliate_fee_max = 1e16;
    }

    // -----------------------------------------------------------------
    // Direct unit-test invocations of the library predicates for coverage.
    // -----------------------------------------------------------------

    function test_predicate_bad_debt_freezes() public pure {
        assertTrue(Di.inv_bad_debt_freezes_withdrawals());
    }

    function test_predicate_manager_fee_bounded() public pure {
        Di.Config memory c = _goodCfg();
        uint256[] memory fees = new uint256[](3);
        fees[0] = 1e16;
        fees[1] = 5e16;
        fees[2] = 25e16;
        assertTrue(Di.inv_manager_fee_bounded(fees, c));
        uint256[] memory bad = new uint256[](1);
        bad[0] = 30e16;
        assertFalse(Di.inv_manager_fee_bounded(bad, c));
    }

    function test_predicate_managed_deposits_consistency() public pure {
        assertTrue(Di.inv_managed_deposits_consistency());
    }

    function test_predicate_affiliate_limit() public pure {
        assertTrue(Di.inv_affiliate_limit());
    }

    function test_predicate_unstake_window_wellformed() public pure {
        Di.UnstakeRequest[] memory good = new Di.UnstakeRequest[](2);
        good[0] = Di.UnstakeRequest({cooldownStart: 0, cooldownEnd: 100, executionEnd: 200, active: true});
        good[1] = Di.UnstakeRequest({cooldownStart: 0, cooldownEnd: 0, executionEnd: 0, active: false});
        assertTrue(Di.inv_unstake_window_wellformed(good));

        Di.UnstakeRequest[] memory badStart = new Di.UnstakeRequest[](1);
        badStart[0] = Di.UnstakeRequest({cooldownStart: 200, cooldownEnd: 100, executionEnd: 300, active: true});
        assertFalse(Di.inv_unstake_window_wellformed(badStart));

        Di.UnstakeRequest[] memory badEnd = new Di.UnstakeRequest[](1);
        badEnd[0] = Di.UnstakeRequest({cooldownStart: 0, cooldownEnd: 300, executionEnd: 100, active: true});
        assertFalse(Di.inv_unstake_window_wellformed(badEnd));
    }

    function test_predicate_unstake_cooldown_branches() public pure {
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_unstake_cooldown_is_14d(good));
        good.unstake_cooldown_seconds = 1 days;
        assertFalse(Di.inv_unstake_cooldown_is_14d(good));
    }

    function test_predicate_unstake_execution_window_branches() public pure {
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_unstake_execution_window_is_2d(good));
        good.unstake_execution_window_seconds = 1 days;
        assertFalse(Di.inv_unstake_execution_window_is_2d(good));
    }

    function test_predicate_lower_ltv_intent_wellformed() public pure {
        assertTrue(Di.inv_lower_ltv_intent_wellformed());
    }

    function test_predicate_ltv_switching_period_branches() public pure {
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_ltv_switching_period_is_14d(good));
        good.ltv_switching_period_seconds = 1 days;
        assertFalse(Di.inv_ltv_switching_period_is_14d(good));
    }

    function test_predicate_ltv_switching_window_branches() public pure {
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_ltv_switching_window_is_2d(good));
        good.ltv_switching_window_seconds = 1 days;
        assertFalse(Di.inv_ltv_switching_window_is_2d(good));
    }

    function test_predicate_deposit_ltv_intent_consistency() public pure {
        assertTrue(Di.inv_deposit_ltv_intent_consistency());
    }

    function test_predicate_pending_fee_change_bounded() public pure {
        Di.Config memory c = _goodCfg();
        Di.PendingFeeChange[] memory good = new Di.PendingFeeChange[](2);
        good[0] = Di.PendingFeeChange({newFee: 5e16, windowStart: 0, windowEnd: 0, active: true});
        good[1] = Di.PendingFeeChange({newFee: 1e30, windowStart: 0, windowEnd: 0, active: false}); // inactive ignored
        assertTrue(Di.inv_pending_fee_change_bounded(good, c));

        Di.PendingFeeChange[] memory bad = new Di.PendingFeeChange[](1);
        bad[0] = Di.PendingFeeChange({newFee: 30e16, windowStart: 0, windowEnd: 0, active: true});
        assertFalse(Di.inv_pending_fee_change_bounded(bad, c));
    }

    function test_predicate_fee_change_period_branches() public pure {
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_fee_change_period_is_14d(good));
        good.fee_change_period_seconds = 1 days;
        assertFalse(Di.inv_fee_change_period_is_14d(good));
    }

    function test_predicate_fee_change_window_branches() public pure {
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_fee_change_window_is_2d(good));
        good.fee_change_window_seconds = 1 days;
        assertFalse(Di.inv_fee_change_window_is_2d(good));
    }

    function test_predicate_pending_fee_is_increase_only() public pure {
        Di.PendingFeeChange[] memory good = new Di.PendingFeeChange[](2);
        good[0] = Di.PendingFeeChange({newFee: 10e16, windowStart: 0, windowEnd: 0, active: true});
        good[1] = Di.PendingFeeChange({newFee: 1, windowStart: 0, windowEnd: 0, active: false}); // inactive ignored
        assertTrue(Di.inv_pending_fee_is_increase_only(good, 5e16));

        Di.PendingFeeChange[] memory bad = new Di.PendingFeeChange[](1);
        bad[0] = Di.PendingFeeChange({newFee: 1e16, windowStart: 0, windowEnd: 0, active: true});
        assertFalse(Di.inv_pending_fee_is_increase_only(bad, 5e16));
    }

    function test_predicate_events_monotone() public pure {
        assertTrue(Di.inv_events_monotone(0));
        assertTrue(Di.inv_events_monotone(1000));
    }

    function test_predicate_no_storage_of_manager_pnl() public pure {
        assertTrue(Di.inv_no_storage_of_manager_pnl());
    }

    function test_predicate_unstaking_period_floor_branches() public pure {
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_unstaking_period_floor(good));
        good.unstake_cooldown_seconds = 1 days;
        assertFalse(Di.inv_unstaking_period_floor(good));
    }

    function test_predicate_max_management_fee_capped_branches() public pure {
        // The global cap is 100% (Di.MAX_MANAGEMENT_FEE = 1e18). Any
        // value above 1e18 must fail the predicate.
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_max_management_fee_capped(good));
        good.max_management_fee = Di.MAX_MANAGEMENT_FEE + 1;
        assertFalse(Di.inv_max_management_fee_capped(good));
    }

    function test_predicate_affiliate_fee_capped_branches() public pure {
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_affiliate_fee_capped(good));
        good.affiliate_fee_max = 30e16;
        assertFalse(Di.inv_affiliate_fee_capped(good));
    }

    function test_predicate_owner_governance_distinct_branches() public pure {
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_owner_governance_distinct(good));
        good.governance = good.owner;
        assertFalse(Di.inv_owner_governance_distinct(good));
    }

    function test_predicate_no_unilateral_capital_loss_path_DI() public pure {
        Di.Config memory good = _goodCfg();
        assertTrue(Di.inv_no_unilateral_capital_loss_path_DI(good));
        good.governance = good.owner;
        assertFalse(Di.inv_no_unilateral_capital_loss_path_DI(good));
    }

    function _goodCfg() internal pure returns (Di.Config memory c) {
        c.owner = address(1);
        c.governance = address(2);
        c.unstake_cooldown_seconds = 14 days;
        c.unstake_execution_window_seconds = 2 days;
        c.ltv_switching_period_seconds = 14 days;
        c.ltv_switching_window_seconds = 2 days;
        c.fee_change_period_seconds = 14 days;
        c.fee_change_window_seconds = 2 days;
        c.unstaking_period_floor = 14 days;
        c.max_management_fee = 25e16;
        c.affiliate_fee_max = 1e16;
    }
}
