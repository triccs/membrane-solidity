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

// =====================================================================
// EXTERNAL-dependency doubles ONLY.
//
// The whole point of this fixture is that NO in-repo organ is mocked on
// the revenue path. The two doubles below stand in for things that are
// genuinely outside the repo boundary in production:
//   - RW_Oracle   : Chainlink/Pyth price feeds (contracts/Oracle.sol is a
//                   thin adapter over off-chain feeds we cannot run here).
//   - RW_DiscoLtv : the LTV-average oracle source (`IDiscoOracle`), which
//                   the deploy script wires as `address(0)` anyway
//                   (DeployFullSystem.s.sol:507) — kept here so the
//                   Collateral organ can be driven with live LTVs.
// =====================================================================

contract RW_Oracle is IOracleMin {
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

contract RW_DiscoLtv is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;

    function setLtv(bytes32 a, uint256 v) external {
        ltvs[a] = v;
    }

    function queryAverageLTV(bytes32 a) external view returns (uint256) {
        return ltvs[a];
    }
}

/// @title  RealWiringFixture
/// @notice Stands up the REAL in-repo revenue-path organs, wired exactly the
///         way `script/DeployFullSystem.s.sol` wires them. The model is now
///         COLLECT-on-repay (NOT the old MINT-on-pull): revenue is never
///         minted. `Debt.takeRevenue()` and `Cdp.accrueGlobal()` are deleted;
///         `distribute(bytes32("CDT"))` no longer auto-pulls anything.
///
///           Cdp.increaseDebt / accrue      (real -> real, books interest)
///           Cdp.repay
///             -> burns principal
///             -> forwards the interest slice as REAL CDT to the
///                RevenueDistributor, attributed under the REAL collateral
///                denom via `recordRevenue(WETH, ...)`   (real -> real)
///           RevenueDistributor.distribute(WETH)
///             -> Transmuter.refillLargestFirst / refillSeniorClaim / addRevenue
///                                           (real -> real)   <= SEAM 1
///             -> LtvDisco.addExcessYield    (real -> real)
///             -> FounderRevenue (push)      (real -> real)
///
///         Wiring order mirrors DeployFullSystem `_wire()`:
///           debt.initialize(auction, revdist)                        :510
///           revdist.initialize(cdp, 0, 0)                            :514
///           revdist.setDiscoExcessYield(disco)                       :515
///           revdist.setTransmuter(transmuter)                        :516
///           cdp.initialize(auction, engine, disco, oracle, revdist,
///                          transmuter, transmuter)                   :519
///           disco.initialize(..., revdist, ...)                      :565
///           transmuter.initialize(disco, capController)              :581
///
///         Deliberately NOT deployed: Acquisition, Staking, Governance,
///         PointsSystem, LiqQueue, the curator layer. None of them sit on the
///         `distribute()` value path; leaving them out keeps the fixture
///         readable. Every organ that DOES touch a CDT balance during
///         `distribute()` is the real contract.
abstract contract RealWiringFixture is Test {
    // ---- real in-repo organs ----
    MembraneToken internal cdt;
    MembraneToken internal mbrn;
    MembraneToken internal wethToken;
    /// @dev The Transmuter's paired asset. In production this is real USDC —
    ///      an EXTERNAL token, so a plain ERC20 double is legitimate here.
    ///      NOTE: `DeployFullSystem.s.sol:396` passes `IERC20(address(0))`,
    ///      which disables `transmute` entirely (Transmuter.sol:1682). This
    ///      fixture wires a real paired token so the CDP↔Transmuter peg seam
    ///      is reachable at all — see the finding in the test file.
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

    // ---- external doubles ----
    RW_Oracle internal oracle;
    RW_DiscoLtv internal discoLtv;

    // ---- actors ----
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant FOUNDER = address(0xF04D);

    // ---- denoms ----
    bytes32 internal constant WETH = bytes32("WETH");
    bytes32 internal constant CDT_DENOM = bytes32("CDT");
    /// @dev A denom that is deliberately NOT registered in the real
    ///      `Collateral` organ — used to prove the real `isValidCollateral`
    ///      gate that every `MockCollateral` in the suite fails open on.
    bytes32 internal constant GHOST = bytes32("GHOST");

    uint256 internal constant WETH_LTV = 80e16;
    uint256 internal constant DISPERSAL_WINDOW = 7 days; // MembraneConstants.REVENUE_DISPERSAL_WINDOW_S

    // Split used by DeployFullSystem.s.sol:241-243.
    uint256 internal constant DISCO_RATIO = 20e16;
    uint256 internal constant JUNIOR_RATIO = 64e16;
    uint256 internal constant SENIOR_RATIO = 16e16;
    uint256 internal constant RESERVE_RATIO = 0;

    function setUp() public virtual {
        _deployRealSystem();
    }

    /// @dev Override only the paired token's decimal shape in derived fixtures.
    function _newPairedToken() internal virtual returns (MembraneToken) {
        return new MembraneToken("USD Coin", "USDC", OWNER);
    }

    function _deployRealSystem() internal {
        // ---------------- tokens ----------------
        cdt = new MembraneToken("Membrane CDT", "CDT", OWNER);
        mbrn = new MembraneToken("Membrane MBRN", "MBRN", OWNER);
        wethToken = new MembraneToken("Wrapped Ether", "WETH", OWNER);
        usdc = _newPairedToken();

        oracle = new RW_Oracle();
        oracle.setPrice(WETH, 2000e18);
        oracle.setPrice(CDT_DENOM, 1e18);
        discoLtv = new RW_DiscoLtv();
        discoLtv.setLtv(WETH, WETH_LTV);

        // ---------------- Collateral (real) ----------------
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = WETH;
        genesis[0].temp_ltv = WETH_LTV;
        genesis[0].max_threshold_to_delay = 4e16;
        genesis[0].oracle_source = address(oracle);
        genesis[0].enabled = true;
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
            base_interest_rate: 1e17, // 10%/yr so a short skip accrues visible revenue
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true // forced TRUE at construction (Rust parity)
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
        require(address(cdp) == predictedCdp, "RW: cdp prediction");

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
        // Mirrors DeployFullSystem.s.sol:380-396. `collateral_contract` is the
        // REAL Collateral — that is what makes `_requireValidCollateralAsset`
        // (Transmuter.sol:3093) a live gate instead of a fail-open mock.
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

        // ---------------- roles (DeployFullSystem.s.sol:415-433) ----------------
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        cdt.grantRole(cdt.BURNER_ROLE(), address(debt));
        cdt.grantRole(cdt.BURNER_ROLE(), address(revdist));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER); // test-only faucet for direct-credit probes
        wethToken.grantRole(wethToken.MINTER_ROLE(), OWNER);
        usdc.grantRole(usdc.MINTER_ROLE(), OWNER);
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER); // faucet for real LtvDisco deposits (_seedDisco)
        vm.stopPrank();

        // ---------------- wiring (DeployFullSystem.s.sol:505-590) ----------------
        vm.startPrank(OWNER);
        collateral.initialize(address(0), address(disco)); // :507
        debt.initialize(address(auction), address(revdist)); // :510

        revdist.initialize(address(cdp), address(0), address(0)); // :514
        revdist.setDiscoExcessYield(address(disco)); // :515
        revdist.setTransmuter(address(transmuter)); // :516

        cdp.initialize( // :519
            address(auction),
            address(engine),
            address(disco),
            address(oracle),
            address(revdist),
            address(transmuter), // transmuterJunior
            address(transmuter) // transmuterSenior
        );
        cdp.registerSupplyCap(WETH, type(uint128).max);
        cdp.setAssetToken(WETH, address(wethToken));

        address[] memory quoteTokens = new address[](0);
        disco.initialize( // :565
            address(0), // acquisition
            address(auction),
            address(cdp),
            address(0), // collateralStream1
            address(0), // emissionsVoting
            address(engine),
            address(0), // oracleStream1
            address(0), // pointsSystem
            quoteTokens,
            address(revdist),
            address(0), // v3Factory
            address(0) // weth
        );

        transmuter.initialize(address(disco), address(capController)); // :581

        // FINDING (see RealRevenuePathWiring.t.sol): `DeployFullSystem.s.sol`
        // NEVER calls `cdp.setTransmuterForPeg` (Cdp.sol:980). Under the
        // script's own wiring every peg-debt borrow reverts `TransmuterNotWired`
        // (Cdp.sol:1574). We wire it here so the seam is testable at all.
        cdp.setTransmuterForPeg(address(transmuter));
        vm.stopPrank();

        // ---------------- actor funding ----------------
        vm.startPrank(OWNER);
        wethToken.mint(ALICE, 1_000e18);
        wethToken.mint(BOB, 1_000e18);
        // COLLECT-on-repay: the interest slice of a repayment is REAL CDT the
        // borrower hands over, never minted. A borrower therefore needs CDT
        // beyond the principal it borrowed to cover accrued interest at repay.
        cdt.mint(ALICE, 200_000e18);
        cdt.mint(BOB, 200_000e18);
        vm.stopPrank();
        vm.prank(ALICE);
        wethToken.approve(address(cdp), type(uint256).max);
        vm.prank(BOB);
        wethToken.approve(address(cdp), type(uint256).max);
        vm.prank(ALICE);
        cdt.approve(address(cdp), type(uint256).max);
        vm.prank(BOB);
        cdt.approve(address(cdp), type(uint256).max);
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

    function _funds(bytes32 d, uint256 a) internal pure returns (CdpInternal.Fund[] memory f) {
        f = new CdpInternal.Fund[](1);
        f[0] = CdpInternal.Fund({denom: d, amount: a});
    }

    /// @notice Open a real CDP position and borrow real CDT through the real
    ///         Debt organ (this is what later accrues real interest revenue).
    function _openBorrow(address who, uint256 wethAmt, uint256 borrow) internal returns (uint256 pid) {
        vm.startPrank(who);
        pid = cdp.deposit(0, who, _funds(WETH, wethAmt));
        cdp.increaseDebt(pid, WETH, borrow);
        vm.stopPrank();
        lastBorrower = who;
        lastPid = pid;
    }

    address internal lastBorrower;
    uint256 internal lastPid;

    /// @dev `Cdp.accrueGlobal()` was deleted (per-position booking; keepers
    ///      call `accrue(owner, positionIds)`). Accrues the position the last
    ///      `_openBorrow` opened — every wiring test pairs one borrow with
    ///      one accrue.
    function _accrueLast() internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = lastPid;
        cdp.accrue(lastBorrower, ids);
    }

    /// @notice Seed a real Transmuter tranche via the real `enterVault`
    ///         entrypoint so `total_staked` / `vault_token_supply` are live
    ///         (a tranche credit against a zero-supply tranche would be
    ///         indistinguishable from a no-op).
    /// @dev Gives `who` a claim of `amount` backed by CDT inventory. CDT
    ///      deposits are closed until the CapController opens them (Q26-HOLD2,
    ///      Q295), so this uses the production route: the lender deposits USDC
    ///      and a peg borrow swaps CDT into the pool against that USDC.
    function _seedTranche(address who, bytes32 asset, bool junior, uint256 amount) internal {
        uint256 native = (amount * 10 ** usdc.decimals()) / 1e18;
        vm.startPrank(OWNER);
        usdc.mint(who, native);
        cdt.mint(address(cdp), amount);
        vm.stopPrank();
        vm.startPrank(who);
        usdc.approve(address(transmuter), native);
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = asset;
        juniors[0] = junior;
        amounts[0] = amount;
        transmuter.enterVault(who, 0, native, assets, juniors, amounts, bytes32(0));
        vm.stopPrank();
        vm.startPrank(address(cdp));
        cdt.approve(address(transmuter), amount);
        transmuter.transmute(true, amount, address(0xB0B0));
        vm.stopPrank();
    }

    /// @notice Seed real paired-asset (USDC) inventory into the Transmuter via
    ///         the real `enterVault` senior-tranche path — this is how a
    ///         production Transmuter acquires the USDC it hands out on a
    ///         CDT→paired `transmute`.
    function _seedPairedInventory(address who, bytes32 asset, uint256 amount) internal {
        vm.prank(OWNER);
        usdc.mint(who, amount);
        vm.startPrank(who);
        usdc.approve(address(transmuter), amount);
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = asset;
        juniors[0] = false;
        amounts[0] = amount;
        transmuter.enterVault(who, 0, amount, assets, juniors, amounts, bytes32(0));
        vm.stopPrank();
    }

    function _trancheStaked(bytes32 asset, bool junior) internal view returns (uint256 staked) {
        (, staked) = transmuter.trancheStates(asset, junior);
    }

    function _trancheSupply(bytes32 asset, bool junior) internal view returns (uint256 supply) {
        (supply,) = transmuter.trancheStates(asset, junior);
    }

    /// @notice Give the real LtvDisco non-zero `assetTotalVT[asset]` via a real
    ///         MBRN deposit, so its `addExcessYield` leg passes the
    ///         `NoClaimantsForAsset` guard (LtvDisco.sol:1437). Mirrors STEP W-10
    ///         of test/integration/RevenueDistributionIntegration.t.sol.
    function _seedDisco(address who, bytes32 asset, uint256 amount) internal {
        vm.prank(OWNER);
        mbrn.mint(who, amount);
        vm.startPrank(who);
        mbrn.approve(address(disco), amount);
        disco.submitDeposit(asset, 90, amount, who, address(0));
        vm.stopPrank();
    }

    /// @notice Produce REAL interest revenue the way the system now does under
    ///         COLLECT-on-repay: a real borrow, one time advance that both
    ///         accrues interest and clears the dispersal window, a real
    ///         per-position accrual, then a real full `cdp.repay`. The repay
    ///         splits into burned principal + an interest slice forwarded to the
    ///         RevenueDistributor and attributed under the REAL collateral denom
    ///         (`WETH`). Returns the collected epoch revenue keyed on `WETH`.
    ///
    /// @dev ONE `skip()` only. via_ir constant-folds `block.timestamp` across
    ///      repeated `vm.warp`, so a second time advance in the same test body
    ///      silently no-ops (this repo has been burned by that before). Callers
    ///      MUST NOT `skip`/`warp` again after invoking this.
    function _accrueRealRevenue() internal returns (uint256 epoch) {
        uint256 pid = _openBorrow(ALICE, 100e18, 100_000e18); // 100 WETH @ $2000 backs 100k CDT
        skip(DISPERSAL_WINDOW + 1 days); // accrue interest AND clear the 7d dispersal window
        _accrueLast(); // real Cdp per-position accrual books interest onto Debt.basket
        uint256 fullDebt = cdp.positionDebt(pid);
        vm.prank(ALICE);
        cdp.repay(pid, ALICE, fullDebt, WETH); // burns principal, forwards interest slice
        epoch = revdist.epochRevenueAccumulation(WETH);
    }
}
