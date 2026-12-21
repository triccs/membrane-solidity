// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    RevenueDistributor,
    ITransmuterRefill,
    ITransmuterAddRevenue,
    IDiscoExcessYield
} from "../../contracts/RevenueDistributor.sol";
import {RevenueDistributorInvariants as Inv} from "../../contracts/invariants/RevenueDistributorInvariants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

// =====================================================================
// Mocks for cross-organ Phase D contracts (handler-side counterparts)
// =====================================================================

contract HandlerTransmuter is ITransmuterRefill, ITransmuterAddRevenue {
    uint256 public outstandingClaim;
    uint256 public initialClaim;
    uint256 public totalRefilled;

    /// @notice PHASE-G: cumulative-since-deploy refill counter that does
    ///         NOT reset on `setClaim` (unlike `totalRefilled`, which is
    ///         intentionally per-epoch-scoped for the haircut-refill
    ///         monotonicity invariant). The conservation invariant needs
    ///         a running total because the production
    ///         `RevenueDistributor.distribute` may have consumed refill
    ///         CDT against a prior epoch before the fuzzer reseeds a
    ///         fresh claim — without this counter the conservation
    ///         assertion under-counts the senior-side outflow.
    uint256 public totalRefilledCumulative;

    /// @notice Cumulative junior + senior credited via the RDP-6/RDP-7 path.
    uint256 public totalJuniorCredited;
    uint256 public totalSeniorCredited;

    /// @notice Cumulative CDT actually pulled into this contract (used by
    ///         the conservation invariant to absorb tranche outflow).
    uint256 public totalCdtHeld;

    IERC20 internal _cdt;

    function setCdt(IERC20 c) external {
        _cdt = c;
    }

    function setClaim(uint256 c) external {
        outstandingClaim = c;
        initialClaim = c;
        // Per-epoch scoped: cleared so the haircut-monotonicity invariant
        // can track this haircut's refill progress. The cumulative version
        // (`totalRefilledCumulative`) preserves the conservation accounting.
        totalRefilled = 0;
    }

    function refillSeniorClaim(bytes32, uint256 seniorPortion) external returns (uint256 consumed) {
        consumed = seniorPortion > outstandingClaim ? outstandingClaim : seniorPortion;
        outstandingClaim -= consumed;
        totalRefilled += consumed;
        totalRefilledCumulative += consumed;
        if (consumed > 0 && address(_cdt) != address(0)) {
            _cdt.transferFrom(msg.sender, address(this), consumed);
            totalCdtHeld += consumed;
        }
    }

    function addRevenue(bytes32, bool junior, uint256 amount) external override {
        if (address(_cdt) != address(0)) {
            _cdt.transferFrom(msg.sender, address(this), amount);
            totalCdtHeld += amount;
        }
        if (junior) totalJuniorCredited += amount;
        else totalSeniorCredited += amount;
    }

    function refillLargestFirst(uint256) external returns (uint256) { return 0; }
    function totalOutstandingHole() external view returns (uint256) { return 0; }
}

contract HandlerDisco is IDiscoExcessYield {
    uint256 public discoPot;
    uint256 public routedToDisco;
    mapping(bytes32 => uint256) public perAssetReceived;
    IERC20 internal _cdt;

    function setCdt(IERC20 c) external {
        _cdt = c;
    }

    function addExcessYield(bytes32 asset, uint256 amount) external {
        // FAITHFUL: pull via the RevenueDistributor's pre-approved allowance,
        // mirroring the real LtvDisco.addExcessYield (LtvDisco.sol:1326).
        if (address(_cdt) != address(0)) {
            _cdt.transferFrom(msg.sender, address(this), amount);
        }
        discoPot += amount;
        routedToDisco += amount;
        perAssetReceived[asset] += amount;
    }
}

// REMEDIATION (RevDist lender-pool cleanup): `HandlerLenderPool` removed.
// Lenders are not a separate destination; the disco-portion always
// routes unconditionally to Disco.

