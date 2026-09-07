// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratorRegistry, IFactoryView, IRevDistRevenueRouter} from "../../contracts/CuratorRegistry.sol";
import {CuratorRegistryInvariants as Inv} from
    "../../contracts/invariants/CuratorRegistryInvariants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

// =====================================================================
// Mocks (mirror test/CuratorRegistry.t.sol)
// =====================================================================

/// @notice Stand-in DeploymentVaultFactory recognition getter.
contract MockFactory is IFactoryView {
    mapping(address => bool) public recognized;

    function setVault(address v, bool ok) external {
        recognized[v] = ok;
    }

    function isFactoryVault(address v) external view returns (bool) {
        return recognized[v];
    }
}

/// @notice Stand-in RevenueDistributor slash sink.
contract MockRevDist is IRevDistRevenueRouter {
    uint256 public totalRecorded;

    function recordRevenue(bytes32, uint256 amount) external {
        totalRecorded += amount;
    }
}

/// @title CuratorRegistryHandler
/// @notice Foundry handler exercising the CuratorRegistry money + ranking paths
///         with bounded fuzzing. Vaults are a fixed 3-address set (all
///         factory-recognized) so the state space stays bounded and the
///         invariants can iterate a known membership. Each action pranks the
///         correct authority (the vault for its own writes; the engine for
///         slash) and try/catches so a guard revert (not-listed, gate, delay)
///         is a no-op rather than a handler failure.
contract CuratorRegistryHandler is Test {
    CuratorRegistry internal immutable reg;
    MembraneToken internal immutable cdt;
    address internal immutable engine;

    address[3] public vaults;

    constructor(CuratorRegistry reg_, MembraneToken cdt_, address engine_, address[3] memory vaults_) {
        reg = reg_;
        cdt = cdt_;
        engine = engine_;
        vaults = vaults_;
    }

    function _vault(uint256 seed) internal view returns (address) {
        return vaults[seed % 3];
    }

    function list(uint256 seed) external {
        try reg.list(_vault(seed)) {} catch {}
    }

    function postBond(uint256 seed, uint256 amount) external {
        amount = bound(amount, 1, 1_000_000e18);
        // The handler holds CDT and has approved the registry (setUp).
        try reg.postBond(_vault(seed), amount) {} catch {}
    }

    function beginUnbond(uint256 seed, uint256 newCap) external {
        address v = _vault(seed);
        newCap = bound(newCap, 0, 500_000e18);
        vm.prank(v);
        try reg.beginUnbond(v, newCap) {} catch {}
    }

    function completeUnbond(uint256 seed) external {
        address v = _vault(seed);
        vm.prank(v);
        try reg.completeUnbond(v) {} catch {}
    }

    function recordPayment(uint256 seed, uint256 amount) external {
        address v = _vault(seed);
        amount = bound(amount, 1, 100_000e18);
        vm.prank(v);
        try reg.recordPayment(v, amount) {} catch {}
    }

    function declareRate(uint256 seed, uint256 rateWad) external {
        address v = _vault(seed);
        rateWad = bound(rateWad, 0, 1e18);
        vm.prank(v);
        try reg.declareRate(v, rateWad) {} catch {}
    }

    // ------------------------------------------------------------------
    // Tracked-AUM flows (T3/R15). The predecessor `setAum(seed, aum)` fuzzed a
    // LEVEL; there is no level-setter any more, by design.
    //
    // GHOST STATE. `peakAum`/`peakDay` record the highest tracked AUM ever
    // observed for a vault and the day it was observed. That is the ground
    // truth the class detector checks the denominator against: while the peak
    // is still inside the AUM window, NO sequence of credits, debits, slashes,
    // payments or warps may drive `rateDenominator` below it. This is what
    // makes the detector catch the CLASS ("a rate denominator can be driven
    // below tracked inflows") rather than the R15 instance.
    // ------------------------------------------------------------------

    mapping(address => uint256) public peakAum;
    mapping(address => uint256) public peakDay;

    function _recordPeak(address v) internal {
        uint256 aum = reg.trackedAum(v);
        if (aum >= peakAum[v]) {
            peakAum[v] = aum;
            peakDay[v] = block.timestamp / reg.SLOT_DURATION_S();
        }
    }

    function creditAum(uint256 seed, uint256 amount) external {
        address v = _vault(seed);
        amount = bound(amount, 0, 1_000_000_000e18);
        vm.prank(v);
        try reg.creditAum(amount) {} catch {}
        _recordPeak(v);
    }

    function debitAum(uint256 seed, uint256 amount) external {
        address v = _vault(seed);
        amount = bound(amount, 0, 1_000_000_000e18);
        vm.prank(v);
        try reg.debitAum(amount) {} catch {}
        _recordPeak(v);
    }

    function slash(uint256 seed, uint256 failedAmount) external {
        address v = _vault(seed);
        failedAmount = bound(failedAmount, 0, 1_000_000e18);
        vm.prank(engine);
        try reg.slash(v, failedAmount) {} catch {}
    }

    function warp(uint256 jumpSeconds) external {
        jumpSeconds = bound(jumpSeconds, 1, 30 days);
        vm.warp(block.timestamp + jumpSeconds);
    }
}

