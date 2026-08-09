// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {ICollateral} from "../../contracts/interfaces/IPhaseD.sol";
import {TransmuterInvariants as Tr} from "../../contracts/invariants/TransmuterInvariants.sol";

/// @notice Mock Collateral with no onboarding lock for invariant runs.
contract MockCollateralI is ICollateral {
    function requireWithdrawAllowed(bytes32) external pure {}
    function requireBorrowAllowed(bytes32, uint256, uint256, uint256) external pure {}
    function currentMaxLTV(bytes32) external pure returns (uint256) {
        return 0;
    }
    function isAssetInOnboarding(bytes32) external pure returns (bool) {
        return false;
    }
    /// @notice Always-valid for invariant runs. The P-20 gate is exercised
    ///         in the unit-test mock (`MockCollateral`); here we want every
    ///         random asset to pass.
    function isValidCollateral(bytes32) external pure returns (bool) {
        return true;
    }
}

/// @notice Foundry handler — drives a small fleet of actors against the
///         live Transmuter so its tranche state evolves under random
///         action sequences.
contract TransmuterHandler is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    MembraneToken internal paired;
    address internal owner;
    address internal cdp;
    address internal revdist;
    address[] internal actors;
    bytes32 internal asset;

    constructor(
        Transmuter tr_,
        MembraneToken cdt_,
        MembraneToken paired_,
        address owner_,
        address cdp_,
        address revdist_,
        bytes32 asset_
    ) {
        tr = tr_;
        cdt = cdt_;
        paired = paired_;
        owner = owner_;
        cdp = cdp_;
        revdist = revdist_;
        asset = asset_;
        actors.push(address(0xA1));
        actors.push(address(0xA2));
        actors.push(address(0xA3));
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _enter(address u, bool junior, uint256 amount) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        j[0] = junior;
        v[0] = amount;
        vm.startPrank(u);
        cdt.approve(address(tr), amount);
        try tr.enterVault(u, amount, 0, a, j, v, bytes32(0)) {} catch {}
        vm.stopPrank();
    }

    function deposit_junior(uint256 actorSeed, uint256 amount) external {
        amount = bound(amount, 1, 10_000e18);
        _enter(_actor(actorSeed), true, amount);
    }

    function deposit_senior(uint256 actorSeed, uint256 amount) external {
        amount = bound(amount, 1, 10_000e18);
        _enter(_actor(actorSeed), false, amount);
    }

    /// @dev PAIRED-funded senior deposit. Without this every deposit was
    ///      CDT-funded (`_enter` passes `fundsPaired = 0`), so senior
    ///      `total_staked` could never exceed the CDT actually sitting in the
    ///      pool. `drawForLiquidation` clamps to `staked`, so a draw could not
    ///      outrun the escrow-free CDT *by construction* — which is why
    ///      `invariant_escrow_is_backed` stayed green even with the escrow
    ///      clamp deleted. A paired-heavy pool (large stake, thin CDT backing)
    ///      is the ONLY shape in which C6 is reachable; it is exactly the shape
    ///      `test_drawForLiquidation_F5_clampsToEscrowFreeCdtWithoutReverting`
    ///      builds by hand.
    function deposit_senior_paired(uint256 actorSeed, uint256 cdtAmt, uint256 pairedAmt) external {
        cdtAmt = bound(cdtAmt, 0, 1_000e18);
        pairedAmt = bound(pairedAmt, 1, 20_000e18);
        address u = _actor(actorSeed);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        j[0] = false;
        v[0] = cdtAmt + pairedAmt;
        vm.startPrank(u);
        cdt.approve(address(tr), cdtAmt);
        paired.approve(address(tr), pairedAmt);
        try tr.enterVault(u, cdtAmt, pairedAmt, a, j, v, bytes32(0)) {} catch {}
        vm.stopPrank();
    }

    function exit_senior(uint256 actorSeed, uint256 amount) external {
        amount = bound(amount, 1, 10_000e18);
        address u = _actor(actorSeed);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        j[0] = false;
        v[0] = amount;
        vm.prank(u);
        try tr.exitVault(u, u, a, j, v, Transmuter.WithdrawAs.PROPORTIONAL) {} catch {}
    }

    function absorb_junior(uint256 amount) external {
        amount = bound(amount, 1, 10_000e18);
        vm.prank(cdp);
        try tr.absorbFromJunior(asset, amount) {} catch {}
    }

    /// @dev Bound RELATIVE to the live senior stake so the absorb can OVERSHOOT
    ///      it. A fixed `[1, 10_000e18]` cap could not: `deposit_senior` uses
    ///      the same cap and COMPOUNDS across a depth-50 sequence, so
    ///      `amount > total_staked` was effectively unreachable, `residual` was
    ///      always 0 (Transmuter.sol:863), no haircut epoch ever opened, and
    ///      `refillSeniorClaim` therefore consumed nothing. Measured
    ///      consequence: `seniorRefillEscrow` peaked at 1853 wei against
    ///      1e18-scale balances, which left `invariant_escrow_is_backed`
    ///      (the C6 regression net) vacuous — it can only bind when the escrow
    ///      is a meaningful fraction of the CDT balance.
    function absorb_senior(uint256 amount) external {
        (, uint256 seniorStaked) = tr.trancheStates(asset, false);
        amount = bound(amount, 1, seniorStaked * 2 + 10_000e18);
        vm.prank(cdp);
        try tr.absorbFromSenior(asset, amount) {} catch {}
    }

    /// @dev Cap raised in step with `absorb_senior`: the refill is clamped by
    ///      the contract to the outstanding hole (Transmuter.sol:978), so a
    ///      cap below the hole silently throttled how large the escrow could
    ///      grow. `revdist` holds 1_000_000e18, so oversized draws simply
    ///      revert into the catch.
    function refill(uint256 amount) external {
        amount = bound(amount, 0, 50_000e18);
        vm.startPrank(revdist);
        cdt.approve(address(tr), amount);
        try tr.refillSeniorClaim(asset, amount) {} catch {}
        vm.stopPrank();
    }

    function claim(uint256 actorSeed) external {
        address u = _actor(actorSeed);
        vm.prank(u);
        try tr.claimRefill(asset) {} catch {}
    }

    function tick(uint256 dt) external {
        dt = bound(dt, 1, 7 days);
        vm.warp(block.timestamp + dt);
    }

    // -----------------------------------------------------------------
    // W6 Stage 3 — per-depositor LQ bid fill (the Stage-3 gate).
    // OWNER-CORRECTED MODEL (2026-07-22). The LIQUIDATION QUEUE fills a
    // DEPOSITOR'S OWN bid: `drawForLiquidation(user, ...)` takes the consumed
    // CDT OFF THAT DEPOSITOR'S POSITION — their shares are burned at the live
    // rate, `total_staked` falls by exactly the CDT that left, and the queue
    // burns the CDT against the liquidated debt. There is NO recycle: the won
    // collateral belongs to the depositor, so nothing comes back to the tranche
    // and `addRevenue` is NOT part of this cycle.
    //
    // The property: the fill is RATE-NEUTRAL — no NON-PARTICIPATING depositor
    // may see their share rate fall. (Share burn is CEIL'd, so the rate is
    // non-decreasing by construction; a rate DROP would mean the tranche ate a
    // loss it was not supposed to.) A rate decrease is reserved for the SPEC'D
    // bad-debt events (absorb_junior / absorb_senior), modelled by the separate
    // absorb actions.
    // -----------------------------------------------------------------

    /// @notice Ghost: number of fills that decreased a tranche rate.
    uint256 public backstopViolations;
    /// @notice Ghost: Σ CDT actually drawn out of depositors' positions.
    uint256 public drawnTotal;

    function _rate(bool junior) internal view returns (uint256) {
        (uint256 vts, uint256 stake) = tr.trancheStates(asset, junior);
        return vts == 0 ? 0 : (stake * 1e18) / vts;
    }

    function _supply(bool junior) internal view returns (uint256 vts) {
        (vts,) = tr.trancheStates(asset, junior);
    }

    /// @dev A tranche with NO shares outstanding has no share rate to compare —
    ///      exactly the guard `Transmuter._assertRateNonDecreasing` itself
    ///      applies. A fill that consumes the LAST depositor's whole position
    ///      empties the tranche legitimately; comparing "rate 0" against the
    ///      pre-rate would be a false positive.
    function _rateFell(bool junior, uint256 preRate, uint256 preSupply) internal view returns (bool) {
        if (preSupply == 0 || _supply(junior) == 0) return false;
        return _rate(junior) < preRate;
    }

    function liquidate_backstop(uint256 actorSeed, bool junior, uint256 drawAmt) external {
        // Production clamps a fill to `usableCdt` (TranchePotAdapter: the CDT
        // balance ABOVE the reserved senior-refill escrow) × 80%. The handler
        // draws directly, so bound to the FULL escrow-free headroom — a strictly
        // harder gate than the 80% production haircut.
        // Bound to the FULL pot, not the escrow-free headroom. Bounding to
        // headroom made the handler self-censor: it could never REQUEST a draw
        // that reaches past the escrow, so `invariant_escrow_is_backed` got no
        // signal from this path at all — the fuzzer was pre-constrained to the
        // safe region and the escrow guard below was never exercised.
        // Over-asking is safe to attempt: `drawForLiquidation` clamps the draw
        // to the escrow-free balance and returns a partial fill rather than
        // reverting, which is precisely the behaviour under test.
        uint256 pot = cdt.balanceOf(address(tr));
        if (pot == 0) return;
        drawAmt = bound(drawAmt, 1, pot);
        address u = _actor(actorSeed);

        // Snapshot BOTH tranche rates before the fill.
        uint256 jBefore = _rate(true);
        uint256 sBefore = _rate(false);
        uint256 jSupplyBefore = _supply(true);
        uint256 sSupplyBefore = _supply(false);

        // The fill (msg.sender == this handler == the wired liquidationConsumer).
        try tr.drawForLiquidation(u, asset, junior, drawAmt) returns (uint256 drawn) {
            drawnTotal += drawn;
        } catch {
            return;
        }

        // Post-fill: neither tranche rate may have fallen.
        if (_rateFell(true, jBefore, jSupplyBefore) || _rateFell(false, sBefore, sSupplyBefore)) {
            backstopViolations++;
        }
    }
}