// =====================================================================
// Foundry handler — mirrors revenue_distributor.qnt action surface
// =====================================================================

contract RevenueDistributorHandler is Test {
    RevenueDistributor public immutable rd;
    MembraneToken public immutable cdt;
    HandlerTransmuter public immutable transmuter;
    HandlerDisco public immutable disco;
    address public immutable owner;
    address public immutable gov;
    address public immutable cdp;

    bytes32[3] public assets = [bytes32("eth"), bytes32("btc"), bytes32("atom")];

    // Witness counters for the conservation invariant.
    uint256 public totalRevenueIn;
    uint256 public totalReserveBurned;
    mapping(bytes32 => uint256) public juniorOutPerAsset;
    mapping(bytes32 => uint256) public seniorOutPerAsset;
    uint256 public totalJuniorOut;
    uint256 public totalSeniorOut;

    // --- PORT-ONLY founder skim ghosts (solidity_lift/founder_flows.qnt) ---
    /// @notice Sum of every founder portion carved by successful distributes.
    uint256 public sumFounderSkimmed;
    /// @notice Skim observed at/after expiry (must stay 0 — strict `<`).
    uint256 public skimmedAfterExpiry;
    /// @notice Distributes where the vault received something other than the
    ///         expected skim. Counted, NOT asserted in the handler: an assert
    ///         here reverts the handler call, the suite runs with
    ///         `fail_on_revert = false`, and the revert rolls back every ghost
    ///         written in the same call. The witness erased itself (Q266).
    uint256 public skimMismatches;
    /// @notice Distributes where skim + 4-way split != gross. Same reason.
    uint256 public conservationBreaks;

    constructor(
        RevenueDistributor rd_,
        MembraneToken cdt_,
        HandlerTransmuter transmuter_,
        HandlerDisco disco_,
        address owner_,
        address gov_,
        address cdp_
    ) {
        rd = rd_;
        cdt = cdt_;
        transmuter = transmuter_;
        disco = disco_;
        owner = owner_;
        gov = gov_;
        cdp = cdp_;
    }

    function _pickAsset(uint256 idx) internal view returns (bytes32) {
        return assets[idx % assets.length];
    }

    function recordRevenue(uint256 idx, uint256 amount) external {
        bytes32 a = _pickAsset(idx);
        amount = bound(amount, 1, 1_000e18);
        vm.prank(owner);
        cdt.mint(address(rd), amount);
        rd.recordRevenue(a, amount);
        totalRevenueIn += amount;
    }

    /// @dev Q189 / Q191: flip the founder's own switch, as the founder vault,
    ///      so the OFF state is fuzzed. `distribute` below builds its
    ///      expectation from the raw switch, recipient and expiry, so a skim
    ///      paid while the switch is off lands in `skimmedAfterExpiry` and
    ///      fails the suite.
    ///      Direction an attacker profits from: a skim paid while off (UP).
    function flipFounderSkim(bool off) external {
        vm.prank(rd.founderRevenueRecipient());
        rd.setFounderSkimOff(off);
    }

    function distribute(uint256 idx) external {
        bytes32 a = _pickAsset(idx);
        uint256 amount = rd.epochRevenueAccumulation(a);
        if (amount == 0) return;

        // Snapshot pre-state to derive the portions (incl. STEP D-2.5 skim).
        bool bd = rd.badDebtActive();
        // Built from the three raw inputs, NOT from `founderRevenueActive()`.
        // That view is the code under test: reading it here made the handler
        // agree with a view that ignored the switch (merge review, Q263).
        bool founderActive = rd.founderRevenueRecipient() != address(0) && !rd.founderSkimOff()
            && block.timestamp < rd.founderRevenueExpiry();
        uint256 vaultBefore = cdt.balanceOf(rd.founderRevenueRecipient());
        (uint256 dr, uint256 jr,, uint256 rr) = rd.revenueSplit();

        try rd.distribute(a) returns (uint256) {
            if (bd) return;
            // PORT-ONLY founder skim: 1% of gross off the top, floored;
            // the 4-way split operates on the post-skim base.
            uint256 founderPortion = founderActive ? (amount * 1e16) / 1e18 : 0;
            uint256 base = amount - founderPortion;
            uint256 reservePortion = (base * rr) / 1e18;
            uint256 discoPortion = (base * dr) / 1e18;
            uint256 juniorPortion = (base * jr) / 1e18;
            uint256 seniorPortion = base - reservePortion - discoPortion - juniorPortion;
            discoPortion; // disco-portion always routes to Disco; counted via disco mock.
            juniorOutPerAsset[a] += juniorPortion;
            seniorOutPerAsset[a] += seniorPortion; // includes refilled portion
            totalJuniorOut += juniorPortion;
            totalSeniorOut += seniorPortion;

            // Independent witness: what the vault ACTUALLY received.
            uint256 skimmed = cdt.balanceOf(rd.founderRevenueRecipient()) - vaultBefore;
            sumFounderSkimmed += skimmed;
            if (!founderActive) skimmedAfterExpiry += skimmed;
            if (skimmed != founderPortion) skimMismatches++;
            // Per-distribute exact conservation (founder_flows.qnt
            // inv_founder_skim_conserved): skim + 4-way == gross.
            if (skimmed + reservePortion + discoPortion + juniorPortion + seniorPortion != amount) {
                conservationBreaks++;
            }
        } catch {}
    }

    /// @dev Time driver: lets the fuzzer cross BOTH the 1-day dispersal
    ///      window (so distribute() actually executes) and the founder skim
    ///      expiry (so the strict-`<` boundary gets exercised on each side).
    function jumpTime(uint256 jumpSeconds) external {
        jumpSeconds = bound(jumpSeconds, 1, 30 days);
        vm.warp(block.timestamp + jumpSeconds);
    }

    function absorbFromReserve(uint256 amount) external {
        amount = bound(amount, 0, 1_000e18);
        vm.prank(cdp);
        try rd.absorbFromReserve(amount) returns (uint256 absorbed) {
            totalReserveBurned += absorbed;
        } catch {}
    }

    function toggleBadDebt(bool active) external {
        vm.prank(cdp);
        try rd.toggleBadDebtFulfillment(active) {} catch {}
    }

    // REMEDIATION (RevDist lender-pool cleanup): `setLendersFor` handler
    // entrypoint deleted alongside the lender-pool concept.

    function seedHaircutClaim(uint256 amount) external {
        amount = bound(amount, 0, 500e18);
        transmuter.setClaim(amount);
    }
}

