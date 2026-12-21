// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {CdpTest} from "./Cdp.t.sol";
import {CuratorRegistry, IFactoryView} from "../contracts/CuratorRegistry.sol";

// =====================================================================
// G8 — the Cdp borrower rate CONSUMES the CuratorRegistry avoidance rate.
//
// This wires the REAL CuratorRegistry as Cdp's IAvoidanceRateSource (exactly
// as script/DeployFullSystem.s.sol:598 does) and proves BEHAVIORALLY that:
//   (1) the adaptive rate destination is the registry's avoidanceRate(), NOT
//       ratesConfig.baseInterestRate (the pre-W3 fallback), and
//   (2) when the registry's avoidanceRate() moves (driven by real listing +
//       recordPayment on an exposed vault), the Cdp rate tracks it.
//
// Inherits CdpTest for the full real-Cdp setUp (collateral ATOM @70% LTV,
// oracle, debt basket, _depositAtom helper). The registry's factory gate is a
// stand-in, and so is the CuratorAllocator organ — both are irrelevant to
// avoidance-rate discovery. The CuratorRegistry and the Cdp are the REAL
// production contracts, which is what G8 is about.
//
// WHY THE ALLOCATOR IS AN EOA HERE (T3/R15). Tracked AUM is now written only by
// `msg.sender == curatorAllocator`, so the ledger's whole write policy is
// satisfied by any address the registry was initialized with. The REAL
// `CuratorAllocator` would additionally require `VAULTX` to be a live ERC-4626
// with a real deposit asset — it calls `asset()`, pulls the ERC-20, and
// `deposit()`s. `VAULTX` is deliberately a bare code-less address (that is what
// makes it redemption-EXPOSED and therefore a member of the discovery set), so
// standing up a real allocator here would mean standing up a real vault, a real
// asset and a real deposit path — none of which this test measures, all of
// which could fail for reasons that are not the Cdp/registry seam. The
// allocator's own routing is covered end-to-end in test/CuratorAllocator.t.sol
// and test/RedemptionEngineIntegration.t.sol.
// =====================================================================

contract Erc20Stub is ERC20 {
    constructor() ERC20("CDT", "CDT") {}
}

/// @dev Stand-in for the factory `isFactoryVault` gate so we can list plain
///      vault addresses that drive the avoidance-rate discovery set.
contract FactoryStub is IFactoryView {
    mapping(address => bool) public ok;

    function set(address v) external {
        ok[v] = true;
    }

    function isFactoryVault(address v) external view returns (bool) {
        return ok[v];
    }
}

/// @dev Faithful slash-routing sink (unused in G8 — no slash path here).
contract RevSink {
    function recordRevenue(bytes32, uint256) external {}
}

