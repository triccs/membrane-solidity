// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Cdp, IOracleMin} from "../contracts/Cdp.sol";
import {CdpInternal} from "../contracts/lib/CdpInternal.sol";
import {Collateral, IDiscoOracle} from "../contracts/Collateral.sol";
import {Debt} from "../contracts/Debt.sol";
import {SystemDiscounts} from "../contracts/SystemDiscounts.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
import {Auction} from "../contracts/Auction.sol";
import {LtvDisco} from "../contracts/LtvDisco.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {CapController} from "../contracts/CapController.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {FounderRevenue} from "../contracts/FounderRevenue.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";

/// External-dependency double for the price oracle (Chainlink/Pyth stand-in),
/// mirrors test/RealWiringFixture.sol::RW_Oracle.
contract ACW_Oracle is IOracleMin {
    mapping(bytes32 => uint256) public prices;
    bool public safe = true;

    function setPrice(bytes32 a, uint256 p) external {
        prices[a] = p;
    }

    function setSafe(bool s) external {
        safe = s;
    }

    function getPrice(bytes32 a) external view returns (uint256, uint256) {
        return (prices[a], block.timestamp);
    }

    function isPriceSafe(bytes32) external view returns (bool) {
        return safe;
    }
}

/// @title  AutonomousCollateralWiring
/// @notice Proves that an asset onboarded AUTONOMOUSLY via
///         `LtvDisco.bootstrapAssetIfNeeded` self-wires ALL THREE cross-organ
///         targets (Cdp.setAssetToken, LiqQueue.addQueue,
///         LiquidationEngine.setCollateralToken) in the SAME transaction
///         (STEP BA-7), and that it does so PERMISSIONLESSLY and POST-RENOUNCE
///         (owner == address(0) on Cdp / LiqQueue / LiquidationEngine).
///
///         This is a self-contained harness (NOT extending RealWiringFixture)
///         because the two required deltas cannot be applied on top of that
///         fixture's already-consumed one-shot `disco.initialize`:
///           (delta 1) `disco.initialize` must pass `address(collateral)` for
///                     `collateralStream1` so `_bootstrapAsset.maybeOnboard`
///                     registers the asset on the SAME Collateral organ Cdp
///                     consults;
///           (delta 2) a real LiqQueue + LiquidationEscrow are deployed and
///                     mutually wired (RealWiringFixture omits them).
/// Real-organ fixture shared with test/AssetTokenDenomInjectivity.t.sol —
/// `setUp` is virtual so a derived suite can sequence its own listings.
abstract contract AutonomousCollateralWiringFixture is Test {
    // ---- real in-repo organs ----
    MembraneToken internal cdt;
    MembraneToken internal mbrn;
    MembraneToken internal usdc;
    Collateral internal collateral;
    Debt internal debt;
    Cdp internal cdp;
    SystemDiscounts internal discounts;
    Auction internal auction;
    LiquidationEngine internal engine;
    LtvDisco internal disco;
    Transmuter internal transmuter;
    CapController internal capController;
    RevenueDistributor internal revdist;
    FounderRevenue internal founderRevenue;
    LiqQueue internal liqQueue;
    LiquidationEscrow internal liqEscrow;

    // ---- external double ----
    ACW_Oracle internal oracle;

    // ---- actors ----
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant FOUNDER = address(0xF04D);
    /// A random EOA with NO privileges — used to fire the permissionless
    /// bootstrap trigger and to probe the auth gates post-renounce.
    address internal constant RANDO = address(0xDEAD);

    // ---- denoms ----
    bytes32 internal constant CDT_DENOM = bytes32("CDT");

    // Split used by DeployFullSystem.s.sol:241-243.
    uint256 internal constant DISCO_RATIO = 20e16;
    uint256 internal constant JUNIOR_RATIO = 64e16;
    uint256 internal constant SENIOR_RATIO = 16e16;
    uint256 internal constant RESERVE_RATIO = 0;

    // ---- the autonomous asset (denom == token address, the trust anchor) ----
    MembraneToken internal newAsset;
    bytes32 internal newDenom;

    function setUp() public virtual {
        _deployRealSystem();

        // ---------------- the autonomous asset ----------------
        // TRUST ANCHOR: for an autonomous asset the denom IS the token address.
        newAsset = new MembraneToken("New Asset", "NEW", OWNER);
        newDenom = bytes32(uint256(uint160(address(newAsset))));

        oracle.setPrice(newDenom, 1e18); // $1 so the CDP solvency gate has a price

        vm.startPrank(OWNER);
        newAsset.grantRole(newAsset.MINTER_ROLE(), OWNER);
        newAsset.mint(ALICE, 1000e18);
        vm.stopPrank();

        vm.prank(ALICE);
        newAsset.approve(address(cdp), type(uint256).max);

        // ---------------- prove POST-RENOUNCE ----------------
        // Ownership on all three self-wired organs is renounced BEFORE the
        // bootstrap fires, so the self-wire cannot rely on owner auth.
        vm.startPrank(OWNER);
        cdp.renounceOwnership();
        liqQueue.renounceOwnership();
        engine.renounceOwnership();
        vm.stopPrank();

        // ---------------- fire the permissionless bootstrap ----------------
        // Called from RANDO (not owner, not disco) — this single call proves
        // both permissionless-ness and post-renounce operability. Tests 1-4
        // observe its result.
        vm.prank(RANDO);
        disco.bootstrapAssetIfNeeded(newDenom);
    }

    function _deployRealSystem() internal {
        // ---------------- tokens ----------------
        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        mbrn = new MembraneToken("Membrane MBRN", "MBRN", OWNER);
        usdc = new MembraneToken("USD Coin", "USDC", OWNER);

        oracle = new ACW_Oracle();
        oracle.setPrice(CDT_DENOM, 1e18);

        // ---------------- Collateral (real) ----------------
        // EMPTY genesis on purpose: with zero pre-existing out-of-window peers,
        // `LtvDisco.projectedStartingLtv` takes the 0-peer branch and returns
        // the conservative midpoint (MAX_STARTING_LTV / 2 == 20%) for the
        // autonomous asset — giving it positive borrow capacity during the
        // onboarding window (test 2). A genesis WETH peer would instead drive
        // the score-ranked branch to a 0 LTV for a v3Factory==0 harness asset.
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](0);
        collateral = new Collateral(OWNER, GOV, genesis);

        // ---------------- RevenueDistributor (real) ----------------
        founderRevenue = new FounderRevenue(FOUNDER);
        RevenueDistributor.RevenueSplit memory split = RevenueDistributor.RevenueSplit({
            disco_ratio: DISCO_RATIO,
            junior_ratio: JUNIOR_RATIO,
            senior_ratio: SENIOR_RATIO,
            reserve_ratio: RESERVE_RATIO
        });
        revdist = new RevenueDistributor(
            OWNER,
            GOV,
            IERC20(address(cdt)),
            split,
            address(founderRevenue),
            uint64(block.timestamp) + MembraneConstants.FOUNDER_VEST_DURATION_S
        );

        discounts = new SystemDiscounts(OWNER, GOV);

        // ---------------- Debt + Cdp (real, adjacent CREATEs) ----------------
        address predictedCdp = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        Debt.Basket memory basket = Debt.Basket({
            cdt_minted: 0,
            pending_revenue: 0,
            debt_cap: 1_000_000_000e18,
            base_interest_rate: 1e17,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        debt = new Debt(OWNER, GOV, predictedCdp, IERC20(address(cdt)), basket, 1e17);

        Cdp.ConstructorParams memory cp;
        cp.owner = OWNER;
        cp.governance = GOV;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(discounts);
        cp.oracle = address(oracle);
        cp.affiliateFeeMax = 1e16;
        cp.debtMinimum = 1;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 1e17;
        cp.maxAdaptiveRate = 1e18; // R65: the constructor rejects a rate above the hard cap
        cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "ACW: cdp prediction");

        // ---------------- peripheral real organs ----------------
        Auction.Config memory acfg = Auction.Config({
            mbrnDenom: bytes32("MBRN"),
            cdtDenom: CDT_DENOM,
            desiredAsset: bytes32("MBRN"),
            positionsContract: address(cdp),
            stakingContract: address(0),
            twapTimeframeM: 60,
            initialDiscount: 1e16,
            discountIncreaseTimeframeS: 36,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        auction = new Auction(OWNER, GOV, IERC20(address(cdt)), acfg);
        engine = new LiquidationEngine(OWNER, GOV, 8 hours, CDT_DENOM);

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

        // ---------------- Transmuter (real) ----------------
        Transmuter.TConfig memory tcfg = Transmuter.TConfig({
            discounts_contract: address(discounts),
            cdp_contract: address(cdp),
            collateral_contract: address(collateral),
            acquisition_contract: address(0),
            revenue_distributor: address(revdist),
            cdt_denom: CDT_DENOM,
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 1e16,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 2e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        transmuter = new Transmuter(OWNER, GOV, tcfg, IERC20(address(cdt)), IERC20(address(usdc)));
        capController = new CapController(address(transmuter));

        // ---------------- LiqQueue + escrow (mirror DeployFullSystem) ----------------
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(cdp),
            osmosisProxyContract: address(0),
            waitingPeriod: 60,
            bidAsset: IERC20(address(cdt)),
            minimumBid: 5e18,
            maximumWaitingBids: 5000
        });
        liqEscrow = new LiquidationEscrow(IERC20(address(cdt)), OWNER);
        liqQueue = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(liqEscrow));

        // ---------------- roles ----------------
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        cdt.grantRole(cdt.BURNER_ROLE(), address(debt));
        cdt.grantRole(cdt.BURNER_ROLE(), address(revdist));
        cdt.grantRole(cdt.BURNER_ROLE(), address(liqEscrow));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        usdc.grantRole(usdc.MINTER_ROLE(), OWNER);
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER);
        vm.stopPrank();

        // ---------------- wiring (mirrors DeployFullSystem._wire) ----------------
        vm.startPrank(OWNER);
        collateral.initialize(address(0), address(disco));
        debt.initialize(address(auction), address(revdist));

        revdist.initialize(address(cdp), address(0), address(0));
        revdist.setDiscoExcessYield(address(disco));
        revdist.setTransmuter(address(transmuter));

        cdp.initialize(
            address(auction),
            address(engine),
            address(disco),
            address(oracle),
            address(revdist),
            address(transmuter),
            address(transmuter)
        );

        address[] memory quoteTokens = new address[](0);
        disco.initialize(
            address(0), // acquisition
            address(auction),
            address(cdp),
            address(collateral), // <<< DELTA 1: collateralStream1 = the real Collateral organ
            address(0), // emissionsVoting
            address(engine),
            address(0), // oracleStream1
            address(0), // pointsSystem
            quoteTokens,
            address(revdist),
            address(0), // v3Factory
            address(0) // weth
        );

        transmuter.initialize(address(disco), address(capController));

        cdp.setTransmuterForPeg(address(transmuter));

        // Engine init flips `_initialized` (needed for renounceOwnership) and
        // mirrors DeployFullSystem.s.sol:620-627.
        engine.initialize(
            address(cdp), // badDebtSink
            address(0), // debtAuction
            address(cdp), // feeExtractor
            address(liqQueue),
            address(cdp), // positionView
            address(transmuter) // transmuterAssign
        );

        // DELTA 2: mutually wire escrow<->queue and init the queue.
        liqEscrow.setQueue(address(liqQueue));
        liqQueue.initialize(address(engine));

        // ---------------- the THREE self-wire AUTHORIZATION calls ----------------
        disco.setLiqQueueContract(address(liqQueue));
        liqQueue.setLtvDiscoContract(address(disco));
        engine.setLtvDiscoContract(address(disco));
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    /// @notice Seed a junior Transmuter tranche for `asset` so the §4
    ///         onboarding-window borrow cap (`Collateral.requireBorrowAllowed`,
    ///         which caps borrows at `trancheTotalStaked(asset)`) is non-zero.
    ///         Mirrors RealWiringFixture._seedTranche.
    function _seedJuniorTranche(bytes32 asset, uint256 amount) internal {
        address seeder = address(0x5EED);
        // CDT deposits are closed until the CapController opens them (Q295):
        // the lender deposits USDC and a peg borrow supplies the CDT.
        vm.startPrank(OWNER);
        usdc.mint(seeder, amount);
        cdt.mint(address(cdp), amount);
        vm.stopPrank();
        vm.startPrank(seeder);
        usdc.approve(address(transmuter), amount);
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = asset;
        juniors[0] = true;
        amounts[0] = amount;
        transmuter.enterVault(seeder, 0, amount, assets, juniors, amounts, bytes32(0));
        vm.stopPrank();
        vm.startPrank(address(cdp));
        cdt.approve(address(transmuter), amount);
        transmuter.transmute(true, amount, address(0xB0B0));
        vm.stopPrank();
    }

}

contract AutonomousCollateralWiringTest is AutonomousCollateralWiringFixture {
    // =================================================================
    // Test 1 — the bootstrap self-wires all three organs, permissionless
    //          + post-renounce.
    // =================================================================
    function test_AutonomousBootstrap_SelfWiresAllThreeOrgans_PostRenounce() public {
        // Ownership really is renounced on all three self-wired organs.
        assertEq(cdp.owner(), address(0), "cdp not renounced");
        assertEq(liqQueue.owner(), address(0), "liqQueue not renounced");
        assertEq(engine.owner(), address(0), "engine not renounced");

        // (1) Cdp.setAssetToken ran.
        assertEq(address(cdp.assetToken(newDenom)), address(newAsset), "cdp assetToken");

        // (2) LiqQueue.addQueue ran (collateralToken set at addQueue).
        assertEq(address(liqQueue.collateralToken(newDenom)), address(newAsset), "liqQueue collateralToken");

        // (3) LiquidationEngine.setCollateralToken ran.
        assertEq(address(engine.collateralToken(newDenom)), address(newAsset), "engine collateralToken");

        // (4) maybeOnboard registered the asset on the Collateral organ Cdp uses.
        assertTrue(collateral.assetExists(newDenom), "collateral assetExists");
    }

    // =================================================================
    // Test 1b — THE POINT OF DEFAULT-ON CUSTODY (owner ruling 2026-09-18):
    //           an autonomously-onboarded asset is CUSTODIED with no owner
    //           call, because no owner exists any more.
    // =================================================================

    /// @notice PINS: `Cdp.isCustodiedDenom(newDenom)` is true after a REAL
    ///         post-renounce `LtvDisco._bootstrapAsset`, with zero owner
    ///         involvement — `cdp.owner() == address(0)` for the whole test.
    ///         There is NO exemption lever to check the other side of: the
    ///         owner ruled exemptions unnecessary (2026-09-18), so
    ///         `isCustodiedDenom` is the single conjunct
    ///         `assetToken[denom] != address(0)` and custody has zero config
    ///         surface.
    /// @dev    THE DEFECT THIS CLOSES: `isCustodiedDenom` used to be a written
    ///         mapping whose only writer was `Cdp.setCustodiedDenom`
    ///         (`onlyOwner`, and NOT a timelocked config field). After
    ///         `renounceOwnership` there was therefore no path — owner or
    ///         governance — that could ever custody this asset. "All collateral
    ///         custodied" was true for the launch set and false forever after.
    ///
    ///         The mechanism is STEP BA-7 (`contracts/LtvDisco.sol:3141-3162`):
    ///         the bootstrap calls `ICdpSelfWire(cdp).setAssetToken(asset,
    ///         token)`, and `assetToken[denom] != address(0)` is a conjunct of
    ///         the derived predicate. The wire IS the activation.
    ///
    ///         REGRESSION IF: custody returns to an opt-in registry, or the
    ///         `assetToken` conjunct is dropped from `isCustodiedDenom` (which
    ///         would ALSO reintroduce the state the deleted
    ///         `CustodyConfigInvalid` guarded — see
    ///         `test_DefaultOn_UnwiredDenomIsNotCustodied`).
    function test_AutonomousBootstrap_AssetIsCustodiedWithNoOwnerCall() public {
        assertEq(cdp.owner(), address(0), "no owner exists to register anything");

        // BA-7 wired the ERC20, and that alone makes the denom custodied.
        assertEq(address(cdp.assetToken(newDenom)), address(newAsset), "BA-7 wired the token");
        assertTrue(cdp.isCustodiedDenom(newDenom), "autonomous asset is custodied by default");

        // NEGATIVE CONTROL: the predicate is not "always true". A denom BA-7
        // never touched has no wired ERC20 and is therefore not custodied.
        assertFalse(cdp.isCustodiedDenom(bytes32("UNSEEN")), "unwired denom is not custodied");
    }

    /// @notice PINS the REMEDIATION (custody-unmintable) fallback: this fixture
    ///         wires NO clone source — no `setUsdcCustodyImpl`, no
    ///         `Collateral.wireCustody` — yet deposits still work and simply
    ///         stay POOLED.
    /// @dev    Default-on custody made `_reconcileCustody`'s promote branch
    ///         reachable for every wired denom. Without the `_custodyMintable()`
    ///         gate, `_mintOrRecycleClone` would revert `CustodyImplUnset` and
    ///         BRICK deposit / withdraw / close here — a hard revert on the
    ///         capital path caused by the ABSENCE of config. Falling back to
    ///         pooled lands in the sub-floor pooled state, which is already
    ///         specified, tested, freezable and auctionable.
    ///
    ///         Production cannot reach this branch: `_assertConformance` makes
    ///         an unset `cdp.usdcCustodyImpl()` deploy-fatal
    ///         (`script/DeployFullSystem.s.sol`).
    ///
    ///         REGRESSION IF: the gate is removed. Then this test reverts with
    ///         `Cdp.CustodyImplUnset`, and so does every other fixture that
    ///         wires an `assetToken` without a custody impl.
    function test_DefaultOnCustody_NoCloneSource_StaysPooledInsteadOfReverting() public {
        assertEq(cdp.usdcCustodyImpl(), address(0), "fixture wires no clone implementation");
        assertTrue(cdp.isCustodiedDenom(newDenom), "the denom still WANTS custody");

        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(newDenom, 100e18));

        assertEq(cdp.usdcCustodyOf(pid), address(0), "no clone could be minted");
        assertEq(newAsset.balanceOf(address(cdp)), 100e18, "collateral stayed in the shared pool");

        // And the position is still fully operable in the pooled state.
        //
        // AUTONOMOUS_COLLATERAL.md 2 locks CDP withdraws while the asset is
        // inside its 90-day onboarding window (`Collateral.requireWithdrawAllowed`,
        // `contracts/Collateral.sol:437-443`, called from `contracts/Cdp.sol:1593`)
        // — an onboarding rule, wholly independent of custody. `bootstrapAssetIfNeeded`
        // in `setUp` stamped `onboarding_window_end = now + 90 days`, so the exit
        // leg must clear the window exactly as Test 2 below does. `skip` rather
        // than `vm.warp`: via-IR folds `block.timestamp` across warps.
        skip(91 days);

        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(newDenom, 5e18));
        assertEq(newAsset.balanceOf(address(cdp)), 95e18, "pooled withdraw works");
        // Still pooled after the exit: the withdraw came out of the shared
        // pool, not a container, and none was ever minted.
        assertEq(cdp.usdcCustodyOf(pid), address(0), "still no clone after the withdraw");
    }

    // =================================================================
    // Test 2 — a fully-operational asset: deposit, borrow (within the
    //          onboarding-window starting LTV), and partial withdraw.
    // =================================================================
    function test_AutonomousAsset_DepositBorrowWithdraw() public {
        uint256 aliceStart = newAsset.balanceOf(ALICE);

        // Deposit 100 NEW @ $1 = $100 collateral value.
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(newDenom, 100e18));

        // ALICE's token balance dropped by the deposit; the vault holds it.
        assertEq(newAsset.balanceOf(ALICE), aliceStart - 100e18, "deposit debit");
        assertEq(newAsset.balanceOf(address(cdp)), 100e18, "vault credit");

        // Seed a junior tranche so the §4 onboarding-window borrow cap
        // (`trancheTotalStaked(newDenom)`) exceeds the borrow. Without this,
        // ANY in-window borrow reverts BorrowExceedsTrancheCap(_, _, 0).
        _seedJuniorTranche(newDenom, 100e18);

        // Starting LTV during the onboarding window is the 0-peer midpoint
        // (MAX_STARTING_LTV/2 == 20%); borrow LTV sits BORROW_LTV_GAP below.
        // Borrowing 10 CDT is ~10% LTV — solvent AND under the 100-CDT tranche cap.
        uint256 cdtBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, newDenom, 10e18);
        assertEq(cdt.balanceOf(ALICE) - cdtBefore, 10e18, "borrow minted CDT");
        assertEq(cdp.positionDebt(pid), 10e18, "position debt booked");

        // AUTONOMOUS_COLLATERAL.md §2 locks CDP withdraws while the asset is in
        // its 90-day onboarding window — exit the window before the withdraw leg.
        skip(91 days);

        // Partial withdraw that keeps the position solvent ($95 backs $10 debt).
        vm.prank(ALICE);
        cdp.withdraw(pid, _funds(newDenom, 5e18));
        assertEq(newAsset.balanceOf(ALICE), aliceStart - 95e18, "withdraw credit");
        assertEq(newAsset.balanceOf(address(cdp)), 95e18, "vault after withdraw");
    }

    // =================================================================
    // Test 3 — liquidation path is fully wired (smoke; no liquidation run).
    // =================================================================
    function test_AutonomousBootstrap_LiquidationPathSmoke() public {
        // The queue exists (its collateralToken is set at addQueue)...
        assertEq(address(liqQueue.collateralToken(newDenom)), address(newAsset), "queue wired");
        // ...and the engine can resolve the collateral ERC20 for this denom.
        assertEq(address(engine.collateralToken(newDenom)), address(newAsset), "engine wired");
    }

    // =================================================================
    // Test 4 — CREATE-ONCE: a second bootstrap is an idempotent no-op, and
    //          each organ rejects a re-wire of an already-wired denom.
    // =================================================================
    function test_RewireExistingDenom_Reverts() public {
        // A second bootstrap is a cheap no-op (assetBootstrapped guard) and
        // does not disturb any wiring.
        vm.prank(RANDO);
        disco.bootstrapAssetIfNeeded(newDenom);
        assertEq(address(cdp.assetToken(newDenom)), address(newAsset), "cdp unchanged");
        assertEq(address(liqQueue.collateralToken(newDenom)), address(newAsset), "queue unchanged");
        assertEq(address(engine.collateralToken(newDenom)), address(newAsset), "engine unchanged");

        address other = address(0xB0B0BEEF);

        // Directly prove create-once on each organ from the disco identity.
        vm.prank(address(disco));
        vm.expectRevert(abi.encodeWithSelector(Cdp.AssetTokenAlreadyWired.selector, newDenom));
        cdp.setAssetToken(newDenom, other);

        vm.prank(address(disco));
        vm.expectRevert(abi.encodeWithSelector(LiquidationEngine.CollateralTokenAlreadyWired.selector, newDenom));
        engine.setCollateralToken(newDenom, IERC20(other));

        vm.prank(address(disco));
        vm.expectRevert(abi.encodeWithSelector(LiqQueue.DuplicateQueue.selector, newDenom));
        liqQueue.addQueue(newDenom, 30, 1e24, IERC20(other));
    }

    // =================================================================
    // Test 5 — the AUTH gate: a random EOA (not owner, not disco) cannot
    //          self-wire a FRESH (unwired) denom post-renounce.
    // =================================================================
    function test_NonLtvDisco_CannotSelfWire() public {
        bytes32 freshDenom = bytes32("FRESH");
        address tok = address(0xCAFE);

        // Cdp: owner is address(0) post-renounce and caller != disco -> NotOwner.
        vm.prank(RANDO);
        vm.expectRevert();
        cdp.setAssetToken(freshDenom, tok);

        // LiquidationEngine: caller != disco, owner == 0 -> NotOwner.
        vm.prank(RANDO);
        vm.expectRevert();
        engine.setCollateralToken(freshDenom, IERC20(tok));

        // LiqQueue: caller != owner/positions/disco -> NotOwnerOrPositions.
        vm.prank(RANDO);
        vm.expectRevert(LiqQueue.NotOwnerOrPositions.selector);
        liqQueue.addQueue(freshDenom, 30, 1e24, IERC20(tok));
    }
}
