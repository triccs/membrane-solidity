// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp, IOracleMin} from "../../contracts/Cdp.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";
import {Collateral, IDiscoOracle} from "../../contracts/Collateral.sol";
import {Debt} from "../../contracts/Debt.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {RevenueDistributor} from "../../contracts/RevenueDistributor.sol";
import {SystemDiscounts} from "../../contracts/SystemDiscounts.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {PositionCustody} from "../../contracts/lib/PositionCustody.sol";
import {MockFiatToken} from "../mocks/MockFiatToken.sol";

// =====================================================================
// Test doubles — ONLY the oracle. Every organ under test is the REAL
// contract; the oracle is unavoidable (the production `Oracle.sol`
// needs live Uniswap V3 pools).
// =====================================================================

/// @notice Minimal `IOracleMin` price feed. Same shape as `QW_Oracle`
///         (test/LiquidationQueueWiring.t.sol:45) — reused deliberately so
///         this file introduces no new fixture idiom.
contract RDI_Oracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;

    function setPrice(bytes32 a, uint256 p) external {
        prices[a] = p;
    }

    function getPrice(bytes32 a) external view returns (uint256, uint256) {
        return (prices[a], block.timestamp);
    }

    function isPriceSafe(bytes32) external pure returns (bool) {
        return true;
    }
}

