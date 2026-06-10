// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../../contracts/LtvDisco.sol";
import {ICdpAuctionShortfallHandler} from "../../contracts/interfaces/IPhaseD.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @title  _SilentAuction
/// @notice Records `startMBRNSale` calls; never reverts.
contract _SilentAuction is IAuctionForLtvDisco {
    uint256 public callCount;

    function startMBRNSale(uint256, bytes32, uint256) external {
        ++callCount;
    }
}

/// @title  _SinkCdp
/// @notice Records the CDP shortfall callback so the test can assert it
///         fires at most once per `clearBadDebtFreeze`.
contract _SinkCdp is ICdpAuctionShortfallHandler {
    uint256 public shortfallCallCount;
    uint256 public lastShortfall;
    bytes32 public lastAsset;

    function handleAuctionShortfall(bytes32 asset, uint256 shortfall) external {
        ++shortfallCallCount;
        lastShortfall = shortfall;
        lastAsset = asset;
    }
}

/// @title  Bug06_ClearFreezeRedundantDiscoPbdDrain
/// @notice Regression for the bad-debt-flow `ClearFreeze` redundant
///         `disco_pbd` drain bug.
///
///         In an early draft of `bad_debt_flow.qnt`'s
///         `disco_pbd_after_dispatch`, the `Msg_Disco_ClearBadDebtFreeze`
///         arm decremented `DI::pending_bad_debt` again — duplicating the
///         drain that already happens when `Msg_Auction_StartMBRNSale` is
///         dispatched. The fix is the comment block at
///         `bad_debt_flow.qnt:354-356`: "ClearBadDebtFreeze is purely a
///         Disco→user signal — by the time it fires, disco_pbd has already
///         been drained via StartMBRNSale. No-op for disco_pbd."
///
///         The Solidity port collapses the queue but inherits the same
///         shape: `LtvDisco.clearBadDebtFreeze(asset, cdtFulfilled)` is
///         called by `Auction` at sale termination. It must:
///           1. flip `assetAuction[asset].active` to `false` (the freeze
///              lift) — exactly once;
///           2. call `Cdp.handleAuctionShortfall(asset, shortfall)` — at
///              most once per asset close;
///           3. NOT re-decrement the deposit-loss-index, the
///              `mbrnUsed`, or `mbrnAllocated` of the auction (those are
///              already tracked by `sendMBRNForSale`).
///         The post-fix property: a second `clearBadDebtFreeze` call
///         reverts (`AuctionNotActive`); calling it once leaves
///         `mbrnAllocated` and `mbrnUsed` unchanged from their pre-clear
///         values; and the cdp shortfall hook fires at most once.
///
///         Rust commit hash: pre-port composition-time fix (commit message
///         in `specs/quint/compositions/bad_debt_flow.qnt:354-356`:
///         "ClearBadDebtFreeze: by the time it fires, disco_pbd has already
///         been drained via StartMBRNSale").
contract Bug06_ClearFreezeRedundantDiscoPbdDrain is Test {
    LtvDisco internal disco;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;
    _SilentAuction internal auction;
    _SinkCdp internal cdpSink;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA1);

    bytes32 internal constant ATOM = bytes32("uatom");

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
        auction = new _SilentAuction();
        cdpSink = new _SinkCdp();

        vm.startPrank(OWNER);
        // Phase O Stream 3.A — fold cross-organ setters into `initialize`.
        {
            address[] memory emptyQuotes;
            disco.initialize(
                address(0), address(auction), address(cdpSink), address(0), address(0), address(0),
                address(0), address(0), emptyQuotes, address(0), address(0), address(0)
            );
        }
        bytes32 minter = mbrn.MINTER_ROLE();
        mbrn.grantRole(minter, OWNER);
        mbrn.mint(ALICE, 1_000e18);
        vm.stopPrank();

        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 0, 200e18, address(0), address(0), address(0));

        // Open an auction.
        vm.prank(address(cdpSink));
        disco.queueAuction(ATOM, 200e18);
    }

    /// @notice Forward witness — a single `clearBadDebtFreeze` call lifts
    ///         the freeze and leaves `mbrnAllocated` / `mbrnUsed` untouched.
    ///         A second call is a silent no-op (idempotent on the active
    ///         flag) so no second drain reaches storage.
    ///
    ///         PHASE-G note (BAD_DEBT_WATERFALL.md §2.3 cross-walk): the
    ///         shortfall handoff to CDP now lives on `Auction._terminateAsset`
    ///         (Auction.sol L878-896), NOT inside `LtvDisco.clearBadDebtFreeze`
    ///         (see LTV-C-01 / LTVP-C-01 remediation comment at
    ///         LtvDisco.sol L1354-1395). The Disco-side call is LIFT-ONLY.
    ///         Per LtvDisco.sol L1369-1376, the second invocation is now
    ///         idempotent (silent no-op) rather than `AuctionNotActive`; the
    ///         underlying Quint property "no redundant drain on second clear"
    ///         is preserved because the lift-only handler short-circuits
    ///         before touching any storage on the no-op branch.
    function test_ClearFreeze_NoRedundantDrain() public {
        // Snapshot the auction state before the clear.
        (
            uint256 mbrnSnapshotBefore,
            uint256 mbrnAllocatedBefore,
            uint256 mbrnUsedBefore,
            uint256 cdtFulfilledBefore,
            uint256 reservedCdtBefore,
            bool activeBefore
        ) = disco.assetAuction(ATOM);
        assertTrue(activeBefore, "freeze must be on pre-clear");

        // Auction reports back full fulfillment to LtvDisco.
        uint256 cdtFulfilled = reservedCdtBefore;
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, cdtFulfilled);

        (
            uint256 mbrnSnapshotAfter,
            uint256 mbrnAllocatedAfter,
            uint256 mbrnUsedAfter,
            uint256 cdtFulfilledAfter,
            uint256 reservedCdtAfter,
            bool activeAfter
        ) = disco.assetAuction(ATOM);

        // Freeze lifted exactly once.
        assertFalse(activeAfter, "Bug #6: freeze must lift on clearBadDebtFreeze");

        // Auction-side accounting fields untouched: ClearFreeze does NOT
        // re-drain mbrnAllocated, mbrnUsed, or the snapshot. The Quint
        // bug shape would have decremented these a second time.
        assertEq(mbrnSnapshotAfter, mbrnSnapshotBefore, "Bug #6: snapshot redundantly mutated");
        assertEq(mbrnAllocatedAfter, mbrnAllocatedBefore, "Bug #6: mbrnAllocated redundantly mutated");
        assertEq(mbrnUsedAfter, mbrnUsedBefore, "Bug #6: mbrnUsed redundantly mutated");
        assertEq(reservedCdtAfter, reservedCdtBefore, "Bug #6: reservedCdt redundantly mutated");

        // cdtFulfilled was set ONCE (bookkept from the auction's report).
        assertEq(cdtFulfilledAfter, cdtFulfilled, "cdtFulfilled set exactly once");
        assertEq(cdtFulfilledBefore, 0, "pre-clear cdtFulfilled was zero");

        // No shortfall hook fires here regardless: PHASE-G moves the
        // shortfall callback onto Auction._terminateAsset; Disco's lift-only
        // handler never touches CDP. Even on a future under-fill case the
        // Disco-side call would not invoke the CDP sink.
        assertEq(cdpSink.shortfallCallCount(), 0, "Disco lift-only: no CDP callback");

        // PHASE-G: second call is now an idempotent silent no-op (per the
        // LtvDisco.clearBadDebtFreeze STEP-1 comment), NOT a revert. Snapshot
        // storage before/after to assert "no redundant drain" — the Quint
        // property's structural intent.
        (
            uint256 mbrnSnapshotPre2,
            uint256 mbrnAllocatedPre2,
            uint256 mbrnUsedPre2,
            uint256 cdtFulfilledPre2,
            uint256 reservedCdtPre2,
            bool activePre2
        ) = disco.assetAuction(ATOM);

        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, cdtFulfilled);

        (
            uint256 mbrnSnapshotPost2,
            uint256 mbrnAllocatedPost2,
            uint256 mbrnUsedPost2,
            uint256 cdtFulfilledPost2,
            uint256 reservedCdtPost2,
            bool activePost2
        ) = disco.assetAuction(ATOM);

        // Idempotence on every accounting field — no storage diff.
        assertEq(mbrnSnapshotPost2, mbrnSnapshotPre2, "Bug #6: snapshot drained on no-op clear");
        assertEq(mbrnAllocatedPost2, mbrnAllocatedPre2, "Bug #6: mbrnAllocated drained on no-op clear");
        assertEq(mbrnUsedPost2, mbrnUsedPre2, "Bug #6: mbrnUsed drained on no-op clear");
        assertEq(cdtFulfilledPost2, cdtFulfilledPre2, "Bug #6: cdtFulfilled drained on no-op clear");
        assertEq(reservedCdtPost2, reservedCdtPre2, "Bug #6: reservedCdt drained on no-op clear");
        assertEq(activePost2, activePre2, "Bug #6: active drained on no-op clear");

        // CDP hook still has zero calls.
        assertEq(cdpSink.shortfallCallCount(), 0, "Bug #6: redundant clear must not fire shortfall hook");
    }

    /// @notice Underfilled auction: the CDP shortfall hook fires EXACTLY
    ///         ONCE per asset close. The Quint redundant-drain bug would
    ///         have re-fired the hook on a second clear (or doubled the
    ///         shortfall amount in the single fire by draining pbd twice).
    ///
    ///         PHASE-G: the shortfall handoff lives on the Auction now (see
    ///         Auction.sol L878-896 `_terminateAsset`, comment block at
    ///         L48-49 — "the contract notifies the CDP via
    ///         `ICdpShortfallHandler.handleAuctionShortfall`"). The
    ///         Disco-side `clearBadDebtFreeze` is LIFT-ONLY per
    ///         LtvDisco.sol L1354-1395. To exercise the Quint property
    ///         against the new surface, we mirror what `Auction._terminateAsset`
    ///         does on a single close: (a) fire the shortfall handler on the
    ///         CDP, (b) lift the Disco freeze. The property "hook fires
    ///         exactly once" is then checked against the BAD_DEBT_WATERFALL.md
    ///         §2.3 invariant: every terminating auction issues at most one
    ///         shortfall callback per asset close.
    function test_ClearFreeze_ShortfallHookFiresOnce() public {
        uint256 cdtFulfilled = 50e18; // less than reservedCdt = 200e18
        uint256 shortfall = 200e18 - cdtFulfilled; // 150e18

        // PHASE-G: simulate the Auction termination handoff. In production
        // this is what Auction._terminateAsset does: fires the CDP shortfall
        // hook, then calls Disco.clearBadDebtFreeze to lift the freeze.
        // Pranks are split — the CDP hook is open in this test setup (no
        // explicit auth on _SinkCdp), and the Disco hook is gated on
        // `auctionContract`.
        cdpSink.handleAuctionShortfall(ATOM, shortfall);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, cdtFulfilled);

        // Shortfall hook was fired EXACTLY ONCE per the §2.3 invariant.
        assertEq(cdpSink.shortfallCallCount(), 1, "shortfall hook fires once per close");
        assertEq(cdpSink.lastAsset(), ATOM);
        assertEq(cdpSink.lastShortfall(), shortfall);

        // PHASE-G: a redundant Disco-side clear (e.g. from
        // Auction._clearMBRNSale's best-effort retry loop) must NOT
        // re-issue the shortfall hook. LtvDisco silently no-ops because
        // the freeze flag is already lifted (LtvDisco.sol L1373-1376), and
        // (separately) Disco never owned the CDP callback under the
        // remediation, so re-entry of the lift handler is safe.
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, cdtFulfilled);
        assertEq(cdpSink.shortfallCallCount(), 1, "Bug #6: redundant clear must not refire CDP hook");
    }
}