/// @title CuratorRegistryInvariantsTest
/// @notice Invariant suite for the curator registry (PORT-ONLY, HP-7/8/25/37c):
///         bond conservation, ramp/curve/cap bounds, and bucket-index
///         consistency with the realized rate. Mirrors the house pattern in
///         test/invariants/DebtInvariants.t.sol.
contract CuratorRegistryInvariantsTest is Test {
    CuratorRegistry internal reg;
    MembraneToken internal cdt;
    MockFactory internal factory;
    MockRevDist internal revdist;
    CuratorRegistryHandler internal handler;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ENGINE = address(0xE491E);

    address internal constant V1 = address(0xA011);
    address internal constant V2 = address(0xA022);
    address internal constant V3 = address(0xA033);

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        reg = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        factory = new MockFactory();
        revdist = new MockRevDist();

        factory.setVault(V1, true);
        factory.setVault(V2, true);
        factory.setVault(V3, true);

        vm.prank(OWNER);
        reg.initialize(address(revdist), address(factory), ENGINE);

        address[3] memory vs = [V1, V2, V3];
        handler = new CuratorRegistryHandler(reg, cdt, ENGINE, vs);

        // Fund the handler with CDT and approve the registry so postBond can
        // pull real custody (the bond-conservation invariant is only meaningful
        // once actual CDT is escrowed).
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(address(handler), 100_000_000e18);
        vm.stopPrank();
        vm.prank(address(handler));
        cdt.approve(address(reg), type(uint256).max);

        targetContract(address(handler));
    }

    function _vaults() internal view returns (address[3] memory vs) {
        vs = [V1, V2, V3];
    }

    // ----------------------------------------------------------------
    // Invariants
    // ----------------------------------------------------------------

    /// @notice Bond conservation: the CDT the registry physically holds always
    ///         covers the sum of live bonds (donations may push strictly above).
    function invariant_bond_conservation() public view {
        assertTrue(Inv.inv_bond_conservation(cdt.balanceOf(address(reg)), reg.totalBonded()));
    }

    /// @notice Two-role access control stays distinct.
    function invariant_owner_governance_distinct() public view {
        assertTrue(Inv.inv_owner_governance_distinct(reg.owner(), reg.governance()));
    }

    /// @notice rampOf ∈ [0, 1e18] for every vault.
    function invariant_ramp_bounded() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            assertTrue(Inv.inv_ramp_bounded(reg.rampOf(vs[i])));
        }
    }

    /// @notice bondCurveWad(ramp) ∈ [FLOOR, START] for every vault.
    function invariant_bond_curve_bounded() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            uint256 curve = reg.bondCurveWad(reg.rampOf(vs[i]));
            assertTrue(
                Inv.inv_bond_curve_bounded(curve, reg.BOND_CURVE_FLOOR_WAD(), reg.BOND_CURVE_START_WAD())
            );
        }
    }

    /// @notice aumCap >= BASE_CAP for every LISTED vault (unlisted returns 0).
    function invariant_cap_monotone_for_listed() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            if (reg.isListed(vs[i])) {
                assertTrue(Inv.inv_cap_monotone(reg.aumCap(vs[i]), reg.BASE_CAP()));
            }
        }
    }

    /// @notice bucketOf(v) == realizedRate(v) / BUCKET_WIDTH_WAD — the bucket
    ///         index is exactly the floor-quantized realized rate (HP-25). A
    ///         mutation to the divisor or the quantization breaks this.
    function invariant_bucket_matches_rate() public view {
        address[3] memory vs = _vaults();
        uint256 width = reg.BUCKET_WIDTH_WAD();
        uint256 maxIndex = reg.MAX_BUCKET_INDEX();
        for (uint256 i = 0; i < 3; i++) {
            uint256 raw = reg.realizedRate(vs[i]) / width;
            assertEq(reg.bucketOf(vs[i]), raw > maxIndex ? maxIndex : raw);
        }
    }

    /// @notice Settled bucket membership matches the recorded bucketIndexOf for
    ///         vaults currently in a bucket set (set/index cross-consistency).
    function invariant_bucket_membership_consistent() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            address v = vs[i];
            if (!reg.inBucketSet(v)) continue;
            uint256 idx = reg.bucketIndexOf(v);
            (address[] memory members,) = reg.bucketMembers(idx);
            bool found;
            for (uint256 j = 0; j < members.length; j++) {
                if (members[j] == v) {
                    found = true;
                    break;
                }
            }
            assertTrue(found);
        }
    }

    /// @notice The bucket-walk upper bound never escapes the clamp (Bug08):
    ///         `_maxSeenBucket` growing past `MAX_BUCKET_INDEX` means some
    ///         path let a raw rate-derived index into `_bucketAdd`, which
    ///         re-opens the unbounded-walk DoS. Class detector for
    ///         "attacker-inflatable index bounds a storage walk".
    function invariant_bucket_walk_bounded() public view {
        assertLe(reg.highestSeenBucket(), reg.MAX_BUCKET_INDEX());
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            assertLe(reg.bucketOf(vs[i]), reg.MAX_BUCKET_INDEX());
        }
    }

    // ----------------------------------------------------------------
    // R15 CLASS DETECTOR (bug-to-hardening artifact 2 of 3; the instance
    // regression is test/regression/R15TrackedAum.t.sol).
    //
    // THE CLASS: "a rate denominator can be driven below the capital the
    // protocol actually observed entering." R15 was one instance of it — a
    // self-reported `setAum(totalAssets())` following a curator-chosen venue
    // mark toward zero. The four invariants below fail for ANY member of the
    // class, whatever the route: a new level-setter, an unguarded debit, a
    // high-water that ages out early, a restored zero-denominator clamp.
    //
    // They run under plain `forge test` — Foundry picks up `invariant_*` on
    // this contract, and `targetContract(handler)` is already wired in setUp.
    // ----------------------------------------------------------------

    /// @notice THE requirement, stated directly: the rate denominator is never
    ///         below net tracked inflow. `trackedInflow - trackedOutflow` is
    ///         computed from the two independent monotone legs rather than read
    ///         from `trackedAum`, so a bug that desynchronizes the ledger from
    ///         its own flow history is caught here too.
    function invariant_rate_denominator_never_below_net_tracked_inflow() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            uint256 net = reg.trackedInflow(vs[i]) - reg.trackedOutflow(vs[i]);
            assertGe(
                reg.rateDenominator(vs[i]),
                net,
                "R15 class: denominator driven below net observed inflow"
            );
        }
    }

    /// @notice Ledger conservation: outflow can never exceed inflow, and the
    ///         two legs must reconcile to the live balance exactly. A clamped
    ///         debit must record only the amount it APPLIED, never the amount
    ///         requested — otherwise the identity drifts and the invariant
    ///         above starts checking against a number that means nothing.
    function invariant_tracked_ledger_conserved() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            uint256 inflow = reg.trackedInflow(vs[i]);
            uint256 outflow = reg.trackedOutflow(vs[i]);
            assertGe(inflow, outflow, "R15 class: outflow exceeded inflow");
            assertEq(inflow - outflow, reg.trackedAum(vs[i]), "R15 class: ledger legs do not reconcile");
        }
    }

    /// @notice The window floor holds. While a peak is still inside the AUM
    ///         window, no sequence of operations may drop the denominator below
    ///         it — this is what stops "pay once, withdraw everything, divide a
    ///         full window of payments by ~0."
    function invariant_denominator_floored_by_live_window_peak() public view {
        address[3] memory vs = _vaults();
        uint256 today = block.timestamp / reg.SLOT_DURATION_S();
        for (uint256 i = 0; i < 3; i++) {
            uint256 peak = handler.peakAum(vs[i]);
            if (peak == 0) continue;
            // Live iff the peak's slot has not yet aged out of the ring.
            if (today >= handler.peakDay(vs[i]) + reg.AUM_SLOTS()) continue;
            assertGe(
                reg.rateDenominator(vs[i]),
                peak,
                "R15 class: window high-water aged out early / did not floor the denominator"
            );
        }
    }

    /// @notice The zero rule points the RIGHT way. A vault with no observed
    ///         capital must yield NO rate, hence bucket 0, hence redeemed
    ///         FIRST. The pre-fix code clamped `denom = 1` here, which handed
    ///         exactly that vault the TOP of the ladder for free. Any
    ///         reintroduction of a nonzero-clamp fails this.
    function invariant_untracked_capital_earns_no_rank() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            if (reg.rateDenominator(vs[i]) != 0) continue;
            assertEq(reg.realizedRate(vs[i]), 0, "R15 class: rate manufactured from a zero denominator");
            assertEq(reg.bucketOf(vs[i]), 0, "R15 class: untracked vault ranked above bucket 0");
        }
    }

    // ----------------------------------------------------------------
    // Direct predicate branch tests (Foundry invariant runs don't register
    // source coverage; these do).
    // ----------------------------------------------------------------

    function test_predicate_bond_conservation_branches() public pure {
        assertTrue(Inv.inv_bond_conservation(100, 100));
        assertTrue(Inv.inv_bond_conservation(150, 100));
        assertFalse(Inv.inv_bond_conservation(90, 100));
    }

    function test_predicate_ramp_bounded_branches() public pure {
        assertTrue(Inv.inv_ramp_bounded(0));
        assertTrue(Inv.inv_ramp_bounded(1e18));
        assertFalse(Inv.inv_ramp_bounded(1e18 + 1));
    }

    function test_predicate_bond_curve_bounded_branches() public pure {
        assertTrue(Inv.inv_bond_curve_bounded(5e16, 5e16, 20e16));
        assertTrue(Inv.inv_bond_curve_bounded(20e16, 5e16, 20e16));
        assertFalse(Inv.inv_bond_curve_bounded(4e16, 5e16, 20e16));
        assertFalse(Inv.inv_bond_curve_bounded(21e16, 5e16, 20e16));
    }

    function test_predicate_cap_monotone_branches() public pure {
        assertTrue(Inv.inv_cap_monotone(100_000e18, 100_000e18));
        assertTrue(Inv.inv_cap_monotone(200_000e18, 100_000e18));
        assertFalse(Inv.inv_cap_monotone(99_999e18, 100_000e18));
    }

    function test_predicate_owner_governance_distinct_branches() public pure {
        assertTrue(Inv.inv_owner_governance_distinct(address(1), address(2)));
        assertFalse(Inv.inv_owner_governance_distinct(address(1), address(1)));
    }
}
