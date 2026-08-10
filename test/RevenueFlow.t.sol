// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Debt} from "../contracts/Debt.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

/// @dev Minimal stand-in for the CDP in the revenue pull chain: the
///      RevenueDistributor resolves the Debt organ via the CDP's public
///      `debtContract` var. Everything downstream (Debt, RevDist) is REAL —
///      this suite exists precisely because the previous unit tests pranked
///      a bare mock CDP address and never exercised the cross-organ path
///      (mock-tautology blindspot; see N1 incident log).
contract CdpDebtSourceStub {
    address public debtContract;

    function setDebtContract(address debt_) external {
        debtContract = debt_;
    }
}

/// @title  RevenueFlowTest
/// @notice Class detector for the interest-revenue path. Interest accrued
///         into `Debt.basket.pending_revenue` must be COLLECTED from a real
///         borrower repayment and land in the RevenueDistributor's
///         distribution accounting under a REAL COLLATERAL DENOM.
///
///         HISTORY — two bugs of the same class, both caused by a hook whose
///         other end did not exist:
///           - RDP-15 (2026-07-12): `Debt.takeRevenue()` had zero callers, so
///             all interest revenue was orphaned. Fixed by auto-pulling from
///             `distribute(bytes32("CDT"))`.
///           - THIS ROUND: that fix keyed everything under the canonical CDT
///             denom, which is NOT a registered collateral. The Transmuter's
///             `addRevenue` gates on `_requireValidCollateralAsset` so the
///             junior+senior legs (80% of the split) could never credit it,
///             and `LtvDisco.addExcessYield` had no validation at all so the
///             disco leg silently booked into an unclaimable pool.
///
///         The model is now COLLECT-on-repay, not MINT-on-pull. Revenue is
///         never minted: `Cdp.repay` splits the repayment, burns principal,
///         forwards the interest slice as real CDT, and attributes it per
///         collateral denom. `takeRevenue()` and the CDT key are both gone.
///
///         This suite covers the Debt<->RevDist protocol with a stub CDP.
///         The full real-contract path (real Cdp/Transmuter/LtvDisco) lives
///         in test/integration/RevenueDistributionIntegration.t.sol.
///
///         Rust parity anchors:
///           - cdp/src/rates.rs:1280/1282 — one accrual figure books BOTH
///             `total_pending` and `position.pending_interest`
///           - cdp/src/positions.rs:3683-3812 — `credit_burn_rev_msg` splits
///             a repayment into burn + revenue; decrement at :3783
///           - cdp/src/contract.rs:441-452 — `take_revenue` SENDS held
///             tokens; it never mints
contract RevenueFlowTest is Test {
    Debt internal debt;
    RevenueDistributor internal rd;
    MembraneToken internal cdt;
    CdpDebtSourceStub internal cdp;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant KEEPER = address(0x6EE9);
    address internal constant BOB = address(0x2222);

    /// @dev A REAL collateral denom. The old CDT key is deliberately absent.
    bytes32 internal constant ATOM = bytes32("atom");

    function _defaultSplit() internal pure returns (RevenueDistributor.RevenueSplit memory) {
        return RevenueDistributor.RevenueSplit({
            disco_ratio: 16e16,
            junior_ratio: 50e16,
            senior_ratio: 30e16,
            reserve_ratio: 4e16
        });
    }

    function setUp() public {
        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        cdp = new CdpDebtSourceStub();

        // Real RevenueDistributor. Disco/Transmuter sinks left zero — they
        // are optional (graceful skip) and irrelevant to the pull path.
        rd = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), _defaultSplit(), address(0), 0);
        vm.prank(OWNER);
        rd.initialize(address(cdp), address(0), address(0));

        // Real Debt with a seeded principal so accrual produces revenue.
        Debt.Basket memory initial = Debt.Basket({
            cdt_minted: 1_000_000e18,
            pending_revenue: 0,
            debt_cap: 100_000_000e18,
            base_interest_rate: 5e16, // 5%/yr
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        debt = new Debt(OWNER, GOV, address(cdp), IERC20(address(cdt)), initial, 1e17);
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(debt));
        vm.prank(OWNER);
        debt.initialize(address(0), address(rd));

        cdp.setDebtContract(address(debt));
    }

    /// @dev The CDP books the per-position discounted figure it just added to
    ///      `p.pending_interest` (Cdp.sol `_accruePosition` STEP 3).
    function _accrue(uint256 amount) internal returns (uint256 pending) {
        vm.prank(address(cdp));
        debt.recordAccruedInterest(amount);
        (, pending,,,,,) = debt.basket();
    }

    /// @dev Simulate exactly what `Cdp.repay` does with the interest slice of
    ///      a repayment: forward the borrower's REAL CDT to the distributor,
    ///      attribute it to the collateral denom, and draw the ledger down.
    ///      No mint anywhere — the CDT already exists because a borrower paid it.
    function _collectInterest(bytes32 asset, uint256 amount) internal {
        vm.startPrank(address(cdp));
        cdt.transfer(address(rd), amount);
        rd.recordRevenue(asset, amount);
        debt.settleRevenue(amount);
        vm.stopPrank();
    }

    /// @dev Put real CDT in the stub CDP's hands, standing in for the CDT a
    ///      borrower hands over on repay.
    function _fundRepayer(uint256 amount) internal {
        // NB: hoist the role read — `vm.prank` applies to the next CALL, and
        // an inline `cdt.MINTER_ROLE()` would consume it.
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.startPrank(OWNER);
        cdt.grantRole(minterRole, OWNER);
        cdt.mint(address(cdp), amount);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // Instance regression: accrued interest reaches the distributor's
    // DISTRIBUTION ACCOUNTING via a real repayment, keyed by collateral.
    // ---------------------------------------------------------------

    function test_Regression_CollectedInterestReachesDistributionAccounting() public {
        // [STEP 1: accrue — bookkeeping only, no CDT moves]
        uint256 pending = _accrue(50_000e18);
        assertEq(pending, 50_000e18, "ledger takes the per-position figure verbatim");
        assertEq(cdt.balanceOf(address(rd)), 0, "accrual alone delivers no CDT");

        // [STEP 2: a borrower repays; the CDP forwards the interest slice]
        _fundRepayer(50_000e18);
        uint256 supplyBefore = cdt.totalSupply();
        _collectInterest(ATOM, 50_000e18);

        // [STEP 3: THE assertions — real CDT, real key, ledger drawn down]
        assertEq(cdt.totalSupply(), supplyBefore, "collection must not mint");
        assertEq(cdt.balanceOf(address(rd)), 50_000e18, "real repaid CDT arrived");
        assertEq(rd.epochRevenueAccumulation(ATOM), 50_000e18, "credited under COLLATERAL denom");
        assertEq(rd.perAssetRevenueAttribution(ATOM), 50_000e18, "attribution is no longer write-only");

        (, uint256 pendingAfter,,,,,) = debt.basket();
        assertEq(pendingAfter, 0, "ledger tracks UNCOLLECTED interest only");

        // [STEP 4: and it distributes]
        // SEV-4 rebase: distribute()'s return value now counts only DELIVERED
        // legs. This fixture leaves both sinks unwired (address(0)), so every
        // non-reserve wei parks in the held* accumulators and the return is
        // legitimately 0 — asserting on it was a proxy for the old overstated
        // accounting. Assert the STATE deltas instead: the full collected
        // amount must land in reserve + held accumulators (nothing evaporates).
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
        uint256 reserveBefore = rd.reserveAccumulation();
        uint256 heldBefore = rd.heldTransmuterJuniorFor(ATOM) + rd.heldTransmuterSeniorFor(ATOM)
            + rd.heldDiscoFor(ATOM);
        vm.prank(KEEPER);
        rd.distribute(ATOM);
        uint256 accountedFor = (rd.reserveAccumulation() - reserveBefore)
            + (rd.heldTransmuterJuniorFor(ATOM) + rd.heldTransmuterSeniorFor(ATOM)
                + rd.heldDiscoFor(ATOM) - heldBefore);
        assertEq(accountedFor, 50_000e18, "collected revenue flows through distribute() into reserve + held accounting");
        assertEq(rd.epochRevenueAccumulation(ATOM), 0, "epoch consumed by distribute()");
    }

    // ---------------------------------------------------------------
    // The mint is gone. This is the assertion the old suite could not make
    // because `takeRevenue()` minted by design.
    // ---------------------------------------------------------------

    function test_Accrual_NeverMintsCdt() public {
        uint256 supplyBefore = cdt.totalSupply();
        _accrue(50_000e18);
        assertEq(cdt.totalSupply(), supplyBefore, "accrual must not mint CDT");
        assertEq(cdt.balanceOf(address(rd)), 0, "accrual must not deliver CDT");
    }

    // ---------------------------------------------------------------
    // Guard against reintroducing the canonical-CDT distribution key. If a
    // future change routes revenue under bytes32("CDT") again, the tranche
    // legs silently break (that key is not registered collateral).
    // ---------------------------------------------------------------

    function test_Regression_NoRevenueKeyedUnderCanonicalCdtDenom() public {
        _accrue(50_000e18);
        _fundRepayer(50_000e18);
        _collectInterest(ATOM, 50_000e18);

        assertEq(rd.epochRevenueAccumulation(bytes32("CDT")), 0, "nothing may key under the CDT denom");
        assertEq(rd.perAssetRevenueAttribution(bytes32("CDT")), 0, "no CDT-key attribution");

        // And distributing that key is simply empty — there is no auto-pull
        // to conjure a balance for it any more.
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
        vm.prank(KEEPER);
        vm.expectRevert(RevenueDistributor.ZeroAmount.selector);
        rd.distribute(bytes32("CDT"));
    }

    // ---------------------------------------------------------------
    // Ledger hygiene: settling more than was booked saturates instead of
    // underflowing (a repay can race a bad-debt writeoff).
    // ---------------------------------------------------------------

    function test_SettleRevenue_CannotUnderflowLedger() public {
        _accrue(10_000e18);
        vm.prank(address(cdp));
        uint256 settled = debt.settleRevenue(50_000e18);
        assertEq(settled, 10_000e18, "settled clamps to what was booked");

        (, uint256 pendingAfter,,,,,) = debt.basket();
        assertEq(pendingAfter, 0, "ledger floors at zero");
    }

    // ---------------------------------------------------------------
    // Per-asset isolation: revenue for one collateral must not leak into
    // another's accounting.
    // ---------------------------------------------------------------

    function test_PerAssetRevenue_DoesNotCrossContaminate() public {
        _accrue(150e18);
        _fundRepayer(150e18);
        _collectInterest(ATOM, 100e18);
        _collectInterest(bytes32("eth"), 50e18);

        assertEq(rd.epochRevenueAccumulation(ATOM), 100e18, "atom keeps its own slice");
        assertEq(rd.epochRevenueAccumulation(bytes32("eth")), 50e18, "eth keeps its own slice");

        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
        vm.prank(KEEPER);
        rd.distribute(bytes32("eth"));

        assertEq(rd.epochRevenueAccumulation(ATOM), 100e18, "atom untouched by an eth distribute");
    }
}
