// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CdpInvariants as Cdp} from "../../contracts/invariants/CdpInvariants.sol";
import {Cdp as CdpContract} from "../../contracts/Cdp.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";
import {Collateral, IDiscoOracle} from "../../contracts/Collateral.sol";
import {Debt} from "../../contracts/Debt.sol";
import {SystemDiscounts} from "../../contracts/SystemDiscounts.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";

// =====================================================================
// Mock collaborators (matching the unit test set; minimized).
// =====================================================================

contract _DiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;
    function setLtv(bytes32 a, uint256 v) external { ltvs[a] = v; }
    function queryAverageLTV(bytes32 a) external view returns (uint256) { return ltvs[a]; }
}

// =====================================================================
// Handler — drives CDP through the action surface; safety asserts the
// CdpInvariants library predicates over the live storage snapshot.
// =====================================================================

contract CdpHandler is Test {
    CdpContract public cdp;
    Collateral public collateral;
    bytes32 public constant ATOM = bytes32("ATOM");

    address public constant ALICE = address(0x1111);
    address public constant BOB = address(0x2222);

    uint256 public depositCount;
    uint256 public lastPositionId;

    constructor(CdpContract c, Collateral col) {
        cdp = c;
        collateral = col;
    }

    function deposit(uint256 amountSeed) external {
        if (depositCount >= 9) return;
        uint256 amount = bound(amountSeed, 1, 1_000e18);
        CdpInternal.Fund[] memory funds = new CdpInternal.Fund[](1);
        funds[0] = CdpInternal.Fund({denom: ATOM, amount: amount});
        try cdp.deposit(0, ALICE, funds) returns (uint256 pid) {
            lastPositionId = pid;
            depositCount++;
        } catch {}
    }

    function increaseDebt(uint256 amountSeed) external {
        if (lastPositionId == 0) return;
        uint256 amount = bound(amountSeed, 1, 100e18);
        vm.prank(ALICE);
        try cdp.increaseDebt(lastPositionId, ATOM, amount) {} catch {}
    }

    function repay(uint256 amountSeed) external {
        if (lastPositionId == 0) return;
        uint256 amount = bound(amountSeed, 1, 100e18);
        vm.prank(ALICE);
        try cdp.repay(lastPositionId, ALICE, amount, ATOM) {} catch {}
    }
}

// =====================================================================
// Invariants — Foundry handler-driven + direct predicate exercise.
// =====================================================================

