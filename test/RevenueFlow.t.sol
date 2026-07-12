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
/// @notice End-to-end regression + class detector for the interest-revenue
///         path (RDP-15 escalation, fixed 2026-07-12): interest accrued in
///         `Debt.basket.pending_revenue` must be realizable into the
///         RevenueDistributor's distribution accounting. Pre-fix, ALL
///         interest revenue was orphaned: `Debt.takeRevenue()` had zero
///         callers (and the wrong auth vs Rust), and even a successful mint
///         would have stranded CDT invisible to `distribute()` because
///         nothing bumped `epochRevenueAccumulation`.
///
///         Shape (protocol-owner ruling 2026-07-12): there is NO standalone
///         pull entrypoint (the Rust execute existed for a governing DAO
///         that no longer exists) — `distribute(bytes32("CDT"))` auto-pulls
///         at STEP D-0, mirroring the Rust distribution flow's internal
///         take_revenue_from_basket call.
///
///         Rust parity anchors:
///           - revenue-distributor/src/contract.rs:1000-1014 (distribution
///             flow pulls internally), :931-974 (take_revenue_from_basket)
///           - cdp/src/contract.rs:411-457 (take_revenue, auth = revenue
///             distributor)
contract RevenueFlowTest is Test {
    Debt internal debt;
    RevenueDistributor internal rd;
    MembraneToken internal cdt;
    CdpDebtSourceStub internal cdp;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant KEEPER = address(0x6EE9);
    address internal constant BOB = address(0x2222);

    bytes32 internal constant CDT_KEY = bytes32("CDT");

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
            circuit_breaker: false
        });
        debt = new Debt(OWNER, GOV, address(cdp), IERC20(address(cdt)), initial, 1e17);
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(debt));
        vm.prank(OWNER);
        debt.initialize(address(0), address(rd));

        cdp.setDebtContract(address(debt));
    }

    function _accrueOneYear() internal returns (uint256 pending) {
        vm.prank(address(cdp));
        debt.accrueInterest(31_536_000);
        (, pending,,,,) = debt.basket();
    }

    // ---------------------------------------------------------------
    // Instance regression (N1 artifact 1): accrued interest reaches the
    // distributor's DISTRIBUTION ACCOUNTING — and distributes — through a
    // single permissionless `distribute(CDT)` call, no other trigger.
    // ---------------------------------------------------------------

    function test_Regression_InterestRevenueAutoPullsAndDistributes() public {
        uint256 pending = _accrueOneYear();
        assertEq(pending, 50_000e18, "accrual sanity: 5% of 1M principal");

        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);

        // Single permissionless call: STEP D-0 pulls, then distributes.
        vm.prank(KEEPER);
        uint256 distributed = rd.distribute(CDT_KEY);

        assertGt(distributed, 0, "pulled revenue flows through distribute()");
        // CDT was minted to the RevDist by Debt.takeRevenue; with the
        // disco/transmuter sinks unset the portions remain here, so the
        // full drained amount must be present.
        assertEq(cdt.balanceOf(address(rd)), 50_000e18, "drained CDT minted to RevDist");
        // THE pre-fix gap: revenue arriving without these accumulators is
        // stranded, invisible to distribution accounting.
        assertEq(rd.perAssetRevenueAttribution(CDT_KEY), 50_000e18, "attribution credited");
        assertEq(rd.epochRevenueAccumulation(CDT_KEY), 0, "epoch accumulator consumed by distribute");
        // Reserve carve (4%) accrues out of the pulled amount.
        assertEq(rd.reserveAccumulation(), (50_000e18 * 4e16) / 1e18, "reserve carve");

        (, uint256 pendingAfter,,,,) = debt.basket();
        assertEq(pendingAfter, 0, "Debt ledger zeroed");
    }

    // ---------------------------------------------------------------
    // Fresh-system probe contract (mirrors the DeployFullSystem sim):
    // distribute(CDT) with nothing pending must revert with EXACTLY
    // ZeroAmount — that selector is only reachable AFTER a successful
    // zero-drain pull through the full RevDist → CDP → Debt chain.
    // ---------------------------------------------------------------

    function test_FreshSystem_DistributeProbeRevertsZeroAmount() public {
        vm.prank(KEEPER);
        vm.expectRevert(RevenueDistributor.ZeroAmount.selector);
        rd.distribute(CDT_KEY);

        // The zero-drain pull must not touch accounting.
        assertEq(cdt.balanceOf(address(rd)), 0);
        assertEq(rd.epochRevenueAccumulation(CDT_KEY), 0);
    }

    // ---------------------------------------------------------------
    // Auth parity with Rust: Debt.takeRevenue is callable ONLY by the
    // RevenueDistributor — not the CDP (the pre-fix gate), not a rando.
    // ---------------------------------------------------------------

    function test_TakeRevenue_DirectCallsRejected() public {
        _accrueOneYear();

        vm.prank(BOB);
        vm.expectRevert(Debt.NotRevenueDistributor.selector);
        debt.takeRevenue();

        vm.prank(address(cdp));
        vm.expectRevert(Debt.NotRevenueDistributor.selector);
        debt.takeRevenue();

        // The distribution auto-pull still works after rejected attempts.
        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
        vm.prank(KEEPER);
        assertGt(rd.distribute(CDT_KEY), 0);
        assertEq(rd.perAssetRevenueAttribution(CDT_KEY), 50_000e18);
    }

    // ---------------------------------------------------------------
    // Non-CDT assets must NOT trigger the basket pull (no cross-key
    // contamination of the CDT attribution).
    // ---------------------------------------------------------------

    function test_NonCdtAsset_DoesNotPullBasket() public {
        _accrueOneYear();

        // Seed unrelated revenue under another key via the allowlisted path.
        vm.prank(OWNER);
        rd.setRevenueSource(address(this), true);
        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, OWNER);
        vm.prank(OWNER);
        cdt.mint(address(rd), 100e18);
        rd.recordRevenue(bytes32("eth"), 100e18);

        vm.warp(block.timestamp + MembraneConstants.REVENUE_DISPERSAL_WINDOW_S + 1);
        vm.prank(KEEPER);
        rd.distribute(bytes32("eth"));

        // Basket revenue untouched: still pending on Debt, nothing recorded
        // under the CDT key.
        (, uint256 pendingAfter,,,,) = debt.basket();
        assertEq(pendingAfter, 50_000e18, "basket pending untouched by non-CDT distribute");
        assertEq(rd.perAssetRevenueAttribution(CDT_KEY), 0);
    }
}
