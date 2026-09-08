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
///         correct authority (the vault for its own writes; the ALLOCATOR organ
///         for the AUM ledger; the engine for slash) and try/catches so a guard
///         revert (not-listed, gate, delay) is a no-op rather than a handler
///         failure.
contract CuratorRegistryHandler is Test {
    CuratorRegistry internal immutable reg;
    MembraneToken internal immutable cdt;
    address internal immutable engine;
    /// @notice The `CuratorAllocator` organ — the ONLY address the registry
    ///         accepts on `creditAum`/`debitAum` (T3/R15). Stubbed as an EOA:
    ///         the registry's write policy is `msg.sender == curatorAllocator`
    ///         and nothing more, so an EOA exercises all of it while keeping the
    ///         fuzzed state space to the registry's own storage.
    address internal immutable allocator;

    address[3] public vaults;

    constructor(
        CuratorRegistry reg_,
        MembraneToken cdt_,
        address engine_,
        address allocator_,
        address[3] memory vaults_
    ) {
        reg = reg_;
        cdt = cdt_;
        engine = engine_;
        allocator = allocator_;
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

    // ------------------------------------------------------------------
    // Tracked-AUM flows (T3/R15). The predecessor `setAum(seed, aum)` fuzzed a
    // LEVEL; there is no level-setter any more, by design. The predecessor to
    // THAT — a vault-pranked `creditAum(amount)` — is gone too: the ledger is
    // organ-written, so the authority here is the allocator and the vault is
    // named in the argument.
    //
    // The `peakAum`/`peakDay` ghost state that used to live here was DELETED
    // with the 30-day AUM high-water it shadowed. There is no window floor left
    // to check a peak against, and a ghost that outlived its invariant is worse
    // than no ghost: it silently keeps passing.
    // ------------------------------------------------------------------

    function creditAum(uint256 seed, uint256 amount) external {
        address v = _vault(seed);
        amount = bound(amount, 0, 1_000_000_000e18);
        vm.prank(allocator);
        try reg.creditAum(v, amount) {} catch {}
    }

    function debitAum(uint256 seed, uint256 amount) external {
        address v = _vault(seed);
        amount = bound(amount, 0, 1_000_000_000e18);
        vm.prank(allocator);
        try reg.debitAum(v, amount) {} catch {}
    }

    // ------------------------------------------------------------------
    // ORGAN-EXCLUSIVITY probe (T3/R15). This is the entrypoint the
    // `invariant_only_allocator_can_move_tracked_aum` detector is built on: it
    // hammers the ledger from addresses that are NOT the allocator — including
    // the vault itself, the curator's classic self-report caller, and the owner
    // — and records whether any of them ever landed.
    //
    // GHOST STATE. `unauthorizedLedgerWrites` counts a probe as a WRITE if the
    // call did not revert OR if `trackedAum` moved across it. Both signals are
    // kept because they fail differently: a future `creditAum` that swallows a
    // bad caller and returns quietly trips the first, and one that reverts
    // AFTER a partial write (or writes through some other path the probe
    // happens to touch) trips the second. `unauthorizedAttempts` exists so a
    // reviewer can confirm the probe actually ran rather than reading a zero
    // that means "never fired".
    // ------------------------------------------------------------------

    uint256 public unauthorizedLedgerWrites;
    uint256 public unauthorizedAttempts;

    /// @dev A caller that is deliberately NOT the allocator. The vault itself is
    ///      the first candidate on purpose — it is the exact caller the old
    ///      design authorized, so it is the regression that matters most.
    function _nonAllocator(uint256 seed, address vault_) internal view returns (address who) {
        uint256 pick = seed % 4;
        if (pick == 0) who = vault_;
        else if (pick == 1) who = address(this);
        else if (pick == 2) who = reg.owner();
        else who = address(uint160(uint256(keccak256(abi.encode(seed)))));
        // Never accidentally fuzz INTO the authorized organ — that would make a
        // legitimate success look like a violation.
        if (who == allocator || who == address(0)) who = vault_;
    }

    function creditAumUnauthorized(uint256 seed, uint256 callerSeed, uint256 amount) external {
        address v = _vault(seed);
        address who = _nonAllocator(callerSeed, v);
        amount = bound(amount, 1, 1_000_000_000e18);

        uint256 before = reg.trackedAum(v);
        unauthorizedAttempts++;
        vm.prank(who);
        try reg.creditAum(v, amount) {
            unauthorizedLedgerWrites++;
        } catch {}
        if (reg.trackedAum(v) != before) unauthorizedLedgerWrites++;
    }

    function debitAumUnauthorized(uint256 seed, uint256 callerSeed, uint256 amount) external {
        address v = _vault(seed);
        address who = _nonAllocator(callerSeed, v);
        amount = bound(amount, 1, 1_000_000_000e18);

        uint256 before = reg.trackedAum(v);
        unauthorizedAttempts++;
        vm.prank(who);
        try reg.debitAum(v, amount) {
            unauthorizedLedgerWrites++;
        } catch {}
        if (reg.trackedAum(v) != before) unauthorizedLedgerWrites++;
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

    /// @dev The `CuratorAllocator` organ (EOA stub — see the handler note).
    address internal constant ALLOCATOR = address(0xA110C);

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        reg = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        factory = new MockFactory();
        revdist = new MockRevDist();

        factory.setVault(V1, true);
        factory.setVault(V2, true);
        factory.setVault(V3, true);

        vm.prank(OWNER);
        reg.initialize(address(revdist), address(factory), ENGINE, ALLOCATOR);

        address[3] memory vs = [V1, V2, V3];
        handler = new CuratorRegistryHandler(reg, cdt, ENGINE, ALLOCATOR, vs);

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

    /// @notice bucketOf(v) == declaredRate(v) / BUCKET_WIDTH_WAD — the bucket
    ///         index is exactly the floor-quantized declared APR (HP-25). A
    ///         mutation to the divisor or the quantization breaks this.
    function invariant_bucket_matches_rate() public view {
        address[3] memory vs = _vaults();
        uint256 width = reg.BUCKET_WIDTH_WAD();
        uint256 maxIndex = reg.MAX_BUCKET_INDEX();
        for (uint256 i = 0; i < 3; i++) {
            uint256 raw = reg.declaredRate(vs[i]) / width;
            assertEq(reg.bucketOf(vs[i]), raw > maxIndex ? maxIndex : raw);
        }
    }

    /// @notice Every settled bucket is strictly ordered by the exact
    ///         `(declaredRate,address)` key, including the clamped top bucket.
    function invariant_bucket_members_are_exactly_sorted() public view {
        uint256 hi = reg.highestSeenBucket();
        for (uint256 b = reg.lowestNonEmptyBucket(); b <= hi; b++) {
            (address[] memory members,) = reg.bucketMembers(b);
            for (uint256 i = 1; i < members.length; i++) {
                address a = members[i - 1];
                address z = members[i];
                uint256 ar = reg.declaredRate(a);
                uint256 zr = reg.declaredRate(z);
                assertTrue(ar < zr || (ar == zr && a < z));
            }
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
    // restored zero-denominator clamp, or — the one the organ rework adds — a
    // second writer who can author the number without moving the capital.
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

    /// @notice ORGAN EXCLUSIVITY: nothing but the wired `curatorAllocator` can
    ///         move tracked AUM. This replaces the deleted
    ///         `invariant_denominator_floored_by_live_window_peak`, and it
    ///         guards the same class from the other end.
    ///
    ///         The high-water floor existed because the ledger's writer could
    ///         not be trusted: a vault reporting its own flows could withdraw
    ///         its way to a ~0 denominator, so the denominator was floored
    ///         behind its back. With the writer replaced by an organ that must
    ///         actually move ERC-20 to write, the correct defense is no longer
    ///         "distrust the number" but "constrain who may author it" — so the
    ///         thing to hold invariant is the AUTHORSHIP, not a floor.
    ///
    ///         Falsified by any future change that re-admits a second writer:
    ///         a restored vault self-report, an owner override, a
    ///         `msg.sender`-keyed convenience path, or an auth check that
    ///         degrades to a no-op when `curatorAllocator` is unset.
    function invariant_only_allocator_can_move_tracked_aum() public view {
        assertEq(
            handler.unauthorizedLedgerWrites(),
            0,
            "R15 class: a non-allocator caller reached the tracked-AUM ledger"
        );
    }

    /// @notice Compatibility reads can never reintroduce the deleted trailing
    ///         payment rate: `realizedRate` aliases the canonical declaration
    ///         exactly, regardless of tracked AUM or payment history.
    function invariant_realized_rate_aliases_declared_rate() public view {
        address[3] memory vs = _vaults();
        for (uint256 i = 0; i < 3; i++) {
            assertEq(reg.realizedRate(vs[i]), reg.declaredRate(vs[i]));
        }
    }

    /// @notice Divmod carry is canonical after every rate/AUM checkpoint.
    ///         A remainder outside the denominator would double-count whole
    ///         allowance units on the next segment.
    function invariant_apr_allowance_remainder_is_canonical() public view {
        address[3] memory vs = _vaults();
        uint256 denominator = 1e18 * 365 days;
        for (uint256 i = 0; i < 3; i++) {
            assertLt(reg.aprAllowanceRemainder(vs[i]), denominator);
            assertGe(reg.aprAllowance(vs[i]), reg.accruedAprAllowance(vs[i]));
            if (reg.accruedAprAllowance(vs[i]) == type(uint256).max) {
                assertEq(reg.aprAllowanceRemainder(vs[i]), 0);
            }
        }
    }

    // ----------------------------------------------------------------
    // Direct predicate branch tests (Foundry invariant runs don't register
    // source coverage; these do).
    // ----------------------------------------------------------------

    /// @dev Proves the organ-exclusivity PROBE actually fires, so
    ///      `invariant_only_allocator_can_move_tracked_aum` reading zero means
    ///      "every unauthorized attempt was rejected", not "the entrypoint was
    ///      never reached". Drives all four `_nonAllocator` branches — vault,
    ///      handler, owner, and a hashed stranger — against a listed vault with
    ///      a real balance, so a rejection cannot be confused with a no-op on
    ///      an empty ledger.
    function test_probe_unauthorized_aum_writes_are_all_rejected() public {
        handler.list(0); // list V1
        vm.prank(ALLOCATOR);
        reg.creditAum(V1, 1_000e18);
        assertEq(reg.trackedAum(V1), 1_000e18, "seeded via the organ");

        for (uint256 callerSeed = 0; callerSeed < 4; callerSeed++) {
            handler.creditAumUnauthorized(0, callerSeed, 500e18);
            handler.debitAumUnauthorized(0, callerSeed, 500e18);
        }

        assertEq(handler.unauthorizedAttempts(), 8, "probe did not fire on every branch");
        assertEq(handler.unauthorizedLedgerWrites(), 0, "a non-allocator caller reached the ledger");
        assertEq(reg.trackedAum(V1), 1_000e18, "ledger unchanged by 8 unauthorized attempts");
    }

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