// =====================================================================
// Invariant suite
// =====================================================================

contract RevenueDistributorInvariantsTest is Test {
    RevenueDistributor internal rd;
    MembraneToken internal cdt;
    HandlerTransmuter internal transmuter;
    HandlerDisco internal disco;
    RevenueDistributorHandler internal handler;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant FOUNDER_VAULT = address(0xF04D0);
    /// @dev Short enough that the fuzzer's jumpTime (≤30d/step, depth 50)
    ///      routinely crosses the expiry — both boundary sides get runs.
    uint64 internal constant FOUNDER_TTL = 90 days;

    function setUp() public {
        // Non-zero base time so warps and the expiry math are meaningful.
        vm.warp(1_700_000_000);

        cdt = new MembraneToken("CDT", "CDT", OWNER);

        RevenueDistributor.RevenueSplit memory split = RevenueDistributor.RevenueSplit({
            disco_ratio: 16e16,
            junior_ratio: 50e16,
            senior_ratio: 30e16,
            reserve_ratio: 4e16
        });
        // Founder skim ENABLED (PORT-ONLY) so the fuzzer exercises STEP D-2.5.
        rd = new RevenueDistributor(
            OWNER, GOV, IERC20(address(cdt)), split, FOUNDER_VAULT, uint64(block.timestamp) + FOUNDER_TTL
        );

        transmuter = new HandlerTransmuter();
        disco = new HandlerDisco();
        transmuter.setCdt(IERC20(address(cdt)));
        disco.setCdt(IERC20(address(cdt)));

        bytes32 minterRole = cdt.MINTER_ROLE();
        bytes32 burnerRole = cdt.BURNER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, OWNER);
        vm.prank(OWNER);
        cdt.grantRole(burnerRole, address(rd));

        // RevDist lender-pool cleanup — initialize takes 3 args; no lender pool.
        vm.prank(OWNER);
        rd.initialize(CDP, address(disco), address(transmuter));

        handler = new RevenueDistributorHandler(rd, cdt, transmuter, disco, OWNER, GOV, CDP);
        // R-1 fix: recordRevenue is gated. Allowlist the handler as a
        // revenue source so the fuzzer can drive recordRevenue without
        // tripping NotAuthorized.
        vm.prank(OWNER);
        rd.setRevenueSource(address(handler), true);
        targetContract(address(handler));
    }

    // ----------------------------------------------------------------
    // inv_split_sums_to_one — config invariant always holds
    // ----------------------------------------------------------------

    function _liveConfig() internal view returns (Inv.Config memory) {
        (uint256 d, uint256 j, uint256 s, uint256 r) = rd.revenueSplit();
        Inv.Config memory c;
        c.owner = rd.owner();
        c.governance = rd.governance();
        c.revenue_split = Inv.RevenueSplit({disco_ratio: d, junior_ratio: j, senior_ratio: s, reserve_ratio: r});
        return c;
    }

    function invariant_split_sums_to_one() public view {
        assertTrue(Inv.inv_split_sums_to_one(_liveConfig()));
    }

    function invariant_owner_governance_distinct() public view {
        assertTrue(Inv.inv_owner_governance_distinct(_liveConfig()));
    }

    function invariant_no_unilateral_capital_loss_path() public view {
        assertTrue(Inv.inv_no_unilateral_capital_loss_path_RD(_liveConfig()));
    }

    function invariant_reserve_nonneg() public view {
        // Trivially true under uint, but we assert via the predicate to log
        // reserve drift if it ever wraps.
        assertTrue(Inv.inv_reserve_nonneg(int256(rd.reserveAccumulation())));
    }

    function invariant_window_monotone() public view {
        assertTrue(Inv.inv_window_monotone(uint256(rd.lastDistributionTime())));
    }

    // ----------------------------------------------------------------
    // Conservation: total revenue in == total distributed out
    // (reserve burned + lender + junior + senior + disco + epoch held)
    // ----------------------------------------------------------------

    function invariant_revenue_conservation() public view {
        // Physical conservation: every CDT minted to RD either remains in
        // the contract (reserve, lender stuck pending Phase D pull paths,
        // plus undrained epoch), has been burned by `absorbFromReserve`,
        // transferred to the Disco yield sink, or pulled into the
        // Transmuter via the refill/junior/senior credit hooks (RDP-6/7).
        // Mirrors `BAD_DEBT_WATERFALL.md` conservation §1+§5 at the RD layer.
        uint256 totalIn = handler.totalRevenueIn();
        uint256 liveBalance = cdt.balanceOf(address(rd));
        uint256 reserveBurned = handler.totalReserveBurned();
        uint256 discoOut = disco.routedToDisco();
        uint256 transmuterHeld = transmuter.totalCdtHeld();
        // PORT-ONLY founder skim: CDT pushed to the FounderRevenue vault is
        // a fourth physical outflow (STEP D-5.5).
        uint256 founderOut = cdt.balanceOf(FOUNDER_VAULT);
        assertEq(
            totalIn,
            liveBalance + reserveBurned + discoOut + transmuterHeld + founderOut,
            "RD physical conservation broken"
        );

        // Logical conservation via the lifted predicate. The live balance
        // reflects: reserveAccumulation + undrained epoch + disco-stuck
        // CDT (only when discoExcessYield was unset at distribute time —
        // not the case here since we wire disco in setUp).
        uint256 epochSum;
        for (uint256 i = 0; i < 3; ++i) {
            epochSum += rd.epochRevenueAccumulation(handler.assets(i));
        }
        uint256 reserveCurrent = rd.reserveAccumulation();
        uint256 stuck = liveBalance - reserveCurrent - epochSum;
        // The founder skim leaves the protocol ledger entirely (pushed to
        // the personal vault), so the POST-SKIM revenue is what the legacy
        // 4-way conservation equation must balance.
        assertTrue(Inv.inv_distribute_conservation(
            totalIn - founderOut,
            reserveCurrent + reserveBurned,
            discoOut,
            transmuter.totalJuniorCredited(),
            // PHASE-G: use `totalRefilledCumulative` rather than the
            // per-epoch `totalRefilled` so refill consumption from a
            // PRIOR haircut still appears on the conservation ledger
            // after the fuzzer reseeds a fresh claim via `seedHaircutClaim`.
            transmuter.totalSeniorCredited() + transmuter.totalRefilledCumulative(),
            stuck,
            epochSum
        ));
    }

    // ----------------------------------------------------------------
    // PORT-ONLY founder skim invariants (solidity_lift/founder_flows.qnt)
    // ----------------------------------------------------------------

    /// @notice The vault is passive: its balance is exactly the sum of the
    ///         per-distribute skims the handler witnessed.
    function invariant_founder_vault_balance_matches_skims() public view {
        assertEq(cdt.balanceOf(FOUNDER_VAULT), handler.sumFounderSkimmed());
    }

    /// @notice founder_flows.qnt inv_founder_skim_bounded: the cumulative
    ///         skim never exceeds 1% of cumulative revenue in (floored per
    ///         distribute, so `<=` is the exact bound).
    function invariant_founder_skim_bounded() public view {
        assertLe(handler.sumFounderSkimmed(), handler.totalRevenueIn() / 100);
    }

    /// @notice founder_flows.qnt inv_founder_skim_expired: nothing skims at
    ///         or after `founderRevenueExpiry` (strict `<`).
    function invariant_founder_no_skim_after_expiry() public view {
        assertEq(handler.skimmedAfterExpiry(), 0);
    }

    /// @notice The vault received exactly the expected skim on every
    ///         distribute: 1 % floored while the skim is active, 0 while it
    ///         is off or expired. Two-sided: a skim paid while off (the
    ///         founder gains) and a skim withheld while on (the founder
    ///         loses) both count.
    function invariant_founder_skim_matches_expectation() public view {
        assertEq(handler.skimMismatches(), 0, "actual skim != expected");
    }

    /// @notice founder_flows.qnt inv_founder_skim_conserved, per distribute.
    function invariant_founder_skim_conserved_per_distribute() public view {
        assertEq(handler.conservationBreaks(), 0, "skim + 4-way != gross");
    }

    function invariant_routing_conservation() public view {
        // For every asset: disco_pot == routed_to_disco. The disco-portion
        // always routes unconditionally to Disco (no lender destination).
        for (uint256 i = 0; i < 3; ++i) {
            bytes32 a = handler.assets(i);
            Inv.RoutingState memory rs = Inv.RoutingState({
                disco_pot: disco.perAssetReceived(a),
                lender_pot: 0,
                routed_to_disco: disco.perAssetReceived(a),
                routed_to_lenders: 0
            });
            assertTrue(Inv.inv_revenue_conserved(rs));
        }
    }

    function invariant_haircut_refill_monotone() public view {
        Inv.HaircutState memory h = Inv.HaircutState({
            outstandingClaim: transmuter.outstandingClaim(),
            totalRefilled: transmuter.totalRefilled(),
            initialClaim: transmuter.initialClaim()
        });
        assertTrue(Inv.inv_haircut_refill_monotone(h));
    }

    // ----------------------------------------------------------------
    // Direct unit-test invocations of the library predicates. Foundry's
    // invariant runs do not register source coverage for handlers; these
    // direct calls do.
    // ----------------------------------------------------------------

    function test_predicate_split_sums_to_one_branches() public pure {
        Inv.Config memory good;
        good.owner = address(1);
        good.governance = address(2);
        good.revenue_split = Inv.RevenueSplit(16e16, 50e16, 30e16, 4e16);
        assertTrue(Inv.inv_split_sums_to_one(good));

        Inv.Config memory bad;
        bad.owner = address(1);
        bad.governance = address(2);
        bad.revenue_split = Inv.RevenueSplit(20e16, 50e16, 30e16, 4e16);
        assertFalse(Inv.inv_split_sums_to_one(bad));
    }

    function test_predicate_owner_governance_distinct() public pure {
        Inv.Config memory good;
        good.owner = address(1);
        good.governance = address(2);
        assertTrue(Inv.inv_owner_governance_distinct(good));

        Inv.Config memory bad;
        bad.owner = address(1);
        bad.governance = address(1);
        assertFalse(Inv.inv_owner_governance_distinct(bad));
    }

    function test_predicate_no_unilateral_capital_loss_path_RD() public pure {
        Inv.Config memory good;
        good.owner = address(1);
        good.governance = address(2);
        good.revenue_split = Inv.RevenueSplit(16e16, 50e16, 30e16, 4e16);
        assertTrue(Inv.inv_no_unilateral_capital_loss_path_RD(good));

        Inv.Config memory bad = good;
        bad.governance = address(1); // collision
        assertFalse(Inv.inv_no_unilateral_capital_loss_path_RD(bad));
    }

    function test_predicate_promises_nonneg() public pure {
        assertTrue(Inv.inv_promises_nonneg());
    }

    function test_predicate_distribution_prop_subset_of_promises() public pure {
        assertTrue(Inv.inv_distribution_prop_subset_of_promises());
    }

    function test_predicate_failed_distributions_nonneg() public pure {
        assertTrue(Inv.inv_failed_distributions_nonneg(int256(1)));
        assertFalse(Inv.inv_failed_distributions_nonneg(int256(-1)));
    }

    function test_predicate_reserve_nonneg() public pure {
        assertTrue(Inv.inv_reserve_nonneg(int256(1)));
        assertFalse(Inv.inv_reserve_nonneg(int256(-1)));
    }

    function test_predicate_window_monotone() public pure {
        assertTrue(Inv.inv_window_monotone(uint256(1)));
        assertTrue(Inv.inv_window_monotone(uint256(0)));
    }

    function test_predicate_revenue_conserved() public pure {
        Inv.RoutingState memory good = Inv.RoutingState(100, 50, 100, 50);
        assertTrue(Inv.inv_revenue_conserved(good));
        Inv.RoutingState memory bad = Inv.RoutingState(100, 50, 99, 50);
        assertFalse(Inv.inv_revenue_conserved(bad));
        Inv.RoutingState memory bad2 = Inv.RoutingState(100, 50, 100, 51);
        assertFalse(Inv.inv_revenue_conserved(bad2));
    }

    function test_predicate_haircut_refill_monotone() public pure {
        Inv.HaircutState memory good = Inv.HaircutState({outstandingClaim: 30, totalRefilled: 70, initialClaim: 100});
        assertTrue(Inv.inv_haircut_refill_monotone(good));

        Inv.HaircutState memory bad1 = Inv.HaircutState({outstandingClaim: 110, totalRefilled: 0, initialClaim: 100});
        assertFalse(Inv.inv_haircut_refill_monotone(bad1));

        Inv.HaircutState memory bad2 = Inv.HaircutState({outstandingClaim: 50, totalRefilled: 60, initialClaim: 100});
        assertFalse(Inv.inv_haircut_refill_monotone(bad2));
    }

    function test_predicate_distribute_conservation() public pure {
        // 100 in == 10 reserve + 16 disco + 50 junior + 16 senior + 8 lender + 0 epoch.
        assertTrue(Inv.inv_distribute_conservation(100, 10, 16, 50, 16, 8, 0));
        assertFalse(Inv.inv_distribute_conservation(100, 10, 16, 50, 16, 7, 0));
    }
}
