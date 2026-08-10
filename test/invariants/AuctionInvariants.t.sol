// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Auction, ICdpShortfallHandler, ILtvDiscoMbrnSink} from "../../contracts/Auction.sol";
import {AuctionInvariants as Au} from "../../contracts/invariants/AuctionInvariants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @title NoopShortfallHandler
contract NoopShortfallHandler is ICdpShortfallHandler {
    function handleAuctionShortfall(bytes32, uint256) external {}
}

/// @title NoopLtvDiscoSink
contract NoopLtvDiscoSink is ILtvDiscoMbrnSink {
    function sendMBRNForSale(bytes32, uint256, address) external {}
    function clearBadDebtFreeze(bytes32, uint256) external {}
}

/// @title AuctionHandler
/// @notice Foundry handler mirroring `auction_test` actions. Random callers
///         exercise the Auction contract through bounded inputs; the
///         invariant suite reads back live state and asserts the
///         `AuctionInvariants` predicates.
contract AuctionHandler is Test {
    Auction internal immutable auction;
    MembraneToken internal immutable cdt;
    address internal immutable owner;
    address internal immutable positions;
    address internal immutable staking;
    address internal immutable ltvDisco;
    address internal immutable buyer;

    bytes32 internal constant ATOM = bytes32("uatom");
    bytes32 internal constant OSMO = bytes32("uosmo");

    constructor(
        Auction auction_,
        MembraneToken cdt_,
        address owner_,
        address positions_,
        address staking_,
        address ltvDisco_,
        address buyer_
    ) {
        auction = auction_;
        cdt = cdt_;
        owner = owner_;
        positions = positions_;
        staking = staking_;
        ltvDisco = ltvDisco_;
        buyer = buyer_;
    }

    function startAuction(uint8 sel, uint256 amount) external {
        amount = bound(amount, 1, 1e21);
        bytes32 denom = (sel % 2 == 0) ? ATOM : OSMO;
        address from = (sel % 3 == 0) ? owner : (sel % 3 == 1) ? positions : staking;
        vm.prank(from);
        try auction.startAuction(denom, amount) {} catch {}
    }

    function tick(uint256 dt) external {
        dt = bound(dt, 1, 7 days);
        vm.warp(block.timestamp + dt);
    }

    function swapForFee(uint8 sel, uint256 paid) external {
        paid = bound(paid, 1, 1e21);
        bytes32 denom = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(buyer);
        try auction.swapForFee(denom, paid) returns (uint256) {} catch {}
    }

    function startMBRNSale(uint8 sel, uint256 maxCdt, uint256 alloc) external {
        maxCdt = bound(maxCdt, 1, 1e21);
        alloc = bound(alloc, 1, 1e21);
        bytes32 denom = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(ltvDisco);
        try auction.startMBRNSale(maxCdt, denom, alloc) {} catch {}
    }

    function fulfillBadDebt(uint8 sel, uint256 amt) external {
        amt = bound(amt, 1, 1e21);
        bytes32 denom = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(buyer);
        try auction.fulfillBadDebt(denom, amt) returns (uint256, uint256) {} catch {}
    }

    function buySuppliedMBRN(uint256 amt) external {
        amt = bound(amt, 1, 1e21);
        vm.prank(buyer);
        try auction.buySuppliedMBRN(0, address(0), amt) returns (uint256, uint256) {} catch {}
    }

    function removeAuction(uint8 sel) external {
        address from = (sel % 2 == 0) ? owner : positions;
        vm.prank(from);
        try auction.removeAuction() {} catch {}
    }
}