/// @title  RevenueDistributionIntegrationTest
/// @notice THE END-TO-END REVENUE TEST. Borrower interest is collected on
///         repay, attributed to a REAL collateral denom, and distributed to
///         three REAL sinks: the junior tranche, the senior tranche, and the
///         LtvDisco revenue pool.
///
/// WHY THIS FILE EXISTS
/// --------------------
/// Every prior `RevenueDistributor` test supplied its OWN mock Transmuter
/// implementing `creditJuniorRevenue` / `creditSeniorRevenue` — functions no
/// real contract ever implemented. The suite was green while production
/// reverted 100% of the time and 80% of protocol revenue (junior 64% +
/// senior 16%) was undeliverable. That is the mock-tautology blindspot: a
/// test that asserts against a hook whose other end does not exist.
///
/// The remedy is structural, not incremental — the ONLY defence is an
/// integration test in which the RevenueDistributor calls the REAL
/// `Transmuter.addRevenue(bytes32 asset, bool junior, uint256 amount)` and
/// the REAL `LtvDisco.addExcessYield(bytes32 asset, uint256 amount)`, and in
/// which the assertions read the SINKS' OWN state rather than a mock's call
/// counter. If the call signature drifts again, the `try/catch` inside
/// `_creditTrancheRevenue` (RevenueDistributor.sol:1046) swallows the revert
/// and the distributor merely PARKS the CDT — no revert reaches the test.
/// So the assertions below are deliberately written against:
///   (a) sink state STRICTLY INCREASING, and
///   (b) the diagnostic failure events NEVER firing, and
///   (c) the `held*For[denom]` retry ledgers being ZERO.
/// Any one of the three alone is bypassable; together they are not.
///
/// Rust parity anchors for the flow under test:
///   - `credit_burn_rev_msg` — contracts/cdp/src/positions.rs:3683-3812
///     (repayment splits into burned principal + collected interest;
///      `pending_revenue` decremented at :3783).
///   - per-collateral interest attribution — contracts/cdp/src/rates.rs:1249-1280.
///   - `AddRevenue { junior }` — contracts/transmuter/src/contract.rs:199, :724-767.
///   - `validate_collateral_denoms` — contracts/transmuter/src/contract.rs:1652-1673.
contract RevenueDistributionIntegrationTest is Test {
    // ---- REAL organs ----
    Collateral internal collateral;
    Debt internal debt;
    Cdp internal cdp;
    RevenueDistributor internal revdist;
    Transmuter internal transmuter;
    LtvDisco internal disco;
    SystemDiscounts internal sysd;

    // ---- test doubles (oracle + ERC20s only) ----
    RDI_Oracle internal oracle;
    MembraneToken internal cdt;
    MembraneToken internal mbrn;
    MembraneToken internal atomToken;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111); // borrower
    address internal constant STAKER = address(0x2222); // transmuter tranche LP
    address internal constant LP = address(0x3333); // LtvDisco MBRN depositor
    address internal constant AUCTION_STUB = address(0xA0C); // Cdp.initialize requires non-zero
    address internal constant ENGINE_STUB = address(0xE7C); // Cdp.initialize requires non-zero
    address internal constant BUYER = address(0x4444); // blacklist-auction winner

    /// @dev A REAL collateral denom — deliberately NOT `bytes32("CDT")`.
    ///      `bytes32("CDT")` is the key the deleted `BASKET_REVENUE_ASSET`
    ///      auto-pull used, and it is not a registered collateral, so
    ///      `Transmuter._requireValidCollateralAsset` rejected it and 80% of
    ///      revenue died there. Keying on a real denom is the whole fix.
    bytes32 internal constant ATOM = bytes32("ATOM");

    /// @dev Second REAL collateral denom, onboarded lazily by
    ///      `_enableUsdcCollateral()` (NOT in `setUp`, so the headline test
    ///      above runs against the exact same fixture it always has). USDC is
    ///      the only denom the CDP can custody per-position, and the
    ///      blacklist-auction settlement is the only production path that
    ///      strips a position of ALL collateral while leaving it OPEN with
    ///      debt — see `seizeAllCollateral`.
    bytes32 internal constant USDC = bytes32("USDC");

    /// @dev Set by `_enableUsdcCollateral()`.
    MockFiatToken internal usdcToken;
    PositionCustody internal usdcCustodyImpl;

    uint256 internal constant USDC_COLLATERAL_AMT = 1_000e18;
    uint256 internal constant USDC_BORROW_AMT = 500e18;
    /// @dev Blacklist-auction proceeds: DELIBERATELY far below the position's
    ///      debt, so the settlement leaves residual debt behind.
    uint256 internal constant BLACKLIST_AUCTION_PROCEEDS = 100e18;

    uint256 internal constant COLLATERAL_AMT = 1_000_000e18;
    uint256 internal constant BORROW_AMT = 100_000e18;
    uint256 internal constant JUNIOR_STAKE = 40_000e18;
    uint256 internal constant SENIOR_STAKE = 10_000e18;
    uint256 internal constant DISCO_DEPOSIT = 25_000e18;
    uint256 internal constant ACCRUAL_PERIOD = 365 days;

    // =================================================================
    // setUp — the canonical wiring, ported verbatim from
    // script/DeployFullSystem.s.sol (deploy order :224-399, wire order
    // :506-612). No new fixture idiom is invented here.
    // =================================================================
    function setUp() public {
        // [STEP W-1: tokens. `MembraneToken` is the production ERC20 with
        //  role-gated mint/burn — the same stand-in every real-organ test
        //  uses for CDT (LiquidationQueueWiring.t.sol:113).]
        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        mbrn = new MembraneToken("Membrane MBRN", "MBRN", OWNER);
        atomToken = new MembraneToken("ATOM", "ATOM", OWNER);

        oracle = new RDI_Oracle();
        oracle.setPrice(ATOM, 1e18);
        oracle.setPrice(bytes32("CDT"), 1e18);

        // [STEP W-2: Collateral — register the REAL denom at genesis.
        //  `onboarding_window_end == 0` ⇒ instantly valid, so
        //  `Collateral.isValidCollateral(ATOM) == true` and the Transmuter's
        //  `_requireValidCollateralAsset` gate (Transmuter.sol:3093) PASSES.
        //  This gate is precisely what `bytes32("CDT")` could never satisfy.]
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = 7e17;
        genesis[0].max_threshold_to_delay = 5e16;
        genesis[0].oracle_source = address(oracle);
        genesis[0].enabled = true;
        collateral = new Collateral(OWNER, GOV, genesis);

        sysd = new SystemDiscounts(OWNER, GOV);

        // [STEP W-3: RevenueDistributor. Production split
        //  (DeployFullSystem.s.sol:241-243): disco 20% / junior 64% /
        //  senior 16% / reserve 0. Junior+senior = 80% — exactly the share
        //  that was undeliverable before the fix, so all three sinks below
        //  MUST move for the split to be sound.
        //  The founder skim is disabled (recipient == address(0)) so the
        //  CDT-supply assertion measures the revenue path alone.]
        RevenueDistributor.RevenueSplit memory split = RevenueDistributor.RevenueSplit({
            disco_ratio: 20e16,
            junior_ratio: 64e16,
            senior_ratio: 16e16,
            reserve_ratio: 0
        });
        revdist = new RevenueDistributor(OWNER, GOV, IERC20(address(cdt)), split, address(0), 0);

        // [STEP W-4: Debt then Cdp must be ADJACENT — Debt takes the CDP
        //  address immutably, so the CDP is predicted as the next CREATE
        //  (DeployFullSystem.s.sol:262-289). `distribute_revenue: true` is
        //  what routes the interest slice of a repayment to the
        //  distributor instead of burning it (Rust positions.rs:3683-3812).]
        Debt.Basket memory basket = Debt.Basket({
            cdt_minted: 0,
            pending_revenue: 0,
            debt_cap: 10_000_000e18,
            base_interest_rate: 5e16, // 5%/yr
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        address predictedCdp = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        debt = new Debt(OWNER, GOV, predictedCdp, IERC20(address(cdt)), basket, 1e17);

        Cdp.ConstructorParams memory cp;
        cp.owner = OWNER;
        cp.governance = GOV;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(sysd);
        cp.oracle = address(oracle);
        cp.liqFee = 0;
        cp.affiliateFeeMax = 5e16;
        cp.debtMinimum = 1;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 5e16;
        cp.maxAdaptiveRate = 1e18;
        cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "cdp address prediction mismatch");

        // [STEP W-5: LtvDisco — the third revenue sink.]
        LtvDisco.Config memory dcfg = LtvDisco.Config({
            minimumDeposit: 0,
            unstakingPeriod: 7 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 7 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 7 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16,
            maxManagementFee: 1e18
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), dcfg);

        // [STEP W-6: Transmuter. `collateral_contract` points at the REAL
        //  Collateral so the ghost-asset gate is LIVE (fail-open only when
        //  it is address(0) — Transmuter.sol:3098). `revenue_distributor`
        //  is the auth for `refillSeniorClaim` (`onlyRevenueDistributor`).]
        Transmuter.TConfig memory tcfg = Transmuter.TConfig({
            discounts_contract: address(sysd),
            cdp_contract: address(cdp),
            collateral_contract: address(collateral),
            acquisition_contract: address(0),
            revenue_distributor: address(revdist),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32(0),
            usage_fee: 1e16,
            affiliate_fee: 1e16,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 2e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        transmuter = new Transmuter(OWNER, GOV, tcfg, IERC20(address(cdt)), IERC20(address(0)));

        // [STEP W-7: token roles — DeployFullSystem.s.sol:421-430.]
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        cdt.grantRole(cdt.BURNER_ROLE(), address(debt));
        cdt.grantRole(cdt.BURNER_ROLE(), address(revdist));
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER);
        atomToken.grantRole(atomToken.MINTER_ROLE(), OWNER);
        vm.stopPrank();

        // [STEP W-8: cross-organ wiring, in DeployFullSystem `_wire` order.
        //  Every `initialize` is SET-ONCE, so argument order matters.]
        vm.startPrank(OWNER);
        collateral.initialize(address(0), address(disco));

        debt.initialize(address(0), address(revdist));

        // RevDist: cdp required; sinks DEFERRED then SET-ONCE wired, exactly
        // as production does (DeployFullSystem.s.sol:515-517).
        revdist.initialize(address(cdp), address(0), address(0));
        revdist.setDiscoExcessYield(address(disco));
        revdist.setTransmuter(address(transmuter));

        cdp.initialize(
            AUCTION_STUB, // auction (must be non-zero; not exercised here)
            ENGINE_STUB, // liquidationEngine (must be non-zero; not exercised)
            address(disco), // ltvDisco
            address(oracle), // oracle
            address(revdist), // revenueDistributor
            address(transmuter), // transmuterJunior — the REAL Transmuter
            address(transmuter) // transmuterSenior — the REAL Transmuter
        );
        cdp.registerSupplyCap(ATOM, type(uint128).max);
        cdp.setAssetToken(ATOM, address(atomToken));

        address[] memory emptyQuotes;
        disco.initialize(
            address(0), // acquisition
            address(0), // auction
            address(cdp), // cdp
            address(0), // collateralStream1
            address(0), // emissionsVoting
            address(0), // liquidationEngine
            address(0), // oracleStream1
            address(0), // pointsSystem
            emptyQuotes, // quoteTokens
            address(revdist), // revenueDistributor — auth for addExcessYield
            address(0), // v3FactoryStream1
            address(0) // wethStream1
        );

        transmuter.initialize(address(disco), address(0));
        vm.stopPrank();

        // [STEP W-9: fund the actors.]
        vm.startPrank(OWNER);
        atomToken.mint(ALICE, COLLATERAL_AMT);
        // Alice needs CDT beyond her borrow to cover the interest slice —
        // interest is NEVER minted in this model, it is repaid capital.
        cdt.mint(ALICE, 50_000e18);
        cdt.mint(STAKER, JUNIOR_STAKE + SENIOR_STAKE);
        mbrn.mint(LP, DISCO_DEPOSIT);
        vm.stopPrank();

        vm.startPrank(ALICE);
        atomToken.approve(address(cdp), type(uint256).max);
        cdt.approve(address(cdp), type(uint256).max);
        vm.stopPrank();

        // [STEP W-10: make ALL THREE SINKS LIVE.
        //  (a) junior + senior tranches get non-zero `total_staked` via a
        //      real `enterVault`. Without stake the tranche legs would still
        //      "succeed" numerically but the test would not prove a live
        //      sink accepted the credit.
        //  (b) LtvDisco gets a real MBRN deposit so `assetTotalVT[ATOM] > 0`
        //      — otherwise `addExcessYield` reverts `NoClaimantsForAsset`
        //      (LtvDisco.sol:1437), the exact revert the old CDT-keyed
        //      distribute() path would have hit had the guard existed.]
        bytes32[] memory tAssets = new bytes32[](2);
        bool[] memory tJunior = new bool[](2);
        uint256[] memory tAmounts = new uint256[](2);
        tAssets[0] = ATOM;
        tJunior[0] = true;
        tAmounts[0] = JUNIOR_STAKE;
        tAssets[1] = ATOM;
        tJunior[1] = false;
        tAmounts[1] = SENIOR_STAKE;

        vm.startPrank(STAKER);
        cdt.approve(address(transmuter), type(uint256).max);
        transmuter.enterVault(STAKER, JUNIOR_STAKE + SENIOR_STAKE, 0, tAssets, tJunior, tAmounts, bytes32(0));
        vm.stopPrank();

        vm.startPrank(LP);
        mbrn.approve(address(disco), type(uint256).max);
        disco.submitDeposit(ATOM, 0, DISCO_DEPOSIT, LP, address(0));
        vm.stopPrank();

        // Sanity: all three sinks are live BEFORE the test body runs.
        (, uint256 jStake0) = transmuter.trancheStates(ATOM, true);
        (, uint256 sStake0) = transmuter.trancheStates(ATOM, false);
        assertGt(jStake0, 0, "setUp: junior tranche must start with stake");
        assertGt(sStake0, 0, "setUp: senior tranche must start with stake");
        assertGt(disco.assetTotalVT(ATOM), 0, "setUp: LtvDisco must have claimants for ATOM");
    }

    // =================================================================
    // Helpers
    // =================================================================

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    function _pendingRevenue() internal view returns (uint256 pending) {
        (, pending,,,,,) = debt.basket();
    }

    /// @notice Flip `debt.distribute_revenue` to false through the REAL
    ///         governance timelock path — `requestConfigChange` (onlyOwner) ->
    ///         warp past the request delay -> `executeConfigChange`
    ///         (permissionless). This is the exact mechanism Debt.t.sol drives
    ///         for other basket fields (e.g. `debt.debt_cap`), routed through
    ///         `Debt._applyConfigChange`'s `bytes32("debt.distribute_revenue")`
    ///         branch — NOT a constructor shortcut.
    /// @dev    `public` and invoked as `this.flipDistributeRevenueFalse()` so
    ///         its locals get their own call frame and do not inflate the test
    ///         body's stack under `via_ir` (the inlining/stack idiom this file
    ///         documents for its other helpers).
    function flipDistributeRevenueFalse() public {
        bytes32 fid = bytes32("debt.distribute_revenue");
        vm.prank(OWNER);
        debt.requestConfigChange(fid, abi.encode(false));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        debt.executeConfigChange(fid);
    }

    /// @notice Assert that NO log in `logs` carries `topic0`.
    /// @dev    ONE helper, not six copies. `vm.recordLogs` + topic0 scan is
    ///         used deliberately in place of `vm.expectEmit`: the failure
    ///         events we care about are emitted from inside `try/catch`
    ///         swallow-paths, so the only way to observe "this never
    ///         happened" is a negative scan over the full log set.
    function _assertNoLog(Vm.Log[] memory logs, bytes32 topic0, string memory what) internal pure {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == topic0) {
                revert(string.concat("revenue sink degraded: ", what, " was emitted during distribute()"));
            }
        }
    }

    // =================================================================
    // THE HEADLINE REGRESSION TEST
    // =================================================================

    /// @notice Borrower interest -> RevenueDistributor -> the REAL Transmuter
    ///         tranches and the REAL LtvDisco pool.
    ///
    /// THIS TEST FAILS IF THE RevenueDistributor -> Transmuter CALL SIGNATURE
    /// EVER DRIFTS AGAIN. The distributor wraps its tranche credits in
    /// `try/catch` (RevenueDistributor.sol:1046) and PARKS the CDT on
    /// failure, so a broken signature does not revert — it silently degrades.
    /// The three assertion families below (sink state strictly up, failure
    /// events absent, held-for-retry ledgers zero) are what make that
    /// degradation observable. Do not weaken any of them.
    function test_Regression_TrancheCreditReachesRealTransmuter() public {
        // [STEP 1: open a CDP position against the REAL collateral denom.]
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, COLLATERAL_AMT));
        cdp.increaseDebt(pid, ATOM, BORROW_AMT);
        vm.stopPrank();

        // [STEP 2: warp + accrue. `_accruePosition` books the interest on
        //  the position AND on `Debt.basket.pending_revenue` off the SAME
        //  figure (Rust rates.rs:1280/:1282) via `recordAccruedInterest`.]
        vm.warp(block.timestamp + ACCRUAL_PERIOD);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        cdp.accrue(ALICE, ids);

        uint256 pendingAfterAccrue = _pendingRevenue();
        assertGt(pendingAfterAccrue, 0, "accrual must book interest on Debt.basket.pending_revenue");

        // [STEP 3: the borrower repays. Principal is BURNED; the interest
        //  slice is forwarded to the RevenueDistributor as REAL CDT and
        //  attributed per collateral denom (Cdp._collectInterestRevenue ->
        //  _attributeRevenueByCollateral -> recordRevenue). Revenue is
        //  COLLECTED, never minted — Rust never mints for revenue
        //  (contract.rs:441-452).
        //  CDT SUPPLY CONSERVATION baseline is taken HERE, before any of the
        //  burn/forward/distribute machinery runs.]
        uint256 cdtSupplyBefore = cdt.totalSupply();

        uint256 fullDebt = cdp.positionDebt(pid);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, ATOM);

        // [STEP 4: revenue landed, keyed on the REAL denom, and the basket
        //  ledger was drawn down by exactly what was collected.]
        uint256 epochRevenue = revdist.epochRevenueAccumulation(ATOM);
        // NB: this single assertion is also the guard on `Cdp`'s
        // `InterestRevenueForwardFailed` silent-degradation path. The interest
        // forward is wrapped in try/catch so a broken revenue sink can never
        // block a repayment — but on failure the catch BURNS the interest and
        // never calls `recordRevenue`, so the accumulator would be exactly
        // zero here. A state assertion covers it more directly than scanning
        // for the event, and cannot drift if the event is renamed.
        assertGt(epochRevenue, 0, "epochRevenueAccumulation[ATOM] must be positive after repay");
        assertEq(
            revdist.epochRevenueAccumulation(bytes32("CDT")),
            0,
            "revenue must NOT be keyed under the non-collateral bytes32(\"CDT\") sentinel"
        );
        assertLt(
            _pendingRevenue(),
            pendingAfterAccrue,
            "Debt.basket.pending_revenue must decrease when interest is collected (settleRevenue)"
        );
        assertEq(
            cdt.balanceOf(address(revdist)),
            epochRevenue,
            "the distributor must physically HOLD the recorded revenue (collected, not minted)"
        );

        // [STEP 5: snapshot every sink, then distribute.]
        (, uint256 juniorBefore) = transmuter.trancheStates(ATOM, true);
        (, uint256 seniorBefore) = transmuter.trancheStates(ATOM, false);
        uint256 discoPoolBefore = disco.revenuePoolOf(ATOM);

        vm.recordLogs();
        revdist.distribute(ATOM);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // =============================================================
        // [STEP 6: CORE ASSERTIONS — these are what would have caught the
        //  original bug. Each is independently bypassable; together they
        //  are not.]
        // =============================================================

        // 6a. The junior tranche of the REAL Transmuter actually grew.
        //     Under the shipped bug this was flat forever: `addRevenue`
        //     never existed on the mock's side of the wire.
        (, uint256 juniorAfter) = transmuter.trancheStates(ATOM, true);
        assertGt(
            juniorAfter,
            juniorBefore,
            "junior tranche total_staked did NOT increase - RevDist->Transmuter.addRevenue(junior) is broken"
        );

        // 6b. The senior tranche of the REAL Transmuter actually grew.
        (, uint256 seniorAfter) = transmuter.trancheStates(ATOM, false);
        assertGt(
            seniorAfter,
            seniorBefore,
            "senior tranche total_staked did NOT increase - RevDist->Transmuter.addRevenue(senior) is broken"
        );

        // 6c. The LtvDisco revenue pool actually grew.
        assertGt(
            disco.revenuePoolOf(ATOM),
            discoPoolBefore,
            "LtvDisco revenuePoolOf[ATOM] did NOT increase - RevDist->LtvDisco.addExcessYield is broken"
        );

        // 6d. NONE of the silent-degradation events fired. The distributor
        //     catches sink reverts and emits a diagnostic instead, so a
        //     signature drift shows up HERE, not as a revert. Using
        //     `.selector` (not a hand-written string hash) means renaming
        //     any of these events breaks the build rather than the guard.
        _assertNoLog(logs, RevenueDistributor.TrancheCreditFailed.selector, "TrancheCreditFailed");
        _assertNoLog(logs, RevenueDistributor.DiscoCreditFailed.selector, "DiscoCreditFailed");
        _assertNoLog(logs, RevenueDistributor.TodoJuniorCreditUnset.selector, "TodoJuniorCreditUnset");
        _assertNoLog(logs, RevenueDistributor.TodoSeniorCreditUnset.selector, "TodoSeniorCreditUnset");
        _assertNoLog(logs, RevenueDistributor.TodoDiscoUnset.selector, "TodoDiscoUnset");
        _assertNoLog(logs, RevenueDistributor.TodoTransmuterUnset.selector, "TodoTransmuterUnset");

        // 6e. Nothing was parked for retry. `flushHeld` exists as a
        //     resilience valve; if ANY of these is non-zero the credit did
        //     not land and the CDT is stranded in the distributor.
        assertEq(
            revdist.heldTransmuterJuniorFor(ATOM), 0, "junior revenue was PARKED for retry - the credit did not land"
        );
        assertEq(
            revdist.heldTransmuterSeniorFor(ATOM), 0, "senior revenue was PARKED for retry - the credit did not land"
        );
        assertEq(revdist.heldDiscoFor(ATOM), 0, "disco revenue was PARKED for retry - the credit did not land");

        // [STEP 7: the epoch accumulator was drained by `distribute`.]
        assertEq(revdist.epochRevenueAccumulation(ATOM), 0, "epoch accumulator must be zeroed by distribute()");

        // =============================================================
        // [STEP 8: CDT SUPPLY CONSERVATION across repay + distribute.
        //  No such invariant existed anywhere in the repo, and its absence
        //  is what let the mint-vs-burn mismatch hide: the deleted
        //  `Debt.takeRevenue()` MINTED revenue into existence, so total
        //  supply grew every distribution while the sinks stayed empty.
        //  In the collected-revenue model the only supply movement across
        //  this flow is the principal BURN, so supply must never rise.]
        // =============================================================
        uint256 cdtSupplyAfter = cdt.totalSupply();
        assertLe(
            cdtSupplyAfter,
            cdtSupplyBefore,
            "CDT SUPPLY INCREASED across repay+distribute - revenue is being MINTED, not collected"
        );
        // Stronger form: the decrease is EXACTLY the burned principal. The
        // interest slice is moved, never created or destroyed.
        assertEq(
            cdtSupplyBefore - cdtSupplyAfter,
            fullDebt - epochRevenue,
            "supply delta must equal the burned principal exactly (interest is moved, not minted/burned)"
        );

        // [STEP 9: value conservation across the split. Reserve ratio is 0
        //  and the founder skim is disabled, so the three sinks between
        //  them received the entire epoch. This is the assertion that
        //  proves no leg was silently swallowed.]
        uint256 juniorDelta = juniorAfter - juniorBefore;
        uint256 seniorDelta = seniorAfter - seniorBefore;
        uint256 discoDelta = disco.revenuePoolOf(ATOM) - discoPoolBefore;
        assertEq(
            juniorDelta + seniorDelta + discoDelta,
            epochRevenue,
            "junior + senior + disco must account for 100% of the epoch revenue"
        );
        assertEq(cdt.balanceOf(address(revdist)), 0, "no CDT may be left stranded in the distributor");
    }

    // =================================================================
    // T-residue item 4 — the `distribute_revenue == false` branch.
    // =================================================================

    /// @notice REGRESSION: when `Debt.basket.distribute_revenue == false`,
    ///         `Cdp.repay` must BURN the interest slice instead of forwarding
    ///         it to the RevenueDistributor — the mirror of Rust's
    ///         `!distribute_revenue` arm of `credit_burn_rev_msg`. Every other
    ///         fixture in the repo runs this flag TRUE (see setUp
    ///         `distribute_revenue: true`), so the false arm had ZERO coverage.
    ///
    ///         Asserted against REAL token movement, never a return value:
    ///           (1) CDT total supply falls by the FULL repayment — principal
    ///               AND interest are both burned (contrast the headline test,
    ///               where supply falls by `fullDebt - epochRevenue` because
    ///               the interest is MOVED to the distributor, not burned);
    ///           (2) `epochRevenueAccumulation` stays ZERO and the distributor
    ///               holds no CDT — nothing was forwarded;
    ///           (3) `Debt.basket.pending_revenue` is STILL drawn down, because
    ///               `settleRevenue` runs after the burn-or-forward branch
    ///               regardless of the flag.
    function test_DistributeRevenueFalse_burnsInterestSlice() public {
        // Flip the flag via the REAL governance timelock path.
        this.flipDistributeRevenueFalse();
        (,,,,,, bool distribute) = debt.basket();
        assertFalse(distribute, "governance flip must set distribute_revenue = false");

        // Open a position and accrue a year of interest.
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(ATOM, COLLATERAL_AMT));
        cdp.increaseDebt(pid, ATOM, BORROW_AMT);
        vm.stopPrank();

        vm.warp(block.timestamp + ACCRUAL_PERIOD);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        cdp.accrue(ALICE, ids);

        uint256 pendingAfterAccrue = _pendingRevenue();
        assertGt(pendingAfterAccrue, 0, "accrual must book interest on Debt.basket.pending_revenue");

        // Full repay: principal + interest, all pulled from ALICE.
        uint256 cdtSupplyBefore = cdt.totalSupply();
        uint256 fullDebt = cdp.positionDebt(pid);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, ATOM);

        // (1) Interest was BURNED, not forwarded: supply drops by the FULL debt
        //     (principal portion + interest slice both burned).
        assertEq(
            cdtSupplyBefore - cdt.totalSupply(),
            fullDebt,
            "false branch: CDT supply must fall by principal+interest (both burned)"
        );

        // (2) Nothing reached the RevenueDistributor.
        assertEq(
            revdist.epochRevenueAccumulation(ATOM),
            0,
            "false branch: no interest may be forwarded to the RevenueDistributor"
        );
        assertEq(
            cdt.balanceOf(address(revdist)),
            0,
            "false branch: the distributor must physically hold no CDT"
        );

        // (3) settleRevenue still drew the ledger down — full repay clears it.
        assertLt(
            _pendingRevenue(),
            pendingAfterAccrue,
            "false branch: pending_revenue must still be drawn down by settleRevenue"
        );
        assertEq(_pendingRevenue(), 0, "false branch: full repay must settle all pending_revenue");
    }

    // =================================================================
    // Guard: prove the collateral-denom gate is real, not decorative.
    // =================================================================

    /// @notice The Transmuter REJECTS revenue keyed on a non-collateral
    ///         asset. This is `_requireValidCollateralAsset`
    ///         (Transmuter.sol:3093, Rust contract.rs:1652-1673) — the gate
    ///         that made the old `distribute(bytes32("CDT"))` path
    ///         undeliverable. Pinning it here documents WHY the denom used
    ///         above must be a registered collateral.
    function test_TransmuterRejectsNonCollateralRevenueKey() public {
        vm.startPrank(OWNER);
        cdt.mint(STAKER, 1e18);
        vm.stopPrank();

        vm.startPrank(STAKER);
        cdt.approve(address(transmuter), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidCollateralAsset.selector, bytes32("CDT")));
        transmuter.addRevenue(bytes32("CDT"), true, 1e18);
        vm.stopPrank();

        assertTrue(collateral.isValidCollateral(ATOM), "ATOM must be a registered collateral");
        assertFalse(collateral.isValidCollateral(bytes32("CDT")), "bytes32(\"CDT\") must NOT be a collateral");
    }

    /// @notice The LtvDisco leg REJECTS revenue for an asset with no
    ///         claimants (`assetTotalVT == 0`). Before the fix this leg had
    ///         no validation at all and silently, irrecoverably booked the
    ///         entire disco share under a key no depositor held VT against.
    function test_DiscoRejectsRevenueWithNoClaimants() public {
        // ATOM has claimants; a fresh denom does not.
        assertEq(disco.assetTotalVT(bytes32("NOPE")), 0, "precondition: unknown asset has no VT");

        vm.prank(address(revdist));
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.NoClaimantsForAsset.selector, bytes32("NOPE")));
        disco.addExcessYield(bytes32("NOPE"), 1e18);
    }

    // =================================================================
    // ZERO-COLLATERAL INTEREST ATTRIBUTION
    //
    // `Cdp._attributeRevenueByCollateral` weights the interest slice by
    // collateral value. A position that has been stripped of ALL collateral
    // has nothing to weight against, so the pre-fix code gated the whole
    // forward on `p.collateral_assets.length > 0` and fell through to BURNING
    // the interest. The fix falls back to `p.borrowAsset` — the registered
    // collateral denom the debt was underwritten against — and only burns when
    // even that key is absent.
    //
    // REACHING THE STATE (read this before changing the setup):
    //   `Cdp.liquidate` CANNOT produce it. Its final step runs
    //   `_assertPositionSolventPostOp` on any position the cascade left open
    //   (Cdp.sol:2206), and zero collateral + residual debt is by definition
    //   insolvent — the whole liquidation would revert. The one production
    //   path that deliberately leaves an OPEN position with debt and no
    //   collateral is the USDC-blacklist auction settlement,
    //   `Cdp.extractFrozenCollateral` (nee extractFrozenUsdc) (Cdp.sol:3495-3497 documents exactly this:
    //   "The position may be left insolvent (residual debt after USDC
    //   removal) — that is intentional"). So that is the cascade driven here.
    // =================================================================

    /// @dev Split out of `enableUsdcCollateral` purely to keep the Yul stack
    ///      in bounds (`via_ir` is on repo-wide).
    function _deployUsdcDoubles() internal {
        usdcToken = new MockFiatToken("USD Coin", "USDC");
        usdcCustodyImpl = new PositionCustody();
    }

    /// @notice Onboard USDC as a REAL registered collateral + custodied denom.
    /// @dev    Deliberately NOT in `setUp` — the headline test above must keep
    ///         running against the exact fixture it always has.
    ///         `addAssetAtInstantiate` is the owner-callable runtime add with
    ///         no onboarding window, so USDC is instantly valid
    ///         (`isValidCollateral == true`).
    /// @dev PUBLIC + invoked as `this.enableUsdcCollateral()` on purpose. As an
    ///      `internal` helper the optimiser inlines it (and `_deployUsdcDoubles`)
    ///      all the way into each test body, and the resulting frame is exactly
    ///      one slot over the `via_ir` stack limit. An external self-call cannot
    ///      be inlined, so it keeps its own frame. Behaviourally identical: the
    ///      call executes at this same address, so the `vm.prank`s still apply.
    function enableUsdcCollateral() public {
        oracle.setPrice(USDC, 1e18);
        _deployUsdcDoubles();

        Collateral.AssetParams memory ap;
        ap.denom = USDC;
        ap.temp_ltv = 9e17;
        ap.max_threshold_to_delay = 5e16;
        ap.oracle_source = address(oracle);
        ap.enabled = true;
        ap.onboarding_window_end = 0;

        vm.startPrank(OWNER);
        collateral.addAssetAtInstantiate(ap);
        cdp.registerSupplyCap(USDC, type(uint128).max);
        cdp.setAssetToken(USDC, address(usdcToken));
        cdp.setUsdcCustodyImpl(address(usdcCustodyImpl));
        // CUSTODY IS DEFAULT-ON (owner ruling 2026-09-18) — the USDC wire
        // above is all it takes; no registration call exists any more.
        vm.stopPrank();

        usdcToken.mint(ALICE, USDC_COLLATERAL_AMT);
        assertTrue(collateral.isValidCollateral(USDC), "USDC must be a registered collateral denom");
    }

    /// @notice Drive a REAL cascade to the target state: an OPEN position that
    ///         owes debt and holds ZERO collateral assets.
    /// @return pid the position id, whose `borrowAsset` is USDC.
    /// @dev PUBLIC + invoked as `this.seizeAllCollateral()` on purpose — see
    ///      the note on `enableUsdcCollateral`. Inlined into a test body the
    ///      combined frame is one slot over the `via_ir` stack limit; an
    ///      external self-call keeps its own frame and is behaviourally
    ///      identical (same address, so the `vm.prank`s still apply).
    function seizeAllCollateral() public returns (uint256 pid) {
        this.enableUsdcCollateral();

        // [STEP S-1: Alice opens a USDC-ONLY position. A position must exist
        //  before its custody clone can be minted, so it is seeded with dust
        //  ATOM which is withdrawn again immediately — the same two-step flow
        //  test/UsdcBlacklistAuction.t.sol:_openUsdcPosition uses.]
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(ATOM, 1e18));
        usdcToken.approve(address(cdp), type(uint256).max);
        cdp.deposit(pid, ALICE, _funds(USDC, USDC_COLLATERAL_AMT));
        address clone = cdp.usdcCustodyOf(pid);
        cdp.withdraw(pid, _funds(ATOM, 1e18));
        // [STEP S-2: borrow AGAINST USDC — this is what sets `p.borrowAsset`,
        //  the attribution key the fix falls back to.]
        cdp.increaseDebt(pid, USDC, USDC_BORROW_AMT);
        vm.stopPrank();

        assertEq(_collateralLen(pid), 1, "setup: the position must hold USDC and nothing else");

        // [STEP S-3: accrue a year of interest while the position is healthy.]
        vm.warp(block.timestamp + ACCRUAL_PERIOD);
        uint256[] memory ids = new uint256[](1);
        ids[0] = pid;
        cdp.accrue(ALICE, ids);

        // [STEP S-4: Circle blacklists THIS position's custody clone. The
        //  collateral is now unseizable by the LiquidationEngine and is
        //  resolved by the blacklist auction instead.]
        usdcToken.blacklist(clone);
        assertTrue(cdp.isUsdcCloneBlacklisted(pid), "setup: the custody clone must read as blacklisted");

        // [STEP S-5: the blacklist auction settles at a deep discount. The REAL
        //  `Cdp.extractFrozenCollateral` (nee extractFrozenUsdc) runs: it repays what the proceeds cover,
        //  removes 100% of the collateral, and deliberately leaves the position
        //  OPEN and insolvent. The caller is the fixture's auction stub — the
        //  same stubbed-counterparty idiom `setUp` already uses for the engine;
        //  every line of CDP-side settlement logic executed here is real.]
        vm.prank(OWNER);
        cdt.mint(AUCTION_STUB, BLACKLIST_AUCTION_PROCEEDS);
        vm.prank(AUCTION_STUB);
        cdt.approve(address(cdp), type(uint256).max);
        vm.prank(AUCTION_STUB);
        cdp.extractFrozenCollateral(pid, BUYER, BLACKLIST_AUCTION_PROCEEDS, ALICE);

        // [STEP S-6: the state under test — debt outstanding, NO collateral.]
        assertEq(_collateralLen(pid), 0, "the seizure must have taken 100% of the collateral");
        assertGt(cdp.positionDebt(pid), 0, "the stripped position must still owe debt");
    }

    /// @dev Tuple reads kept in their own frames — `Cdp.position` returns six
    ///      values and destructuring it inline inside the test bodies blows the
    ///      Yul stack (`via_ir` is on repo-wide).
    function _collateralLen(uint256 pid) internal view returns (uint256 n) {
        (,,,, n,) = cdp.position(pid);
    }

    function _pendingInterestOf(uint256 pid) internal view returns (uint256 i) {
        (,, i,,,) = cdp.position(pid);
    }

    /// @notice Accrue on the now-uncollateralised position and return its
    ///         total debt.
    /// @dev    `cdp.accrue` cannot be used here: it asserts post-op solvency
    ///         per position (Cdp.sol:2592) and a zero-collateral debtor is
    ///         insolvent by construction. `accrueAndReadDebt` is the engine's
    ///         accrual entrypoint and carries no such assertion; `repay` itself
    ///         accrues the same way before the solvency check that only runs
    ///         once the debt is gone.
    function _accrueUncollateralised(uint256 pid) internal returns (uint256 fullDebt) {
        vm.prank(ENGINE_STUB);
        (fullDebt,,,) = cdp.accrueAndReadDebt(pid, ALICE);
    }

    /// @notice THE REGRESSION: interest owed by a position whose collateral was
    ///         100% seized still reaches the RevenueDistributor, keyed on the
    ///         position's `borrowAsset`, instead of being burned.
    ///
    /// FAIL-FIRST: with the pre-fix gate restored (`_collectInterestRevenue`
    /// forwarding only when `p.collateral_assets.length > 0`) the interest slice
    /// is burned, so `epochRevenueAccumulation[USDC]` stays 0 and the
    /// distributor holds nothing. Do not weaken either assertion.
    ///
    /// The CDT-supply half of the proof lives in
    /// `test_Regression_ZeroCollateralInterestSupplyConservation` — split into
    /// two test functions purely because one frame holding both sets of
    /// locals exceeds the `via_ir` stack limit.
    function test_Regression_ZeroCollateralInterestIsAttributedNotBurned() public {
        // [STEP 1: reach the state through the real seizure cascade.]
        uint256 pid = this.seizeAllCollateral();

        // [STEP 2: a stripped position keeps accruing REAL interest — segment
        //  interest is driven by the stored per-segment rate, not by collateral
        //  weight, so a year later there is a genuine interest slice to route.]
        vm.warp(block.timestamp + ACCRUAL_PERIOD);
        uint256 fullDebt = _accrueUncollateralised(pid);
        uint256 interestDue = _pendingInterestOf(pid);
        assertGt(interestDue, 0, "an uncollateralised debtor must still accrue interest to attribute");
        assertGt(fullDebt, interestDue, "sanity: the repayment must contain principal as well");
        assertEq(revdist.epochRevenueAccumulation(USDC), 0, "baseline: no USDC revenue recorded yet");

        // [STEP 3: the owner repays voluntarily.]
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, USDC);

        // [STEP 4: the ENTIRE interest slice was recorded under `borrowAsset`.]
        assertEq(
            revdist.epochRevenueAccumulation(USDC),
            interestDue,
            "interest must be recorded under the borrowAsset denom - it was burned instead"
        );
        // [STEP 5: and the distributor PHYSICALLY holds it. `recordRevenue` is a
        //  bare accumulator, so the balance is what proves the CDT moved.]
        assertEq(
            cdt.balanceOf(address(revdist)),
            interestDue,
            "the distributor must physically HOLD the forwarded interest"
        );
        assertEq(cdp.positionDebt(pid), 0, "the voluntary repayment must clear the debt");
    }

    /// @notice Same cascade, second half of the proof: the CDT supply falls by
    ///         the burned PRINCIPAL ONLY. Under the pre-fix gate the interest is
    ///         burned too and the delta is the FULL repayment — an assertion no
    ///         bookkeeping trick can satisfy.
    function test_Regression_ZeroCollateralInterestSupplyConservation() public {
        uint256 pid = this.seizeAllCollateral();

        vm.warp(block.timestamp + ACCRUAL_PERIOD);
        uint256 fullDebt = _accrueUncollateralised(pid);
        uint256 interestDue = _pendingInterestOf(pid);
        uint256 supplyBefore = cdt.totalSupply();

        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, USDC);

        assertEq(
            supplyBefore - cdt.totalSupply(),
            fullDebt - interestDue,
            "CDT supply must fall by the burned PRINCIPAL only - the interest was BURNED"
        );
        assertEq(revdist.epochRevenueAccumulation(ATOM), 0, "interest must NOT be attributed to another denom");
    }

    /// @notice LAST RESORT / LIVENESS: with no collateral AND no `borrowAsset`
    ///         there is no valid attribution key, so `_attributeRevenueByCollateral`
    ///         reverts `NoAttributionKey`; the try/catch in
    ///         `_collectInterestRevenue` must swallow it, BURN the interest and
    ///         let the repayment succeed. A borrower who cannot repay gets
    ///         liquidated, so a hard revert here is far worse than losing one
    ///         epoch's attribution.
    ///
    /// @dev    STORAGE MANIPULATION — DISCLOSED AND DELIBERATE. `p.borrowAsset`
    ///         is written ONLY by `increaseDebt` (Cdp.sol:1418, :1595) and is
    ///         never cleared anywhere, so a debt-bearing position with a zero
    ///         `borrowAsset` is NOT reachable through any real code path. The
    ///         zero-collateral half of the state is still produced by the real
    ///         cascade in `seizeAllCollateral`; only the key is zeroed by
    ///         `vm.store`. Weaker evidence than the regression tests above, and
    ///         scoped to the liveness claim alone.
    function test_ZeroCollateral_NoAttributionKey_BurnsInterestAndRepayStillSucceeds() public {
        // [STEP 1: same real cascade — debt outstanding, zero collateral.]
        uint256 pid = this.seizeAllCollateral();

        // [STEP 2: erase the fallback attribution key (see @dev above).]
        _clearBorrowAssetViaStorage(pid);

        // [STEP 3: accrue a fresh interest slice on the stripped position.]
        vm.warp(block.timestamp + ACCRUAL_PERIOD);
        uint256 fullDebt = _accrueUncollateralised(pid);
        uint256 supplyBefore = cdt.totalSupply();
        assertGt(_pendingInterestOf(pid), 0, "there must be a real interest slice for the burn path to consume");

        // [STEP 4: LIVENESS — the repay MUST NOT revert.]
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, USDC);

        assertEq(cdp.positionDebt(pid), 0, "LIVENESS: the repayment must still clear the debt");

        // [STEP 5: the interest was BURNED, and the atomic forward rolled back
        //  so no CDT is stranded at the distributor.]
        assertEq(revdist.epochRevenueAccumulation(USDC), 0, "no attribution key means NOTHING may be recorded");
        assertEq(cdt.balanceOf(address(revdist)), 0, "the forward must roll back - no CDT stranded at the sink");
        assertEq(
            supplyBefore - cdt.totalSupply(),
            fullDebt,
            "the WHOLE repayment (principal + interest) must be burned on the last-resort path"
        );
    }

    /// @dev Locate the `_positions[pid]` struct base slot. DISCOVERED at
    ///      runtime (match `position_id` and `owner` in the first two struct
    ///      words) rather than hard-coded, so a storage-layout change fails
    ///      loudly instead of silently turning the caller into a no-op.
    ///      PUBLIC + called via `this.` so it keeps its own frame (`via_ir`
    ///      stack limit) — see the note on `enableUsdcCollateral`.
    function positionStructSlot(uint256 pid) public view returns (uint256 base) {
        for (uint256 s = 0; s < 512; ++s) {
            bytes32 candidate = keccak256(abi.encode(pid, s));
            if (vm.load(address(cdp), candidate) != bytes32(pid)) continue;
            bytes32 ownerWord = vm.load(address(cdp), bytes32(uint256(candidate) + 1));
            if (address(uint160(uint256(ownerWord))) == ALICE) return uint256(candidate);
        }
        revert("could not locate Cdp._positions storage slot");
    }

    /// @dev Zero `_positions[pid].borrowAsset` by direct storage write. The
    ///      field offset is VERIFIED to currently hold USDC before it is
    ///      overwritten, so a `StoredPosition` layout change is a loud failure.
    ///      StoredPosition field order (Cdp.sol:340-363): 0 position_id,
    ///      1 owner, 2 collateral_assets, 3 rate_segments, 4 peg_rate_segments,
    ///      5 pending_interest, 6 total_interest_accrued, 7 exists,
    ///      8 borrowAsset.
    function _clearBorrowAssetViaStorage(uint256 pid) internal {
        bytes32 slot = bytes32(this.positionStructSlot(pid) + 8);
        assertEq(vm.load(address(cdp), slot), USDC, "StoredPosition layout drifted: slot+8 is not borrowAsset");
        vm.store(address(cdp), slot, bytes32(0));
    }
}
