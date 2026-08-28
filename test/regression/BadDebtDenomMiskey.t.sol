// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";

import {RealWiringFixture} from "../RealWiringFixture.sol";

/// @title  BadDebtDenomMiskey
/// @notice REGRESSION — bad-debt waterfall steps 2-7 are keyed by the CREDIT
///         denom instead of the liquidated position's COLLATERAL denom.
///
/// THE DEFECT
/// ----------
/// `LiquidationEngine._step7_claimUpdate` routes residual bad debt with:
///
///     bytes32 cd = creditDenom == bytes32(0) ? bytes32("cdt") : creditDenom;
///     sink.recordPendingBadDebt(cd, badDebt);          // LiquidationEngine.sol:1772,1793
///
/// `creditDenom` is `bytes32("CDT")` in BOTH deploy scripts
/// (DeployFullSystem.s.sol:342, DeployLiquidationCore.s.sol:181), so the value
/// that reaches `Cdp._absorbBadDebt(asset, amount)` is the protocol's CREDIT
/// denom — never `p.collateralAssets[i]`, which the engine tracks but never
/// consults here (LiquidationEngine.sol:247).
///
/// Every per-asset step of the cascade then reads a key space that only ever
/// holds COLLATERAL denoms:
///
///     step 2/4/6  epochRevenueAccumulation[asset]   Cdp.sol:2712
///     step 3      assetTotalMbrn[asset]             LtvDisco.sol:1526
///     step 5      trancheStates[asset][true]        Transmuter.sol:817
///     step 7      trancheStates[asset][false]       Transmuter.sol:854
///
/// `trancheStates` can ONLY be populated through `enterVault`, which gates on
/// `_requireValidCollateralAsset` (Transmuter.sol:3291-3299) — the fix for the
/// "ghost-tranche bug". CDT is not registered collateral, so `trancheStates`
/// under the credit denom is provably always zero. The interface states the
/// contract explicitly (IPhaseD.sol:134-136): the tranche key "MUST be a
/// registered collateral denom ... It is NOT the canonical CDT denom".
///
/// Nothing reverts. `absorbFromJunior` clamps `absorbed = min(amount,
/// total_staked)` with no validity gate, and every step in `_absorbBadDebt` is
/// try/catch-wrapped (Cdp.sol:2690-2775). So all six per-asset steps silently
/// absorb ZERO and `haircut = residual` (Cdp.sol:2764) dumps 100% of the loss
/// on step 8 — under a phantom asset that has no tranche depositors.
///
/// WHY THE SUITE MISSED IT
/// -----------------------
/// Every existing bad-debt test calls the absorption entrypoint DIRECTLY with a
/// hand-picked collateral denom (Cdp.t.sol:1120-1252 via MockLiquidationEngine;
/// Bug03.t.sol:238 with `liquidationEngine = address(this)`), so the engine's
/// denom choice is never exercised. The one end-to-end test that does drive a
/// real engine to bad debt (LiquidationQueueWiring.t.sol:297) asserts against a
/// MOCK disco that reserves regardless of denom — an entrypoint tautology.
///
/// This test drives a REAL liquidation through the REAL LiquidationEngine on the
/// fully-wired stack and asserts the position's own collateral tranches absorb.
///
/// EXPECTED: FAILS on current code (absorbs nothing), PASSES once the engine
///           routes bad debt under the position's collateral denom.
contract BadDebtDenomMiskeyTest is RealWiringFixture {
    /// @dev Junior/senior stake seeded under the REAL collateral denom (WETH).
    ///      A correct waterfall must find and slash these.
    uint256 internal constant JUNIOR_STAKE = 40_000e18;
    uint256 internal constant SENIOR_STAKE = 20_000e18;

    function setUp() public override {
        super.setUp();

        // RealWiringFixture stands up every organ but never wires the ENGINE's
        // own cross-organ graph. Mirror DeployFullSystem.s.sol:544-554 exactly;
        // :823 asserts `engine.badDebtSink() == cdp`, which is what makes the
        // bad-debt route live.
        vm.startPrank(OWNER);
        engine.initialize(
            address(cdp), // badDebtSink        (DeployFullSystem :823)
            address(0), // debtAuction        (not on this path)
            address(cdp), // feeExtractor
            address(0), // liqQueue           (no premium book — isolate the cascade)
            address(cdp), // positionView
            address(0xFEE), // protocolFeeRecipient
            address(0) // transmuterAssign   (badDebtSink takes priority, LE:1791)
        );
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(WETH, IERC20(address(wethToken)));
        vm.stopPrank();

        // Real tranche stake under the real collateral denom, via the real
        // `enterVault` gate. If these were zero the assertions below could not
        // distinguish "absorbed nothing" from "there was nothing to absorb".
        _seedTranche(BOB, WETH, true, JUNIOR_STAKE);
        _seedTranche(BOB, WETH, false, SENIOR_STAKE);
    }

    /// @notice A WETH-collateralised position is driven to insolvency through
    ///         the real engine. The WETH junior tranche MUST take the first
    ///         loss (BAD_DEBT_WATERFALL §5).
    function test_Insolvency_SlashesCollateralDenomJuniorTranche() public {
        assertEq(_trancheStaked(WETH, true), JUNIOR_STAKE, "setup: junior seeded");
        assertEq(_trancheStaked(WETH, false), SENIOR_STAKE, "setup: senior seeded");

        // 10 WETH @ $2000 = $20k backing 15k CDT (75% LTV, under the 80% cap).
        uint256 pid = _openBorrow(ALICE, 10e18, 15_000e18);
        uint256 debtOwed = cdp.positionDebt(pid);
        assertGt(debtOwed, 0, "setup: position carries debt");

        // Collapse WETH to dust. Collateral value now rounds to ~0, far below
        // `residualDustValue`, so `_step7_claimUpdate` books the ENTIRE debt as
        // bad debt (LiquidationEngine.sol:1767-1770) — a clean, unambiguous
        // insolvency with no queue/sell-wall partial recovery in the way.
        oracle.setPrice(WETH, 1e6);

        vm.prank(BOB);
        cdp.liquidate(pid, ALICE);

        uint256 juniorAfter = _trancheStaked(WETH, true);
        uint256 seniorAfter = _trancheStaked(WETH, false);

        // THE ASSERTION. Junior is the first-loss tranche for WETH; a solvent
        // waterfall MUST have debited it. On current code this reads
        // JUNIOR_STAKE — the loss was routed under bytes32("CDT"), where
        // `trancheStates` is structurally empty, so step 5 absorbed zero.
        assertLt(juniorAfter, JUNIOR_STAKE, "WETH junior tranche was never slashed by the cascade");

        // Belt-and-braces: with $15k of bad debt against $40k of junior stake
        // the junior alone should cover it and the senior should be untouched.
        assertEq(seniorAfter, SENIOR_STAKE, "senior slashed before junior exhausted");
    }

    /// @notice Direct proof of the mis-key, independent of how much any tranche
    ///         happens to absorb: the cascade must be invoked under the
    ///         position's collateral denom, not the credit denom.
    function test_Insolvency_CascadeIsKeyedByCollateralDenom() public {
        uint256 pid = _openBorrow(ALICE, 10e18, 15_000e18);
        oracle.setPrice(WETH, 1e6);

        vm.recordLogs();
        vm.prank(BOB);
        cdp.liquidate(pid, ALICE);

        // `BadDebtAbsorbed(bytes32 indexed asset, ...)` — Cdp.sol:699-710.
        bytes32 sig = keccak256(
            "BadDebtAbsorbed(bytes32,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256,uint256)"
        );

        bool seen;
        bytes32 keyedBy;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(cdp) && logs[i].topics.length > 1 && logs[i].topics[0] == sig) {
                seen = true;
                keyedBy = logs[i].topics[1];
            }
        }

        assertTrue(seen, "cascade never ran - the position did not reach bad debt");
        assertEq(keyedBy, WETH, "cascade keyed by the credit denom, not the position's collateral");
        assertTrue(keyedBy != CDT_DENOM, "cascade keyed by bytes32(\"CDT\")");
    }
}