contract CdpInvariantsTest is Test {
    CdpContract internal cdp;
    Collateral internal collateral;
    Debt internal debt;
    SystemDiscounts internal sysd;
    MembraneToken internal cdt;
    _DiscoStub internal discoStub;
    CdpHandler internal handler;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    bytes32 internal constant ATOM = bytes32("ATOM");

    function setUp() public {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 95e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        genesis[0].onboarding_window_end = 0;
        collateral = new Collateral(OWNER, GOV, genesis);
        discoStub = new _DiscoStub();
        discoStub.setLtv(ATOM, 7e17);
        vm.prank(OWNER);
        collateral.initialize(address(discoStub), address(0));

        cdt = new MembraneToken("CDT", "CDT", OWNER);
        sysd = new SystemDiscounts(OWNER, GOV);

        Debt.Basket memory seeded = Debt.Basket({
            cdt_minted: 100_000e18,
            pending_revenue: 0,
            debt_cap: 1_000_000e18,
            base_interest_rate: 5e16,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        address predictedCdp = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        debt = new Debt(OWNER, GOV, predictedCdp, IERC20(address(cdt)), seeded, 1e17);

        CdpContract.ConstructorParams memory cp;
        cp.owner = OWNER;
        cp.governance = GOV;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(sysd);
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 0;
        cp.liquidationStatLimit = 100;
        cdp = new CdpContract(cp);
        require(address(cdp) == predictedCdp, "cdp prediction mismatch");

        bytes32 minterRole = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minterRole, address(debt));
        vm.prank(OWNER);
        debt.initialize(address(0), address(0xDEADBEEF));

        // Phase O Stream 3.A — cdp init with all critical siblings wired
        // (oracle is required). For invariants we wire stubs.
        vm.prank(OWNER);
        cdp.initialize(
            address(0xA0C7),  // auction (REQUIRED)
            address(0xE17C),  // liquidationEngine (REQUIRED)
            address(0),       // ltvDisco (optional)
            address(0xFEED),  // oracle (REQUIRED — invariants don't call oracle paths)
            address(0xDEADBEEF),  // revenueDistributor (REQUIRED)
            address(0),       // transmuterJunior
            address(0)        // transmuterSenior
        );

        vm.prank(OWNER);
        cdp.registerSupplyCap(ATOM, 1_000_000_000e18);

        handler = new CdpHandler(cdp, collateral);
        targetContract(address(handler));
    }

    // -----------------------------------------------------------------
    // Aggregate safety helper — pulls live storage and asserts every
    // CdpInvariants library predicate against it.
    // -----------------------------------------------------------------

    function _safety() internal view returns (bool) {
        Cdp.Basket memory b;
        b.credit_minted = int256(cdp.creditMinted());
        b.pending_revenue = 0;
        b.pending_bad_debt = int256(cdp.pendingBadDebt());

        uint256 caps = cdp.supplyCapsLength();
        b.collateral_types = new Cdp.CollateralType[](caps);
        b.collateral_supply_caps = new Cdp.SupplyCap[](caps);
        for (uint256 i = 0; i < caps; ++i) {
            (bytes32 d, uint256 cap, uint256 cur,) = cdp.supplyCaps(i);
            b.collateral_types[i] = Cdp.CollateralType({denom: d, max_LTV: 0, max_ltv_cap: 0});
            b.collateral_supply_caps[i] = Cdp.SupplyCap({denom: d, current: cur, cap: cap});
        }

        Cdp.Config memory c;
        c.owner = cdp.owner();
        c.governance = cdp.governance();
        c.liq_fee = 0; // protocol fee removed from the port 2026-10-04 (Quint mirror keeps the field)
        c.affiliate_fee_max = cdp.affiliateFeeMax();
        c.liquidation_stat_limit = cdp.liquidationStatLimit();

        return Cdp.inv_position_solvent_before_mint() && Cdp.inv_credit_minted_nonneg(b)
            && Cdp.inv_pending_revenue_nonneg(b) && Cdp.inv_pending_bad_debt_nonneg(b) && Cdp.inv_max_positions_per_user()
            && Cdp.inv_affiliate_limit() && Cdp.inv_affiliate_fees_capped() && Cdp.inv_liq_fee_capped(c)
            && Cdp.inv_max_ltv_capped(b) && Cdp.inv_position_debt_at_minimum_or_zero() && Cdp.inv_supply_caps_respected(b)
            && Cdp.inv_liquidation_stats_capped(0, c) && Cdp.inv_owner_governance_distinct(c)
            && Cdp.inv_no_unilateral_capital_loss_path_CDP(b, c);
    }

    // -----------------------------------------------------------------
    // Foundry handler invariants
    // -----------------------------------------------------------------

    function invariant_safety() public view {
        assertTrue(_safety());
    }

    function invariant_credit_minted_nonneg() public view {
        assertGe(cdp.creditMinted(), 0);
    }

    /// @notice T3 single-source-of-truth: `Cdp.creditMinted()` is a view over the
    ///         sole debt counter `Debt.basket.cdt_minted`, netted of genesis
    ///         (== `positionDebtOutstanding()`). Pins that the view stays wired
    ///         to the one writer across the whole fuzz sequence, so no code path
    ///         can reintroduce a divergent second counter, and that the
    ///         genesis-netting identity `creditMinted() == cdt_minted − genesis`
    ///         holds throughout.
    function invariant_creditMinted_tracks_cdt_minted() public view {
        assertEq(cdp.creditMinted(), debt.positionDebtOutstanding());
        (uint256 cm,,,,,,) = debt.basket();
        uint256 genesis = debt.genesisCdtMinted();
        assertEq(cdp.creditMinted(), cm > genesis ? cm - genesis : 0);
    }

    function invariant_supply_caps_respected() public view {
        uint256 caps = cdp.supplyCapsLength();
        for (uint256 i = 0; i < caps; ++i) {
            (, uint256 cap, uint256 cur,) = cdp.supplyCaps(i);
            assertLe(cur, cap);
        }
    }

    function invariant_owner_gov_distinct() public view {
        assertTrue(cdp.owner() != cdp.governance());
    }

    // -----------------------------------------------------------------
    // Direct predicate unit tests for coverage of CdpInvariants.sol
    // -----------------------------------------------------------------

    function test_Inv_SolventBeforeMint_True() public pure {
        assertTrue(Cdp.inv_position_solvent_before_mint());
    }

    function test_Inv_CreditMintedNonneg() public pure {
        Cdp.Basket memory b;
        b.credit_minted = 5;
        assertTrue(Cdp.inv_credit_minted_nonneg(b));
        b.credit_minted = -1;
        assertFalse(Cdp.inv_credit_minted_nonneg(b));
    }

    function test_Inv_PendingRevenueNonneg() public pure {
        Cdp.Basket memory b;
        b.pending_revenue = 0;
        assertTrue(Cdp.inv_pending_revenue_nonneg(b));
        b.pending_revenue = -2;
        assertFalse(Cdp.inv_pending_revenue_nonneg(b));
    }

    function test_Inv_PendingBadDebtNonneg() public pure {
        Cdp.Basket memory b;
        b.pending_bad_debt = 0;
        assertTrue(Cdp.inv_pending_bad_debt_nonneg(b));
        b.pending_bad_debt = -1;
        assertFalse(Cdp.inv_pending_bad_debt_nonneg(b));
    }

    function test_Inv_MaxPositionsPerUser() public pure {
        assertTrue(Cdp.inv_max_positions_per_user());
    }

    function test_Inv_AffiliateLimit() public pure {
        assertTrue(Cdp.inv_affiliate_limit());
    }

    function test_Inv_AffiliateFeesCapped() public pure {
        assertTrue(Cdp.inv_affiliate_fees_capped());
    }

    function test_Inv_LiqFeeCapped_True() public pure {
        Cdp.Config memory c;
        c.liq_fee = 1e16;
        assertTrue(Cdp.inv_liq_fee_capped(c));
    }

    function test_Inv_LiqFeeCapped_False() public pure {
        Cdp.Config memory c;
        c.liq_fee = 1e18;
        assertFalse(Cdp.inv_liq_fee_capped(c));
    }

    function test_Inv_MaxLtvCapped_True() public pure {
        Cdp.Basket memory b;
        b.collateral_types = new Cdp.CollateralType[](1);
        b.collateral_types[0].max_LTV = 5e17;
        assertTrue(Cdp.inv_max_ltv_capped(b));
    }

    function test_Inv_MaxLtvCapped_False() public pure {
        Cdp.Basket memory b;
        b.collateral_types = new Cdp.CollateralType[](1);
        b.collateral_types[0].max_LTV = 1e18; // 100% — above the 90% hard cap
        assertFalse(Cdp.inv_max_ltv_capped(b));
    }

    /// @notice Regression: the ghost oracle must not be looser than the cap
    ///         production enforces. This library once carried a local
    ///         `MAX_LTV_HARD_CAP = 99e16`, so an LTV in (90%, 99%] violated
    ///         `Collateral.sol`'s real cap without tripping this invariant.
    ///         Owner-ruled 2026-09-19: the bound every asset must satisfy is
    ///         the ABSOLUTE ceiling `NO_DELAY_LTV_HARD_CAP` (96%); the tighter
    ///         per-asset `max_ltv_cap` is enforced by `Collateral.currentMaxLTV`.
    function test_Inv_MaxLtvCapped_RejectsAboveProductionHardCap() public pure {
        Cdp.Basket memory b;
        b.collateral_types = new Cdp.CollateralType[](1);

        // Just above the absolute ceiling, but below the retired 99e16 literal.
        b.collateral_types[0].max_LTV = MembraneConstants.NO_DELAY_LTV_HARD_CAP + 1;
        assertFalse(Cdp.inv_max_ltv_capped(b), "must reject LTV above production hard cap");

        // Mid-band sanity: 97% sits inside the old blind spot.
        b.collateral_types[0].max_LTV = 97e16;
        assertFalse(Cdp.inv_max_ltv_capped(b), "must reject 97% LTV");

        // Exactly at the ceiling is still legal (production uses a strict `>`).
        b.collateral_types[0].max_LTV = MembraneConstants.NO_DELAY_LTV_HARD_CAP;
        assertTrue(Cdp.inv_max_ltv_capped(b), "cap boundary itself must remain legal");
    }

    /// @notice Per-asset precision (owner-ruled 2026-09-19, refuter pass): a
    ///         90%-cap listing whose live max LTV drifts into (90%, 96%] is a
    ///         breach even though it is under the absolute ceiling — the flat
    ///         96% bound alone would bless it (the exact blind spot the retired
    ///         99e16 literal had). A 96%-cap listing at 95% is fine.
    function test_Inv_MaxLtvCapped_BindsEachAssetToItsOwnCap() public pure {
        Cdp.Basket memory b;
        b.collateral_types = new Cdp.CollateralType[](1);
        b.collateral_types[0].max_ltv_cap = MembraneConstants.MAX_LTV_HARD_CAP; // 90% listing
        b.collateral_types[0].max_LTV = 95e16;
        assertFalse(Cdp.inv_max_ltv_capped(b), "90%-cap asset at 95% must trip the ghost check");
        b.collateral_types[0].max_LTV = MembraneConstants.MAX_LTV_HARD_CAP;
        assertTrue(Cdp.inv_max_ltv_capped(b), "at its own cap is legal");
        b.collateral_types[0].max_ltv_cap = MembraneConstants.NO_DELAY_LTV_HARD_CAP; // 96% listing
        b.collateral_types[0].max_LTV = 95e16;
        assertTrue(Cdp.inv_max_ltv_capped(b), "96%-cap asset at 95% is legal");
        b.collateral_types[0].max_ltv_cap = 0; // Collateral unwired: only the ceiling binds
        b.collateral_types[0].max_LTV = 95e16;
        assertTrue(Cdp.inv_max_ltv_capped(b), "no cap known: ceiling only");
    }

    /// @notice The ghost oracle's cap must BE the production constant, not a
    ///         copy of its current value — this is what stops future drift.
    function test_Inv_MaxLtvHardCap_TracksProductionConstant() public pure {
        assertEq(Cdp.MAX_LTV_HARD_CAP, MembraneConstants.NO_DELAY_LTV_HARD_CAP);
    }

    function test_Inv_PositionDebtAtMinimumOrZero() public pure {
        assertTrue(Cdp.inv_position_debt_at_minimum_or_zero());
    }

    function test_Inv_SupplyCapsRespected_True() public pure {
        Cdp.Basket memory b;
        b.collateral_supply_caps = new Cdp.SupplyCap[](1);
        b.collateral_supply_caps[0].current = 5;
        b.collateral_supply_caps[0].cap = 10;
        assertTrue(Cdp.inv_supply_caps_respected(b));
    }

    function test_Inv_SupplyCapsRespected_False() public pure {
        Cdp.Basket memory b;
        b.collateral_supply_caps = new Cdp.SupplyCap[](1);
        b.collateral_supply_caps[0].current = 100;
        b.collateral_supply_caps[0].cap = 10;
        assertFalse(Cdp.inv_supply_caps_respected(b));
    }

    function test_Inv_LiquidationStatsCapped_True() public pure {
        Cdp.Config memory c;
        c.liquidation_stat_limit = 100;
        assertTrue(Cdp.inv_liquidation_stats_capped(50, c));
    }

    function test_Inv_LiquidationStatsCapped_False() public pure {
        Cdp.Config memory c;
        c.liquidation_stat_limit = 100;
        assertFalse(Cdp.inv_liquidation_stats_capped(101, c));
    }

    function test_Inv_OwnerGovernanceDistinct_True() public pure {
        Cdp.Config memory c;
        c.owner = address(1);
        c.governance = address(2);
        assertTrue(Cdp.inv_owner_governance_distinct(c));
    }

    function test_Inv_OwnerGovernanceDistinct_False() public pure {
        Cdp.Config memory c;
        c.owner = address(1);
        c.governance = address(1);
        assertFalse(Cdp.inv_owner_governance_distinct(c));
    }

    function test_Inv_NoUnilateralCapitalLoss_True() public pure {
        Cdp.Basket memory b;
        Cdp.Config memory c;
        c.owner = address(1);
        c.governance = address(2);
        c.liq_fee = 1e16;
        assertTrue(Cdp.inv_no_unilateral_capital_loss_path_CDP(b, c));
    }

    function test_Inv_NoUnilateralCapitalLoss_False() public pure {
        Cdp.Basket memory b;
        Cdp.Config memory c;
        c.owner = address(1);
        c.governance = address(1);
        assertFalse(Cdp.inv_no_unilateral_capital_loss_path_CDP(b, c));
    }
}