/// @title AuctionInvariants
/// @notice 1:1 scaffold for `module auction_test`. Per the port plan,
///         AuctionInvariants library predicates run only from this handler;
///         the live Auction contract has no `_assertRateAssurance` hook.
contract AuctionInvariants is Test {
    Auction internal auction;
    AuctionHandler internal handler;
    MembraneToken internal cdt;
    NoopShortfallHandler internal shortfallHandler;
    NoopLtvDiscoSink internal sink;

    address internal constant OWNER = address(uint160(uint256(keccak256("owner"))));
    address internal constant GOV = address(uint160(uint256(keccak256("governance"))));
    address internal constant ORACLE = address(uint160(uint256(keccak256("oracle"))));
    address internal constant POSITIONS = address(uint160(uint256(keccak256("positions"))));
    address internal constant STAKING = address(uint160(uint256(keccak256("staking"))));
    address internal constant LTV_DISCO = address(uint160(uint256(keccak256("disco"))));
    address internal constant DEBT = address(uint160(uint256(keccak256("debt"))));
    address internal constant BUYER = address(uint160(uint256(keccak256("buyer"))));

    bytes32 internal constant CDT_DENOM = bytes32("cdt");
    bytes32 internal constant MBRN_DENOM = bytes32("mbrn");
    bytes32 internal constant ATOM = bytes32("uatom");
    bytes32 internal constant OSMO = bytes32("uosmo");

    /// @dev Mirrors `runInit = init(CFG)` from `auction_test.qnt`.
    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);

        Auction.Config memory cfg = Auction.Config({
            mbrnDenom: MBRN_DENOM,
            cdtDenom: CDT_DENOM,
            desiredAsset: bytes32("uosmo"),
            positionsContract: POSITIONS,
            stakingContract: STAKING,
            twapTimeframeM: 60,
            initialDiscount: 3e16,
            discountIncreaseTimeframeS: 60,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        auction = new Auction(OWNER, GOV, IERC20(address(cdt)), cfg);

        shortfallHandler = new NoopShortfallHandler();
        sink = new NoopLtvDiscoSink();

        // Phase O Stream 3.A — one-shot cross-organ wiring.
        vm.prank(OWNER);
        auction.initialize(
            address(shortfallHandler), address(0), LTV_DISCO, address(sink), address(0)
        );

        // Mint CDT supply for the buyer to fund the handler runs.
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, OWNER);
        vm.prank(OWNER);
        cdt.mint(BUYER, 1e30);
        vm.prank(BUYER);
        cdt.approve(address(auction), type(uint256).max);

        handler = new AuctionHandler(auction, cdt, OWNER, POSITIONS, STAKING, LTV_DISCO, BUYER);
        targetContract(address(handler));
    }

    function _liveConfig() internal view returns (Au.Config memory c) {
        (,,,,, uint256 twapM, uint256 init, uint256 timeframeS, uint256 inc,,) = auction.config();
        c.owner = auction.owner();
        c.governance = auction.governance();
        c.initial_discount = init;
        c.discount_increase = inc;
        c.timeframe = timeframeS;
        c.twap_period = twapM;
    }

    function _liveSale() internal view returns (Au.SaleSnapshot memory s) {
        bool active = auction.mbrnSaleActive();
        s.active = active;
        if (!active) {
            s.allocations = new Au.Allocation[](0);
            return s;
        }
        (uint256 maxCdt, uint256 cdtFulfilled,,) = auction.mbrnSale();
        s.max_cdt = maxCdt;
        s.cdt_fulfilled = cdtFulfilled;
        uint256 nAssets = auction.saleAssetCount();
        s.allocations = new Au.Allocation[](nAssets);
        uint256 outIdx;
        uint256 total = auction.saleAssetsLength();
        for (uint256 iter = 0; iter < total && outIdx < nAssets; ++iter) {
            bytes32 asset = auction.saleAssetAt(iter);
            if (auction.isAllocationActive(asset)) {
                Auction.AssetBadDebtAllocation memory a = auction.getAllocation(asset);
                s.allocations[outIdx] = Au.Allocation({
                    mbrn_allocated: a.mbrnAllocated,
                    mbrn_used: a.mbrnUsed,
                    cdt_bad_debt: a.cdtBadDebt,
                    cdt_fulfilled: a.cdtFulfilled
                });
                ++outIdx;
            }
        }
    }

    function _cdtInFee() internal view returns (bool) {
        (,,, bool exists) = auction.feeAuctions(CDT_DENOM);
        return exists;
    }

    // -----------------------------------------------------------------
    // Invariant suite — qnt:411-464
    // -----------------------------------------------------------------

    function invariant_discount_initial_bounded() public view {
        assertTrue(Au.inv_discount_initial_bounded(_liveConfig()));
    }

    function invariant_discount_increase_bounded() public view {
        assertTrue(Au.inv_discount_increase_bounded(_liveConfig()));
    }

    function invariant_timeframe_bounded() public view {
        assertTrue(Au.inv_timeframe_bounded(_liveConfig()));
    }

    function invariant_twap_bounded() public view {
        assertTrue(Au.inv_twap_bounded(_liveConfig()));
    }

    function invariant_no_cdt_in_fee_auctions() public view {
        assertTrue(Au.inv_no_cdt_in_fee_auctions(_cdtInFee()));
    }

    function invariant_mbrn_sale_allocations_consistent() public view {
        assertTrue(Au.inv_mbrn_sale_allocations_consistent(_liveSale()));
    }

    function invariant_mbrn_sale_summed_consistent() public view {
        assertTrue(Au.inv_mbrn_sale_summed_consistent(_liveSale()));
    }

    function invariant_owner_governance_distinct() public view {
        assertTrue(Au.inv_owner_governance_distinct(_liveConfig()));
    }

    function invariant_no_unilateral_capital_loss_path_AU() public view {
        assertTrue(Au.inv_no_unilateral_capital_loss_path_AU(_liveConfig()));
    }

    function invariant_safety() public view {
        assertTrue(Au.safety(_liveConfig(), _cdtInFee(), _liveSale()));
    }

    // -----------------------------------------------------------------
    // PHYSICAL-BACKING invariants (T-residue item 2): assert real CDT
    // custody with balanceOf, not internal accounting alone.
    //
    // CDT is minted exactly once — 1e30 to BUYER in setUp. In the reachable
    // action set the only addresses that ever hold CDT are the Auction (it
    // pulls proceeds in via swapForFee / fulfillBadDebt / buySuppliedMBRN) and
    // BUYER (the source of every pull and the sole refund target). No CDT is
    // burned (debtBurnSite unwired) or swept to a third party.
    // -----------------------------------------------------------------

    uint256 internal constant CDT_SUPPLY = 1e30;

    /// @notice Closed two-party CDT ledger: every CDT is held by either the
    ///         Auction or BUYER, so their balances must sum to total supply.
    ///         A leak to POSITIONS/STAKING/etc., or any mint/burn, breaks this.
    function invariant_cdt_conserved_between_auction_and_buyer() public view {
        assertEq(
            cdt.balanceOf(address(auction)) + cdt.balanceOf(BUYER),
            cdt.totalSupply(),
            "CDT must be held only by the auction or the buyer"
        );
        // Supply itself must never move — no CDT is minted or burned here.
        assertEq(cdt.totalSupply(), CDT_SUPPLY, "CDT supply must be conserved (no mint/burn)");
    }

    /// @notice The CDT the Auction physically holds must COVER its held-proceeds
    ///         accounting. `heldProceeds[denom]` is the CDT retained from
    ///         `swapForFee` (the `revenueRouter == 0` legacy-hold branch) and is
    ///         monotonic for this harness (initialize ran the one-shot sweep
    ///         before any swap). The balance also carries the bad-debt CDT slice
    ///         not tracked in `heldProceeds`, so the relation is `>=`.
    function invariant_cdt_backs_held_proceeds() public view {
        uint256 held = auction.heldProceeds(ATOM) + auction.heldProceeds(OSMO);
        assertGe(
            cdt.balanceOf(address(auction)),
            held,
            "CDT balance must cover held-proceeds accounting"
        );
    }

    // -----------------------------------------------------------------
    // Direct unit-test invocations of the library predicates.
    // Foundry's invariant runs do not register source coverage; these tests
    // do, ensuring 100% line + branch coverage on AuctionInvariants.sol.
    // -----------------------------------------------------------------

    function test_predicate_initial_discount_branches() public pure {
        Au.Config memory good = _goodCfgPure();
        assertTrue(Au.inv_discount_initial_bounded(good));

        Au.Config memory tooLow = _goodCfgPure();
        tooLow.initial_discount = 0;
        assertFalse(Au.inv_discount_initial_bounded(tooLow));

        Au.Config memory tooHigh = _goodCfgPure();
        tooHigh.initial_discount = 1e18;
        assertFalse(Au.inv_discount_initial_bounded(tooHigh));
    }

    function test_predicate_discount_increase_branches() public pure {
        Au.Config memory good = _goodCfgPure();
        assertTrue(Au.inv_discount_increase_bounded(good));

        Au.Config memory tooLow = _goodCfgPure();
        tooLow.discount_increase = 0;
        assertFalse(Au.inv_discount_increase_bounded(tooLow));

        Au.Config memory tooHigh = _goodCfgPure();
        tooHigh.discount_increase = 1e18;
        assertFalse(Au.inv_discount_increase_bounded(tooHigh));
    }

    function test_predicate_timeframe_branches() public pure {
        Au.Config memory good = _goodCfgPure();
        assertTrue(Au.inv_timeframe_bounded(good));

        Au.Config memory tooLow = _goodCfgPure();
        tooLow.timeframe = 0;
        assertFalse(Au.inv_timeframe_bounded(tooLow));

        Au.Config memory tooHigh = _goodCfgPure();
        tooHigh.timeframe = 10_000;
        assertFalse(Au.inv_timeframe_bounded(tooHigh));
    }

    function test_predicate_twap_branches() public pure {
        Au.Config memory good = _goodCfgPure();
        assertTrue(Au.inv_twap_bounded(good));

        Au.Config memory tooLow = _goodCfgPure();
        tooLow.twap_period = 1;
        assertFalse(Au.inv_twap_bounded(tooLow));

        Au.Config memory tooHigh = _goodCfgPure();
        tooHigh.twap_period = 10_000;
        assertFalse(Au.inv_twap_bounded(tooHigh));
    }

    function test_predicate_no_cdt_in_fee_branches() public pure {
        assertTrue(Au.inv_no_cdt_in_fee_auctions(false));
        assertFalse(Au.inv_no_cdt_in_fee_auctions(true));
    }

    function test_predicate_mbrn_sale_allocations_inactive() public pure {
        Au.SaleSnapshot memory s;
        s.active = false;
        s.allocations = new Au.Allocation[](0);
        assertTrue(Au.inv_mbrn_sale_allocations_consistent(s));
    }

    function test_predicate_mbrn_sale_allocations_consistent_branches() public pure {
        Au.SaleSnapshot memory good;
        good.active = true;
        good.allocations = new Au.Allocation[](2);
        good.allocations[0] = Au.Allocation({mbrn_allocated: 100, mbrn_used: 10, cdt_bad_debt: 100, cdt_fulfilled: 50});
        good.allocations[1] = Au.Allocation({mbrn_allocated: 200, mbrn_used: 200, cdt_bad_debt: 50, cdt_fulfilled: 50});
        assertTrue(Au.inv_mbrn_sale_allocations_consistent(good));

        Au.SaleSnapshot memory cdtOver;
        cdtOver.active = true;
        cdtOver.allocations = new Au.Allocation[](1);
        cdtOver.allocations[0] = Au.Allocation({mbrn_allocated: 100, mbrn_used: 0, cdt_bad_debt: 100, cdt_fulfilled: 200});
        assertFalse(Au.inv_mbrn_sale_allocations_consistent(cdtOver));

        Au.SaleSnapshot memory mbrnOver;
        mbrnOver.active = true;
        mbrnOver.allocations = new Au.Allocation[](1);
        mbrnOver.allocations[0] =
            Au.Allocation({mbrn_allocated: 100, mbrn_used: 200, cdt_bad_debt: 100, cdt_fulfilled: 50});
        assertFalse(Au.inv_mbrn_sale_allocations_consistent(mbrnOver));
    }

    function test_predicate_mbrn_sale_summed_inactive() public pure {
        Au.SaleSnapshot memory s;
        s.active = false;
        s.allocations = new Au.Allocation[](0);
        assertTrue(Au.inv_mbrn_sale_summed_consistent(s));
    }

    function test_predicate_mbrn_sale_summed_branches() public pure {
        Au.SaleSnapshot memory good;
        good.active = true;
        good.max_cdt = 100;
        good.cdt_fulfilled = 50;
        good.allocations = new Au.Allocation[](0);
        assertTrue(Au.inv_mbrn_sale_summed_consistent(good));

        Au.SaleSnapshot memory bad;
        bad.active = true;
        bad.max_cdt = 100;
        bad.cdt_fulfilled = 200;
        bad.allocations = new Au.Allocation[](0);
        assertFalse(Au.inv_mbrn_sale_summed_consistent(bad));
    }

    function test_predicate_owner_governance_distinct_branches() public pure {
        Au.Config memory good = _goodCfgPure();
        assertTrue(Au.inv_owner_governance_distinct(good));

        Au.Config memory bad = _goodCfgPure();
        bad.governance = bad.owner;
        assertFalse(Au.inv_owner_governance_distinct(bad));
    }

    function test_predicate_no_unilateral_capital_loss_path_AU() public pure {
        Au.Config memory good = _goodCfgPure();
        assertTrue(Au.inv_no_unilateral_capital_loss_path_AU(good));
    }

    function test_predicate_safety() public pure {
        Au.Config memory good = _goodCfgPure();
        Au.SaleSnapshot memory s;
        s.active = false;
        s.allocations = new Au.Allocation[](0);
        assertTrue(Au.safety(good, false, s));

        Au.Config memory bad = _goodCfgPure();
        bad.initial_discount = 0;
        assertFalse(Au.safety(bad, false, s));
    }

    function _goodCfgPure() internal pure returns (Au.Config memory c) {
        c.owner = address(1);
        c.governance = address(2);
        c.initial_discount = 3e16;
        c.discount_increase = 2e16;
        c.timeframe = 60;
        c.twap_period = 60;
    }
}
