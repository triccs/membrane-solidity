// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Auction} from "../../contracts/Auction.sol";
import {ILtvDiscoMbrnSink} from "../../contracts/Auction.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @title  _SilentLtvSink
/// @notice Stub Disco sink that records calls but never reverts; lets us
///         drive `Auction.fulfillBadDebt` without standing up the full
///         LtvDisco contract.
contract _SilentLtvSink is ILtvDiscoMbrnSink {
    uint256 public sendCount;
    uint256 public clearCount;

    function sendMBRNForSale(bytes32, uint256, address) external {
        sendCount += 1;
    }

    function clearBadDebtFreeze(bytes32, uint256) external {
        clearCount += 1;
    }
}

/// @title  Bug04_AuctionFulfillBadDebtDoubleIncrement
/// @notice Regression for the bad-debt-flow `auction_fulfill_bad_debt`
///         double-increment bug.
///
///         In `specs/quint/compositions/bad_debt_flow.qnt:430-479` the
///         `auction_fulfill_bad_debt` action increments the per-asset
///         `cdt_fulfilled` AND the parent sale's `cdt_fulfilled` together by
///         the SAME `applied` value — exactly once each. An earlier draft of
///         the action accidentally also bumped `cumulative_bd_resolved` here
///         (in addition to incrementing it later when the `Msg_CDP_FulfillBadDebt`
///         queued by the action was delivered), producing a double-count and
///         tripping the conservation invariant.
///
///         The Solidity port collapses the queued message into a synchronous
///         call, so the analogous bug is "calling `fulfillBadDebt` for the
///         same asset twice (or once with split deliveries) records more than
///         the original `cdtBadDebt` against `cdtFulfilled`". The post-fix
///         property is that across N sequential `fulfillBadDebt` calls,
///         `alloc.cdtFulfilled` MAY hit but never EXCEED `cdtBadDebt`, and the
///         sale-level `cdtFulfilled` equals the sum across allocations. This
///         is a 1:1 conservation property to the Quint
///         `inv_bad_debt_conserved_total`.
///
///         Rust commit hash: pre-port composition-time fix (commit message
///         in `specs/quint/compositions/bad_debt_flow.qnt:468-471`:
///         "Don't increment resolved here — the queued Msg_CDP_FulfillBadDebt
///         is the canonical resolution leg").
contract Bug04_AuctionFulfillBadDebtDoubleIncrement is Test {
    Auction internal auction;
    MembraneToken internal cdt;
    _SilentLtvSink internal sink;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant LTV_DISCO = address(0xD15C0);
    address internal constant BUYER = address(0xB0DE);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant CDT_DENOM = bytes32("CDT");
    bytes32 internal constant MBRN_DENOM = bytes32("MBRN");
    bytes32 internal constant DESIRED = bytes32("DES");

    function setUp() public {
        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        sink = new _SilentLtvSink();

        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN_DENOM,
            cdtDenom: CDT_DENOM,
            desiredAsset: DESIRED,
            positionsContract: address(0),
            stakingContract: address(0),
            twapTimeframeM: 60,
            initialDiscount: 1e16,
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        auction = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);

        vm.prank(OWNER);
        auction.initialize(address(0), address(0), LTV_DISCO, address(sink), address(0));

        // Mint CDT to the buyer + approve auction.
        bytes32 minter = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minter, OWNER);
        vm.prank(OWNER);
        cdt.mint(BUYER, 10_000e18);
        vm.prank(BUYER);
        cdt.approve(address(auction), type(uint256).max);
    }

    /// @notice Forward witness — drive a multi-asset sale, fulfill each asset
    ///         in increments, and assert per-asset + parent conservation.
    function test_FulfillBadDebt_NoDoubleIncrement() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(1_000, ATOM, 1_000);

        // Two partial fulfillments + one closing fulfillment.
        vm.prank(BUYER);
        auction.fulfillBadDebt(ATOM, 300);
        // After a partial fulfill the asset stays open and the sale is alive.
        (uint256 maxCdt, uint256 saleFulfilled,,) = auction.mbrnSale();
        assertEq(maxCdt, 1_000);
        assertEq(saleFulfilled, 300);

        vm.prank(BUYER);
        auction.fulfillBadDebt(ATOM, 250);
        (, saleFulfilled,,) = auction.mbrnSale();
        assertEq(saleFulfilled, 550);

        // Closing fulfillment — applied is clamped to outstanding.
        vm.prank(BUYER);
        (uint256 applied, uint256 refund) = auction.fulfillBadDebt(ATOM, 1_000);
        assertEq(applied, 450, "Bug #4: applied beyond outstanding indicates double-count");
        assertEq(refund, 550, "refund == sentCdt - applied");

        // Sale terminated → cleared, sink got exactly one clearBadDebtFreeze.
        assertFalse(auction.mbrnSaleActive(), "sale must terminate cleanly");
        assertEq(sink.clearCount(), 1, "Bug #4: clearBadDebtFreeze must fire exactly once per asset");
    }

    /// @notice Calling `fulfillBadDebt` after the asset has closed must
    ///         revert (no implicit re-allocation / re-increment).
    function test_FulfillBadDebt_AfterCloseReverts() public {
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(100, ATOM, 100);

        vm.prank(BUYER);
        auction.fulfillBadDebt(ATOM, 100);
        // Sale terminated.
        assertFalse(auction.mbrnSaleActive());

        vm.prank(BUYER);
        vm.expectRevert();
        auction.fulfillBadDebt(ATOM, 1);
    }

    /// @notice Two-asset sale: fulfilling asset A must not advance asset B's
    ///         `cdtFulfilled`. The double-increment bug shape would have
    ///         routed an `applied` increment to both allocations.
    function test_FulfillBadDebt_PerAssetIsolation() public {
        bytes32 ASSET_A = bytes32("A");
        bytes32 ASSET_B = bytes32("B");

        vm.prank(LTV_DISCO);
        auction.startMBRNSale(500, ASSET_A, 500);
        vm.prank(LTV_DISCO);
        auction.startMBRNSale(500, ASSET_B, 500);

        vm.prank(BUYER);
        auction.fulfillBadDebt(ASSET_A, 200);

        // Sale total advances by exactly 200 — not 400.
        (, uint256 saleFulfilled,,) = auction.mbrnSale();
        assertEq(saleFulfilled, 200, "Bug #4: sale total double-incremented");
        // Sale not yet closed; both allocations active.
        assertTrue(auction.mbrnSaleActive());
        assertEq(sink.clearCount(), 0);
    }
}