contract CdpAvoidanceRateIntegrationTest is CdpTest {
    CuratorRegistry internal registry;
    FactoryStub internal factory;
    Erc20Stub internal regCdt; // the registry's CDT (settlePayment PULLs it)

    // A bare "vault" address whose payments drive the avoidance rate. Exposed
    // by default (no code => exposed). Its tracked AUM is credited BY THE
    // ALLOCATOR, not by the vault — the vault has no write access to the
    // ledger it is ranked by (T3/R15).
    address internal constant VAULTX = address(0xF00D01);

    /// @dev The `CuratorAllocator` organ, stubbed as an EOA — see the header
    ///      note. Sole authorized writer of the tracked-AUM ledger.
    address internal constant ALLOCATOR = address(0xA110C);

    uint256 internal constant GENESIS = 1e16; // registry seed = 1%
    uint256 internal constant BASE_FALLBACK = 5e16; // Cdp baseInterestRate = 5%

    /// @dev Deploy the REAL CuratorRegistry and wire it as Cdp's avoidance-rate
    ///      source. Called at the top of each test (CdpTest.setUp — which is not
    ///      virtual — has already run and built the real Cdp).
    function _wireRegistry() internal {
        regCdt = new Erc20Stub();
        factory = new FactoryStub();
        RevSink sink = new RevSink();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(regCdt)));
        vm.prank(OWNER);
        registry.initialize(address(sink), address(factory), address(0xE491E), ALLOCATOR);

        // Wire the REAL registry as Cdp's avoidance-rate source (SET-ONCE).
        vm.prank(OWNER);
        cdp.setAvoidanceRateSource(address(registry));

        factory.set(VAULTX);
    }

    /// @dev List VAULTX (once) and record a fresh trailing payment so the
    ///      registry's avoidance rate becomes the vault's realized rate. Returns
    ///      the resulting avoidanceRate(). Warp callers >30d apart so the prior
    ///      payment ages out and `payment` is the whole trailing window.
    function _driveRegistryRate(uint256 payment) internal returns (uint256) {
        if (!registry.isListed(VAULTX)) {
            registry.list(VAULTX);
            // Discovery denominator (T3 flow ledger). Credited as the ALLOCATOR
            // organ — `vm.prank(VAULTX)` would now revert NotCuratorAllocator.
            vm.prank(ALLOCATOR);
            registry.creditAum(VAULTX, 1_000e18);
        }
        // New atomic settlement shape: deal the vault CDT, approve, settle.
        deal(address(regCdt), VAULTX, payment);
        vm.prank(VAULTX);
        regCdt.approve(address(registry), payment);
        vm.prank(VAULTX);
        registry.settlePayment(payment);
        return registry.avoidanceRate();
    }

    // ================================================================
    // G8a — the rate destination is avoidanceRate(), not the config fallback
    // ================================================================

    function test_CdpConsumesRegistryAvoidance_NotConfigFallback() public {
        _wireRegistry();
        // Sanity: the registry reports its genesis seed, distinct from the Cdp
        // config fallback, so the two sources are DISTINGUISHABLE.
        assertEq(registry.avoidanceRate(), GENESIS, "registry seeded to 1%");
        assertTrue(GENESIS != BASE_FALLBACK, "genesis distinct from fallback");

        // First borrow bootstraps the adaptive rate: with no prior rate the
        // smoother jumps straight to the clamped destination (CdpInternal
        // adaptiveSmoothRate STEP 1). destination == registry.avoidanceRate().
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);

        uint256 rate = cdp.currentAdaptiveRate();
        // EXACT reflection of the registry (genesis 1% is within [0, max], so
        // unclamped) — proving Cdp read avoidanceRate(), not baseInterestRate.
        assertEq(rate, registry.avoidanceRate(), "adaptive rate == registry avoidanceRate");
        assertEq(rate, GENESIS, "== 1% (registry), not the 5% config fallback");
        assertTrue(rate != BASE_FALLBACK, "did NOT fall back to baseInterestRate");
    }

    // ================================================================
    // G8b — the rate TRACKS the registry: it moves when avoidanceRate moves
    // ================================================================

    /// @dev Needs one transaction per top-level call (written under forge's isolation mode, Q264).
    /// forge-config: default.isolate = true
    function test_CdpRate_TracksRegistryAvoidanceUpward() public {
        _wireRegistry();
        // Bootstrap at genesis.
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        uint256 rate0 = cdp.currentAdaptiveRate();
        assertEq(rate0, GENESIS, "bootstrapped to the genesis registry rate");

        // ---- registry avoidance rate rises (real listing + recordPayment) ----
        // NB: use skip() not `vm.warp(block.timestamp + …)` — under Foundry
        // 1.5.1 the inline block.timestamp read is stale after a prior warp.
        skip(60 days); // also ages out any prior ring-buffer slot
        uint256 r2 = _driveRegistryRate(16e18);
        assertGt(r2, GENESIS, "registry avoidance rose above genesis");
        assertLt(r2, 1e18, "and stays below the Cdp max clamp (genuine mid-range)");

        // Borrow again: the destination is now r2, so the rate smooths UPWARD.
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1e18);
        uint256 rate1 = cdp.currentAdaptiveRate();
        assertGt(rate1, rate0, "rate moved UP when registry avoidanceRate rose");
        assertLe(rate1, r2, "rate never overshoots the registry destination");

        // ---- registry avoidance rate rises AGAIN ----
        skip(60 days);
        uint256 r3 = _driveRegistryRate(40e18);
        assertGt(r3, r2, "registry avoidance rose further");
        assertLt(r3, 1e18, "still mid-range");

        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1e18);
        uint256 rate2 = cdp.currentAdaptiveRate();
        assertGt(rate2, rate1, "rate tracked the SECOND registry increase upward");
        assertLe(rate2, r3, "still bounded by the registry destination");
    }

    // ================================================================
    // G8c — the rate CONVERGES to the registry rate over repeated accrual
    // ================================================================

    function test_CdpRate_ConvergesToRegistryAvoidance() public {
        _wireRegistry();
        uint256 pid = _depositAtom(ALICE, 5_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18); // bootstrap at genesis

        // Pin the registry avoidance rate to a stable mid-range target. It holds
        // last across the loop (avoidanceRate() never recomputes on read), so
        // the Cdp smoother has a fixed destination to converge to.
        skip(60 days);
        uint256 target = _driveRegistryRate(16e18); // ~19.5%
        assertEq(registry.avoidanceRate(), target);

        // Repeated time-advanced borrows let the exponential smoother converge.
        // (skip(), not `vm.warp(block.timestamp + …)` — see note in G8b.)
        for (uint256 i = 0; i < 16; i++) {
            skip(120 days);
            vm.prank(ALICE);
            cdp.increaseDebt(pid, ATOM, 1e18);
        }

        uint256 rate = cdp.currentAdaptiveRate();
        // Converged to within 1% of the registry's avoidance rate.
        assertApproxEqRel(rate, target, 1e16, "Cdp rate converged to registry avoidanceRate");
        // And the registry destination stayed put (held-last) through the loop.
        assertEq(registry.avoidanceRate(), target, "registry avoidance held-last across the loop");
    }

    // ================================================================
    // Q58-B — launch anchor on the REAL registry (owner 2026-11-09:
    // "Launch risk is obviously a no go"). Before discovery the registry
    // reports the genesis seed with `avoidanceRateDiscovered() == false`, so
    // the Cdp must NOT latch its anchor on the seed: the first DISCOVERED
    // rate must still be able to anchor. (The flag flip on a real publication
    // is pinned in CuratorPhiIntegration
    // `test_Q58_RealStackPublicationMarksAvoidanceDiscovered`; the Cdp-side
    // jump on discovery in Cdp.t.sol `test_Q58_*Anchor*`.)
    // NOTE: `_driveRegistryRate` no longer moves the registry rate on this
    // branch (settlePayment is not a discovery path since carry-ledger
    // realization); `test_CdpRate_TracksRegistryAvoidanceUpward` already
    // fails for that reason on the unmodified base ef15d94.
    // ================================================================

    function test_Q58_RealRegistry_SeedDoesNotLatchAnchor() public {
        _wireRegistry();
        assertFalse(registry.avoidanceRateDiscovered(), "genesis seed is not a discovered rate");

        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 10e18);
        assertEq(cdp.currentAdaptiveRate(), GENESIS, "pre-discovery: genesis seed");
        assertFalse(cdp.adaptiveRateAnchored(), "seed must not consume the launch anchor");

        skip(30 days);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 1e18);
        assertFalse(cdp.adaptiveRateAnchored(), "still unanchored while undiscovered");
    }

    // ================================================================
    // Q85 / R58 — the floating index reads the REAL registry
    // (owner 2026-11-13: "All debt is supposed to float except fixed rates").
    // `test/Q85Support.sol::Q85RateSource` stands in for the registry in the
    // Q85 suites; this test drives the same seam against the real contract,
    // so that double is never the only implementer on the path (validation
    // §7.2). It also pins the low-level `staticcall` read
    // (`Cdp._readAvoidanceSource`) against the registry's real ABI.
    // ================================================================

    function test_Q85_RealRegistry_ExistingDebtAccruesAtRegistryRate() public {
        _wireRegistry();
        uint256 pid = _depositAtom(ALICE, 1_000e18);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, ATOM, 100e18);
        assertEq(cdp.currentAdaptiveRate(), GENESIS, "draw read the real registry (1%), not the 5% fallback");

        // A year with NO draw. Before Q85 only a draw read the source; now the
        // accrual itself refreshes through the real registry and integrates
        // the published rate.
        skip(365 days);
        cdp.accrue(ALICE, _idArr(pid));
        (,, uint256 pending,,,) = cdp.position(pid);
        assertEq(pending, 1e18, "100 CDT for a year at the registry's 1%");
        assertEq(cdp.rateIndex(), GENESIS * uint256(365 days), "index == registry rate x seconds");
        assertEq(cdp.rateLastAccruedAt(), block.timestamp, "the accrual-only path advanced the rate clock");
    }
}