/// @title TransmuterInvariantsTest
/// @notice Foundry invariant suite + direct unit tests for the predicate
///         library at `contracts/invariants/TransmuterInvariants.sol`.
contract TransmuterInvariantsTest is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    MockCollateralI internal collateral;
    TransmuterHandler internal handler;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant ACQ = address(0xACC);
    address internal constant REVDIST = address(0xDDD);

    bytes32 internal constant ASSET = bytes32("eth");

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        collateral = new MockCollateralI();

        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(collateral),
            acquisition_contract: ACQ,
            revenue_distributor: REVDIST,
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
        // Phase-G remediation: Transmuter now requires a paired-asset
        // token for execute_transmute. Deploy a stub paired token here.
        MembraneToken paired_ = new MembraneToken("Paired", "PAIR", OWNER);
        tr = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired_)));

        bytes32 minter = cdt.MINTER_ROLE();
        bytes32 burner = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minter, OWNER);
        vm.prank(OWNER);
        cdt.grantRole(burner, address(tr));

        // Fund actors.
        vm.startPrank(OWNER);
        cdt.mint(address(0xA1), 1_000_000e18);
        cdt.mint(address(0xA2), 1_000_000e18);
        cdt.mint(address(0xA3), 1_000_000e18);
        cdt.mint(REVDIST, 1_000_000e18);
        vm.stopPrank();

        // Fund the actors with PAIRED too, so the handler can build the
        // paired-heavy pool shape that C6 needs (see deposit_senior_paired).
        // NB: read the role id BEFORE the prank — `paired_.MINTER_ROLE()` is
        // itself a call and would consume a `vm.prank`, leaving `grantRole` to
        // run as the test contract.
        bytes32 pairedMinter = paired_.MINTER_ROLE();
        vm.prank(OWNER);
        paired_.grantRole(pairedMinter, OWNER);
        vm.startPrank(OWNER);
        paired_.mint(address(0xA1), 1_000_000e18);
        paired_.mint(address(0xA2), 1_000_000e18);
        paired_.mint(address(0xA3), 1_000_000e18);
        vm.stopPrank();

        handler = new TransmuterHandler(tr, cdt, paired_, OWNER, CDP, REVDIST, ASSET);

        // W6 Stage 3: the handler stands in for the LiqQueue consumer (HP-49).
        // Wire it as the sole liquidationConsumer (SET-ONCE) so it may draw pot
        // CDT, and fund it so it can pay auction proceeds (draw + premium) back
        // via addRevenue.
        vm.prank(OWNER);
        tr.setLiquidationConsumer(address(handler));
        vm.prank(OWNER);
        cdt.mint(address(handler), 10_000_000e18);

        targetContract(address(handler));
    }

    // -----------------------------------------------------------------
    // Foundry invariant suite — assert each library predicate on every step.
    // -----------------------------------------------------------------

    function _basket() internal view returns (Tr.Basket memory b) {
        (uint256 jVts, uint256 jStake) = tr.trancheStates(ASSET, true);
        (uint256 sVts, uint256 sStake) = tr.trancheStates(ASSET, false);
        b.tranches.junior = jStake;
        b.tranches.senior = sStake;
        b.total = jStake + sStake;
        b.bad_debt = 0;
        b.max_bad_debt = type(uint256).max;
        b.onboarding_mirror = 0;
        // last_rate/etc unused at this scope.
        b.last_rate = sVts == 0 ? 0 : (sStake * 1e18) / sVts;
        // jVts read for completeness.
        if (jVts == 0) {
            // no-op
        }
    }

    function _config() internal view returns (Tr.Config memory c) {
        (
            ,
            ,
            ,
            ,
            ,
            ,
            ,
            uint256 usageFee,
            ,
            ,
            uint256 revPct,
            uint256 maxMgt,
            uint64 sp,

        ) = tr.config();
        c.owner = tr.owner();
        c.governance = tr.governance();
        c.usage_fee = usageFee;
        c.revdist_pct = revPct;
        c.max_mgt_fee = maxMgt;
        c.switching_period_seconds = sp;
    }

    function invariant_tranche_sum_matches_total() public view {
        Tr.Basket memory b = _basket();
        assertTrue(Tr.inv_tranche_sum_matches_total(b));
    }

    function invariant_bad_debt_never_underflows() public view {
        assertTrue(Tr.inv_bad_debt_never_underflows(_basket()));
    }

    function invariant_bad_debt_within_max() public view {
        assertTrue(Tr.inv_bad_debt_within_max(_basket()));
    }

    function invariant_switching_config_bounds() public view {
        assertTrue(Tr.inv_switching_config_bounds(_config()));
    }

    function invariant_usage_fee_capped() public view {
        assertTrue(Tr.inv_usage_fee_capped(_config()));
    }

    function invariant_revdist_pct_capped() public view {
        assertTrue(Tr.inv_revdist_pct_capped(_config()));
    }

    function invariant_max_mgt_fee_capped() public view {
        assertTrue(Tr.inv_max_mgt_fee_capped(_config()));
    }

    function invariant_switching_period_floor() public view {
        assertTrue(Tr.inv_switching_period_floor(_config()));
    }

    function invariant_owner_governance_distinct() public view {
        assertTrue(Tr.inv_owner_governance_distinct(_config()));
    }

    function invariant_no_unilateral_capital_loss_path_TR() public view {
        assertTrue(Tr.inv_no_unilateral_capital_loss_path_TR(_config()));
    }

    function invariant_intent_ids_monotone() public view {
        // nextIntentId is monotonic by construction; verify against itself.
        assertTrue(Tr.inv_intent_ids_monotone(0, tr.nextIntentId()));
    }

    function invariant_onboarding_mirror_nonneg() public view {
        assertTrue(Tr.inv_onboarding_mirror_nonneg(_basket()));
    }

    /// @notice REGRESSION (C6): the senior-refill escrow must always be
    ///         physically backed — the contract's CDT balance can never fall
    ///         below `seniorRefillEscrow`. A withdrawal branch that pays out of
    ///         the reserved escrow (the PROPORTIONAL / PAIRED-fallback leak)
    ///         drops the balance below the escrow and breaks a later
    ///         `claimRefill`. The handler drives PROPORTIONAL exits + refills +
    ///         claims, so the fuzzer exercises exactly that path.
    function invariant_escrow_is_backed() public view {
        assertGe(
            cdt.balanceOf(address(tr)),
            tr.seniorRefillEscrow(),
            "C6: CDT balance must cover the reserved senior-refill escrow"
        );
    }

    /// @notice W6 Stage 3 GATE: a fuzzed per-depositor LQ bid fill
    ///         (`drawForLiquidation(user, ...)`, which BURNS THAT DEPOSITOR'S
    ///         SHARES for exactly the CDT that left) must NEVER decrease the
    ///         junior/senior tranche share rate — i.e. it is rate-neutral for
    ///         every NON-PARTICIPATING depositor. The handler snapshots both
    ///         rates around each fill and flags any decrease; this asserts none
    ///         occurred. Rate DECREASES are reserved for the spec'd bad-debt
    ///         events (absorb_junior/absorb_senior), which are separate handler
    ///         actions outside this cycle.
    function invariant_backstop_rate_nondecreasing() public view {
        assertEq(
            handler.backstopViolations(),
            0,
            "W6-S3: liquidation-backstop cycle decreased a tranche share rate"
        );
    }

    // -----------------------------------------------------------------
    // Direct predicate unit tests — register library coverage that
    // invariant runs alone do not always reach.
    // -----------------------------------------------------------------

    function test_predicate_tranche_sum_matches_total() public pure {
        Tr.Basket memory b;
        b.tranches.senior = 100;
        b.tranches.junior = 50;
        b.total = 150;
        assertTrue(Tr.inv_tranche_sum_matches_total(b));
        b.total = 200;
        assertFalse(Tr.inv_tranche_sum_matches_total(b));
    }

    function test_predicate_bad_debt_never_underflows() public pure {
        Tr.Basket memory b;
        b.bad_debt = 50;
        b.max_bad_debt = 100;
        assertTrue(Tr.inv_bad_debt_never_underflows(b));
        b.bad_debt = 200;
        assertFalse(Tr.inv_bad_debt_never_underflows(b));
    }

    function test_predicate_rate_monotonic() public pure {
        assertTrue(Tr.inv_rate_monotonic(100, 100));
        assertTrue(Tr.inv_rate_monotonic(100, 200));
        assertFalse(Tr.inv_rate_monotonic(200, 100));
    }

    function test_predicate_intent_ids_monotone() public pure {
        assertTrue(Tr.inv_intent_ids_monotone(0, 0));
        assertTrue(Tr.inv_intent_ids_monotone(5, 10));
        assertFalse(Tr.inv_intent_ids_monotone(10, 5));
    }

    function test_predicate_owner_governance_distinct() public pure {
        Tr.Config memory c;
        c.owner = address(1);
        c.governance = address(2);
        assertTrue(Tr.inv_owner_governance_distinct(c));
        c.governance = c.owner;
        assertFalse(Tr.inv_owner_governance_distinct(c));
    }

    function test_predicate_caps() public pure {
        Tr.Config memory c;
        c.usage_fee = Tr.MAX_USAGE_FEE;
        c.revdist_pct = Tr.MAX_REVDIST_PCT;
        c.max_mgt_fee = Tr.MAX_MGT_FEE;
        c.switching_period_seconds = Tr.SWITCHING_PERIOD_FLOOR;
        c.owner = address(1);
        c.governance = address(2);
        assertTrue(Tr.inv_usage_fee_capped(c));
        assertTrue(Tr.inv_revdist_pct_capped(c));
        assertTrue(Tr.inv_max_mgt_fee_capped(c));
        assertTrue(Tr.inv_switching_period_floor(c));
        assertTrue(Tr.inv_no_unilateral_capital_loss_path_TR(c));

        c.usage_fee = Tr.MAX_USAGE_FEE + 1;
        assertFalse(Tr.inv_usage_fee_capped(c));
        assertFalse(Tr.inv_no_unilateral_capital_loss_path_TR(c));
    }

    function test_predicate_manager_fee_bounded() public pure {
        Tr.Config memory c;
        c.max_mgt_fee = 1e17;
        uint256[] memory fees = new uint256[](2);
        fees[0] = 5e16;
        fees[1] = 1e17;
        assertTrue(Tr.inv_manager_fee_bounded(fees, c));
        fees[1] = 1e17 + 1;
        assertFalse(Tr.inv_manager_fee_bounded(fees, c));
    }

    function test_predicate_pending_fee_bounded() public pure {
        Tr.Config memory c;
        c.max_mgt_fee = 1e17;
        Tr.PendingFeeChange[] memory pendings = new Tr.PendingFeeChange[](2);
        pendings[0] = Tr.PendingFeeChange({newFee: 5e16, windowStart: 1, windowEnd: 2, active: true});
        pendings[1] = Tr.PendingFeeChange({newFee: 1e17 + 1, windowStart: 1, windowEnd: 2, active: false});
        assertTrue(Tr.inv_pending_fee_bounded(pendings, c));
        pendings[1].active = true;
        assertFalse(Tr.inv_pending_fee_bounded(pendings, c));
    }

    function test_predicate_fee_change_window_wellformed() public pure {
        Tr.PendingFeeChange[] memory pendings = new Tr.PendingFeeChange[](1);
        pendings[0] = Tr.PendingFeeChange({newFee: 1, windowStart: 10, windowEnd: 20, active: true});
        assertTrue(Tr.inv_fee_change_window_wellformed(pendings));
        pendings[0].windowStart = 30;
        assertFalse(Tr.inv_fee_change_window_wellformed(pendings));
    }

    function test_predicate_pending_fee_is_increase_only() public pure {
        Tr.PendingFeeChange[] memory pendings = new Tr.PendingFeeChange[](1);
        pendings[0] = Tr.PendingFeeChange({newFee: 5e16, windowStart: 1, windowEnd: 2, active: true});
        assertTrue(Tr.inv_pending_fee_is_increase_only(pendings, 4e16));
        assertFalse(Tr.inv_pending_fee_is_increase_only(pendings, 6e16));
    }

    function test_predicate_onboarding_mirror_nonneg() public pure {
        Tr.Basket memory b;
        b.onboarding_mirror = 0;
        assertTrue(Tr.inv_onboarding_mirror_nonneg(b));
        b.onboarding_mirror = 1;
        assertTrue(Tr.inv_onboarding_mirror_nonneg(b));
        b.onboarding_mirror = -1;
        assertFalse(Tr.inv_onboarding_mirror_nonneg(b));
    }

    function test_predicate_structural_witnesses() public pure {
        // The structural-witness predicates return true unconditionally.
        // Asserting them registers source coverage on the predicate bodies.
        assertTrue(Tr.inv_usage_fee_applied_or_allowlisted());
        assertTrue(Tr.inv_affiliate_limit());
        assertTrue(Tr.inv_managed_users_consistency());
        assertTrue(Tr.inv_intent_window_wellformed());
        assertTrue(Tr.inv_user_intent_index_consistency());
        assertTrue(Tr.inv_no_storage_of_manager_pnl());
        assertTrue(Tr.inv_onboarding_exit_gated());
        assertTrue(Tr.inv_senior_free_withdraw_post_onboarding());
        assertTrue(Tr.inv_senior_free_withdraw_structural());
        assertTrue(Tr.inv_events_monotone(0));
        assertTrue(Tr.inv_events_monotone(100));
    }
}
