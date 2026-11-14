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
contract Q82MinimalPortProbeTest is Test {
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

    function setUp() public {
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
        cp.liqFee = 1e16;
        cp.affiliateFeeMax = 1e16;
        cp.debtMinimum = 1;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = 1e17;
        cp.maxAdaptiveRate = 2e18;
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
        engine = new LiquidationEngine(OWNER, GOV, 1e16, 8 hours, CDT_DENOM);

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
        collateral.initialize(address(disco), address(disco)); // Q82: production wiring (DeployFullSystem asserts discoOracle == disco)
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
            OWNER, // protocolFeeRecipient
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
        vm.prank(OWNER);
        cdt.mint(seeder, amount);
        vm.startPrank(seeder);
        cdt.approve(address(transmuter), amount);
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = asset;
        juniors[0] = true;
        amounts[0] = amount;
        transmuter.enterVault(seeder, amount, 0, assets, juniors, amounts, bytes32(0));
        vm.stopPrank();
    }


    // Q82 probe 1 (R73): the onboarding borrow cap is checked against a
    // caller-named asset that the position does not hold.
    function test_Q82_BorrowCapChecksCallerNamedAsset() public {
        // Second autonomous asset B. Both A (newDenom) and B are in window.
        MembraneToken bAsset = new MembraneToken("B Asset", "BBB", OWNER);
        bytes32 bDenom = bytes32(uint256(uint160(address(bAsset))));
        oracle.setPrice(bDenom, 1e18);
        vm.prank(RANDO);
        disco.bootstrapAssetIfNeeded(bDenom);
        assertTrue(collateral.isAssetInOnboarding(newDenom), "A in window");
        assertTrue(collateral.isAssetInOnboarding(bDenom), "B in window");

        // Alice deposits only A. A has NO tranche stake: its cap is zero.
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(newDenom, 100e18));

        // Control: naming A reverts on the cap.
        vm.prank(ALICE);
        vm.expectRevert();
        cdp.increaseDebt(pid, newDenom, 10e18);

        // Anyone seeds B's junior tranche. The position holds zero B.
        _seedJuniorTranche(bDenom, 100e18);

        // Bypass: the same borrow, against the same A collateral, naming B.
        uint256 cdtBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        cdp.increaseDebt(pid, bDenom, 10e18);
        assertEq(cdt.balanceOf(ALICE) - cdtBefore, 10e18, "minted against A, counted against B");
        emit log_named_uint("totalBorrowedAgainstAsset[A]", cdp.totalBorrowedAgainstAsset(newDenom));
        emit log_named_uint("totalBorrowedAgainstAsset[B]", cdp.totalBorrowedAgainstAsset(bDenom));
        assertEq(cdp.totalBorrowedAgainstAsset(newDenom), 0, "A ledger untouched");
        assertEq(cdp.totalBorrowedAgainstAsset(bDenom), 10e18, "B ledger charged");

        // Repay names any asset: the B ledger keeps a phantom 10 after a full repay that names A.
        vm.startPrank(ALICE);
        cdt.approve(address(cdp), type(uint256).max);
        cdp.repay(pid, ALICE, 10e18, newDenom);
        vm.stopPrank();
        emit log_named_uint("after repay naming A: ledger[A]", cdp.totalBorrowedAgainstAsset(newDenom));
        emit log_named_uint("after repay naming A: ledger[B]", cdp.totalBorrowedAgainstAsset(bDenom));
        assertEq(cdp.positionDebt(pid), 0, "debt repaid");
        assertEq(cdp.totalBorrowedAgainstAsset(bDenom), 10e18, "phantom debt stays on B");
    }

    // Q82 probe 2 (R57, R70): Disco's reading does not depend on the slot,
    // and an asset past its window reads the 90% cap.
    function test_Q82_DiscoReadingIgnoresSlot_AndJumpsToCap() public {
        uint256 inWindow = collateral.currentMaxLTV(newDenom);
        emit log_named_uint("currentMaxLTV in window", inWindow);

        address staker = address(0x57A4E);
        vm.prank(OWNER);
        mbrn.mint(staker, 2000e18);
        vm.startPrank(staker);
        mbrn.approve(address(disco), type(uint256).max);
        // "slot 50": a staker who wants 50% LTV.
        bytes32 key = disco.submitDeposit(newDenom, 50, 1000e18, staker, address(0));
        vm.stopPrank();
        emit log_named_uint("queryAverageLTV after 1000 MBRN at slot 50", disco.queryAverageLTV(newDenom));

        skip(91 days);
        uint256 afterWindow = collateral.currentMaxLTV(newDenom);
        emit log_named_uint("currentMaxLTV after window", afterWindow);
        assertEq(afterWindow, 9e17, "reads the 90% hard cap");
        assertLt(inWindow, afterWindow, "jump at window end");

        // A higher-LTV move writes nothing.
        vm.prank(staker);
        disco.moveDeposit(key, 90, false);
        assertEq(disco.queryAverageLTV(newDenom), 9e17, "move changes nothing");

        // A second staker at "slot 10" changes nothing either.
        vm.prank(OWNER);
        mbrn.mint(address(0x57A4F), 100000e18);
        vm.startPrank(address(0x57A4F));
        mbrn.approve(address(disco), type(uint256).max);
        disco.submitDeposit(newDenom, 10, 100000e18, address(0x57A4F), address(0));
        vm.stopPrank();
        emit log_named_uint("queryAverageLTV after 100000 MBRN at slot 10", disco.queryAverageLTV(newDenom));
        assertEq(disco.queryAverageLTV(newDenom), 9e17, "100x more stake at slot 10 changes nothing");

        // A lower-LTV intent executes and changes nothing.
        vm.prank(staker);
        uint256 intentId = disco.requestLowerLTVMove(key, newDenom, 90, 20, 1000e18);
        skip(7 days + 1 hours); // fixture ltvSwitchingPeriod is 7 days, window 2 days
        disco.executeLowerLTVMove(intentId);
        assertEq(disco.queryAverageLTV(newDenom), 9e17, "executed lower-LTV move changes nothing");
    }
}
