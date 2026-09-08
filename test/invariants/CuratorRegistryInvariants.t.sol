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

    function settlePayment(uint256 seed, uint256 amount) external {
        address v = _vault(seed);
        // Only listed vaults can settle; unlisted callers revert (no-op here).
        if (!reg.isListed(v)) return;
        uint256 bal = cdt.balanceOf(address(this));
        if (bal == 0) return;
        amount = bound(amount, 1, bal < 100_000e18 ? bal : 100_000e18);
        // Fund the vault from the handler stash and approve so the registry can
        // PULL the CDT (the new atomic settlePayment shape).
        cdt.transfer(v, amount);
        vm.prank(v);
        cdt.approve(address(reg), amount);
        vm.prank(v);
        try reg.settlePayment(amount) {} catch {}
    }

    function declareRate(uint256 seed, uint256 rateWad) external {
        address v = _vault(seed);
        rateWad = bound(rateWad, 0, 1e18);
        vm.prank(v);
        try reg.declareRate(v, rateWad) {} catch {}
    }

    function setAum(uint256 seed, uint256 aum) external {
        address v = _vault(seed);
        aum = bound(aum, 0, 1_000_000_000e18);
        vm.prank(v);
        try reg.setAum(aum) {} catch {}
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
