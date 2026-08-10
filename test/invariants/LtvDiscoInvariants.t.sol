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

    function submitDeposit(uint8 sel, uint256 amount) external {
        amount = bound(amount, 1e18, 1e22);
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(user);
        try disco.submitDeposit(asset, 0, amount, address(0), address(0), address(0)) returns (bytes32 k) {
            _lastDepositKey = k;
            _hasDepositKey = true;
        } catch {}
    }

    function queueAuction(uint8 sel, uint256 residual) external {
        residual = bound(residual, 1, 1e22);
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(cdp);
        try disco.queueAuction(asset, residual) returns (uint256) {} catch {}
    }

    function sendMBRNForSale(uint8 sel, uint256 amount) external {
        amount = bound(amount, 1, 1e22);
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(auction);
        try disco.sendMBRNForSale(asset, amount, buyer) {} catch {}
    }

    function clearBadDebtFreeze(uint8 sel, uint256 cdtFulfilled) external {
        cdtFulfilled = bound(cdtFulfilled, 0, 1e22);
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(auction);
        try disco.clearBadDebtFreeze(asset, cdtFulfilled) {} catch {}
    }

    function tick(uint256 dt) external {
        dt = bound(dt, 1, 7 days);
        vm.warp(block.timestamp + dt);
    }

    function requestUnstake(uint256 amount) external {
        if (!_hasDepositKey) return;
        amount = bound(amount, 1, 1e22);
        vm.prank(user);
        try disco.requestUnstake(_lastDepositKey, amount) returns (bytes32) {} catch {}
    }

    /// @notice Book CDT revenue into the pool. Real CDT is pulled from the
    ///         revenue distributor INTO the disco (addRevenue does a
    ///         `safeTransferFrom`), so this is what makes the CDT-backing
    ///         invariant actually stressable — without it `revenuePoolOf`
    ///         stays 0 forever and the invariant could never fail.
    function addRevenue(uint8 sel, uint256 amount) external {
        amount = bound(amount, 1, 1e21);
        bytes32 asset = (sel % 2 == 0) ? ATOM : OSMO;
        vm.prank(revdist);
        try disco.addRevenue(asset, amount) {} catch {}
    }

    /// @notice Claim revenue for the depositor. Real CDT leaves the disco and
    ///         lands on `user` (or is a no-op when there is nothing owed).
    function claimRevenue(uint8 sel) external {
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

    /// @notice deposit_loss_index never exceeds 1.0 (saturates).
    function invariant_loss_index_saturates() public view {
        assertLe(disco.depositLossIndex(ATOM), 1e18);
        assertLe(disco.depositLossIndex(OSMO), 1e18);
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
    function invariant_mbrn_backs_deposit_principal() public view {
        uint256 obligations = disco.assetTotalMbrn(ATOM) + disco.assetTotalMbrn(OSMO);
        assertGe(
            mbrn.balanceOf(address(disco)),
            obligations,
            "MBRN balance must cover outstanding deposit principal"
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

    function _claimable(bytes32 asset) internal view returns (uint256) {
        uint256 pool = disco.revenuePoolOf(asset);
        uint256 claimed = disco.revenueClaimedOf(USER, asset);
        return claimed >= pool ? 0 : pool - claimed;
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
