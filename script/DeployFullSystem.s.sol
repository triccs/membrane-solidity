// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {FounderRevenue} from "../contracts/FounderRevenue.sol";
import {ProtocolTreasury} from "../contracts/ProtocolTreasury.sol";
import {Oracle} from "../contracts/Oracle.sol";
import {OracleTemplateFactory} from "../contracts/oracle/OracleTemplateFactory.sol";
import {TwalOracle} from "../contracts/TwalOracle.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {Debt} from "../contracts/Debt.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {CdpRouter} from "../contracts/periphery/CdpRouter.sol";
import {Auction} from "../contracts/Auction.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
import {UniswapV3SellWallRouter} from "../contracts/UniswapV3SellWallRouter.sol";
import {SystemDiscounts} from "../contracts/SystemDiscounts.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";
import {VolatilityTracker, IVolPriceSource} from "../contracts/VolatilityTracker.sol";
import {Vesting} from "../contracts/Vesting.sol";
import {LtvDisco} from "../contracts/LtvDisco.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {SacrificeLedger} from "../contracts/SacrificeLedger.sol";
import {CapController} from "../contracts/CapController.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorRateIndex} from "../contracts/CuratorRateIndex.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {LiquidityStressController} from "../contracts/LiquidityStressController.sol";
import {LqProfileRegistry} from "../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../contracts/TranchePotAdapter.sol";
import {CuratorVaultFactory, CuratorVaultInitCodeStore} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorIncentiveFacet} from "../contracts/vaults/CuratorIncentiveFacet.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {BridgeRecoveryLedger} from "../contracts/vaults/BridgeRecoveryLedger.sol";
import {CuratorBondEscrow} from "../contracts/vaults/CuratorBondEscrow.sol";
// S5 wrapped-family consolidation (doc §6): the pooled-disco template family.
import {DiscoVaultFactory} from "../contracts/DiscoVaultFactory.sol";
import {DiscoVault} from "../contracts/vaults/DiscoVault.sol";
// S6 wrapped-family consolidation (doc §6, FINAL): the tranche template family.
import {TrancheVaultFactory} from "../contracts/TrancheVaultFactory.sol";
import {TrancheShareHistory} from "../contracts/vaults/TrancheShareHistory.sol";
import {TrancheVault} from "../contracts/vaults/TrancheVault.sol";
import {FrontendLens} from "../contracts/lens/FrontendLens.sol";
import {DiscoCapVoting} from "../contracts/DiscoCapVoting.sol";
// W7 rule vaults (PORT-ONLY, §A12): automated rule-based curator templates.
import {DeploymentVaultFactory} from "../contracts/vaults/DeploymentVaultFactory.sol";
import {DeploymentVault4626} from "../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultAaveV3} from "../contracts/vaults/DeploymentVaultAaveV3.sol";
import {DeploymentVaultYearnV2} from "../contracts/vaults/DeploymentVaultYearnV2.sol";
import {DeploymentVaultUSDe} from "../contracts/vaults/DeploymentVaultUSDe.sol";
import {RuleVaultFactory, LqBidderDeployer} from "../contracts/vaults/rulevaults/RuleVaultFactory.sol";
import {LqBidderVault} from "../contracts/vaults/rulevaults/LqBidderVault.sol";
import {RotationStrategist} from "../contracts/vaults/rulevaults/RotationStrategist.sol";
import {PassiveVenue4626} from "../contracts/vaults/rulevaults/PassiveVenue4626.sol";
import {PositionCustody} from "../contracts/lib/PositionCustody.sol";

/// @title  DeployFullSystem
/// @notice Full 15+-organ Membrane deploy: the liquidation core
///         (`DeployLiquidationCore`) PLUS the tranche / governance / auxiliary
///         layer (Transmuter, LtvDisco, CapController, Vesting,
///         PointsSystem, SystemDiscounts, TwalOracle).
///
///         NOT DEPLOYED (R76): `Staking` and `Governance`. Both contracts stay
///         in `contracts/`. Staking is ruled not in use (2026-07-06). The
///         Governance contract is an interim stand-in whose `castVote` takes
///         voting power from the caller, so a deployed instance is a vote
///         anyone can win. Do not add either back without wiring real stake
///         reads first.
///
/// @dev    DEPLOY ORDERING — prediction-free except the existing Debt→CDP
///         adjacency. The contracts are deployed in dependency order so every
///         constructor that needs another organ's address already has it:
///
///         tokens → Oracle/TwalOracle → Collateral → RevenueDistributor →
///         SystemDiscounts → Debt → CDP → Auction → LiqQueue → Engine →
///         (SellWall) → PointsSystem → Vesting →
///         LtvDisco → Acquisition → Transmuter → CapController.
///
///         CYCLES are broken by post-deploy wiring, NOT predicted addresses:
///         - RevDist ↔ Transmuter: RevDist defers its Transmuter sink to
///           `address(0)`; Transmuter's TConfig takes the (already-deployed)
///           RevDist; then `revdist.setTransmuter(...)` (SET-ONCE) wires back
///           and flushes any held revenue.  Same for `setDiscoExcessYield`.
///         - Transmuter ↔ CapController: Transmuter is deployed first;
///           CapController's constructor takes it; then
///           `transmuter.initialize(ltvDisco, capController)` wires back.
///         - Auction → Staking: none. `sendToStakers=false` and
///           `Auction.stakingContract=0`, as in the core. Staking is not
///           deployed (R76).
///
///         Config VALUES mirror `DeployLiquidationCore` for the core slice and
///         use launch-sane, validation-passing values for the new organs.
///         RE-EVALUATE every economic parameter before mainnet.
// ===========================================================================
// MAINNET OPERATIONAL CHECKLIST
// ---------------------------------------------------------------------------
// This script is launch-faithful for the cross-organ WIRING graph and sims
// clean, but it deploys a representative, oracle-less, single-collateral system
// with mock tokens. The steps below are CHAIN-SPECIFIC and CANNOT be encoded
// here — they need real on-chain addresses, V3 pools, and a governance
// multisig. Do them as a scripted post-deploy run (or fold into run() once the
// addresses are known). Items A–D are REQUIRED for the system to function;
// E–J are launch hygiene.
//
// A. REAL TOKENS — every token this script deploys is a PLACEHOLDER mock.
//    (TBD — the canonical EVM token model is not settled; revisit before launch.)
//    - Collateral: the script never deploys collateral on mainnet. Replace each
//      representative `new MembraneToken(...)` with the REAL EVM ERC20 at its
//      canonical mainnet address (WETH, WBTC, USDC, wstETH, …).
//    - CDT / MBRN: do NOT assume the ad-hoc `new MembraneToken` mint here is the
//      launch model. The protocol tokens' deployment, mint/burn authority,
//      supply, and ownership are TBD — wire CDT/MBRN per the canonical EVM token
//      deployment, THEN grant the protocol roles (see "roles" below) to the live
//      organs. (Here the deployer mints freely, which is a sim convenience only.)
//    - Set GOVERNANCE env to the real multisig (defaults to 0xBEEF here).
//
// B. FULL COLLATERAL BASKET — this script onboards only ONE representative asset
//    (a WETH mock) to prove the wiring sims. Define the REAL EVM collateral set
//    and risk-modeled LTVs before launch — e.g. WETH / WBTC / USDC / wstETH.
//    (The Osmosis basket ATOM/OSMO/allBTC/NobleUSDC is NOT the EVM target and is
//    not a source of truth for LTVs here.) Per asset:
//      collateral.addAssetAtInstantiate(AssetParams{denom, temp_ltv,
//          max_threshold_to_delay, oracle_source, enabled});   // onlyOwner
//      cdp.registerSupplyCap(denom, <cap>);
//      cdp.setAssetToken(denom, <real token>);
//      liqQueue.addQueue(denom, <maxPremium>, <bidThreshold>, <real token>);
//      engine.setCollateralToken(denom, <real token>);
//
// C. ORACLE PRICE SOURCES — without these EVERY getPrice() read fails, so
//    liquidations, the solvency gate, and the sell wall do NOT function. For
//    EACH collateral AND for CDT itself (the adapter prices CDT):
//      oracle.addAsset(asset, OracleSource{
//          uniswapPool: <V3 pool>, twapSecs: <≥MIN_TWAP_SECS>,
//          uniswapInverted: <bool>, decimals: <token dec>,
//          isUsdPar: <true for USD stables>});                 // onlyOwner
//    Optionally seed oracle.setFallbackPrice(asset, price) (onlyGovernance).
//    Median-route V3 sets are installed by LtvDisco via
//      oracle.setRouteOracle(asset, routes, twapSecs)          // onlyLtvDisco
//    once the V3 pools exist.
//
// D. SELL-WALL ADAPTER — set UNISWAP_V3_SWAP_ROUTER env to the ORIGINAL
//    deadline-bearing V3 SwapRouter (mainnet 0xE592427A0AEce92De3Edee1F18E0157C05861564),
//    NOT SwapRouter02 0x68b3…Fc45 (it dropped `deadline`; the adapter's
//    ISwapRouter targets v1 — see the L0 pinned-selector test). Per collateral:
//      sellWall.setSwapConfig(token, denom,
//          abi.encodePacked(token, fee, /*[mid, fee,]*/ address(cdt)));  // onlyOwner
//    Review maxSlippage (default 90%) per-asset against liquidity depth.
//
// E. STAKING AND GOVERNANCE — NOT DEPLOYED (R76). Auction keeps
//    sendToStakers=false and stakingContract=0. Staking is ruled not in use,
//    and the Governance contract takes voting power from the caller. Neither
//    may be deployed until real stake reads are wired and the owner rules it.
//
// F. OWNERSHIP RENOUNCE — call `renounceOwnership()` on every organ, and revoke
//    the deployer's token MINTER/BURNER admin once the protocol roles above are
//    granted. Owner is a LAUNCH-ONLY role: it is renounced to address(0), NOT
//    transferred to governance or a multisig. `renounceOwnership` is
//    `whenInitialized`-gated, so each organ's `initialize(...)` must land first.
//    See INV-6 (frozen core) in specs/verbose/00-protocol-architecture.md.
//
// G. TIMELOCKED CONFIG — LAUNCH-WINDOW ONLY, AND IT MUST FULLY DRAIN BEFORE F.
//    `requestConfigChange`/`cancelConfigChange` are `onlyOwner`, so step F
//    permanently closes them: after renounce no new timelocked change can ever
//    be opened, and every field reachable only via `_applyConfigChange` is
//    frozen for the life of the deployment. Any value that must differ from its
//    constructor default has to complete the full requestConfigChange → 14d +
//    2d → executeConfigChange cycle BEFORE step F fires. Budget ≥16 days
//    between wiring and renounce if any such field is in play, and verify no
//    request is left pending — a pending request survives renounce and stays
//    executable by anyone in its 2-day window, with no way left to cancel it.
//    Post-launch parameter movement is capital-aware (LtvDisco, adaptive rates,
//    cap controllers), never admin-set.
//
// G2. GOVERNANCE AFTER RENOUNCE — the only surviving privileged surface is the
//    hand-written `onlyGovernance` functions: Oracle setFallbackPrice /
//    resetCircuitBreaker / forceClearFallback / setMinQuoteLiqUsd,
//    Debt.tripCircuitBreaker, LtvDisco.setRouteHealthGate,
//    PointsSystem.pauseRedemptions, Cdp.setCreditPrice (owner|gov), and
//    updateGovernance. These are circuit breakers, not parameter setters.
//    Set the GOVERNANCE env var to the real multisig — it is load-bearing
//    forever and cannot be changed by anyone except itself.
//
// H. ECONOMIC PARAMETERS — RE-EVALUATE every constant (LTVs, liq fee, interest,
//    dispersal window, acquisition rates, governance quorum/threshold) against
//    the launch risk model before broadcasting.
//
// I. SEEDING — initial MBRN supply/distribution, Vesting allocations (bounded by
//    the totalAllocationCap passed here), and any bootstrap liquidity.
//
// J. RE-RUN THE GATE — after any wiring change, re-run the deploy sim; the
//    _assertConformance() block + CI `Deploy conformance (sim)` step must stay
//    green.
//
// K. PROTOCOL TREASURY — nothing to set. The script CREATES the treasury
//    (`ProtocolTreasury`), a contract that nobody owns (owner ruling
//    2026-11-19, R75). It receives an unsold frozen custody clone
//    (`Cdp.routeFrozenToBadDebt`). There is no PROTOCOL_TREASURY env value.
//    BEFORE STEP F, DECIDE THE SINK: `ProtocolTreasury.setSink` can be called
//    once, only by the Cdp owner. If no sink is set before the renounce,
//    tokens in detached clones can never be claimed (board Q94, D-R75).
//    FOUNDER — set the FOUNDER env. On chain id 1 the gate refuses the
//    placeholder. The founder can move itself later in two steps
//    (`Vesting.proposeFounderTransfer`, `FounderRevenue.proposeOwnerTransfer`).
// ===========================================================================
contract DeployFullSystem is Script {
    uint256 internal constant DECIMAL = 1e18;

    // ---- core slice (identical to DeployLiquidationCore) ----
    uint256 internal constant DEBT_MINIMUM = 20e18;
    uint256 internal constant BASE_INTEREST_RATE = 3e16;
    uint256 internal constant DEBT_CAP = 1_000_000_000e18;
    uint256 internal constant AFFILIATE_FEE_MAX = 1e16;
    /// @dev R65: 100 % a year, the code hard cap (`MAX_INTEREST_RATE_BPS`).
    ///      Owner, 2026-11-15: "Maximum rate 100 %." It was 2e18.
    uint256 internal constant MAX_ADAPTIVE_RATE = 1e18;
    uint256 internal constant BORROW_LIMIT_PCT = 1e17;
    uint256 internal constant LIQUIDATION_DELAY_S = 8 hours;
    uint64 internal constant LQ_WAITING_PERIOD_S = 60;
    uint256 internal constant LQ_MIN_BID = 5e18;
    uint256 internal constant LQ_MAX_WAITING_BIDS = 5000;
    uint256 internal constant LQ_MAX_PREMIUM = 39; // slot 39 = 30 % (Q68 grid: 10 bp steps to 1 %, then 1 %)
    uint256 internal constant LQ_BID_THRESHOLD = 1e24;
    uint256 internal constant ORACLE_FALLBACK_STALENESS_S = 600;
    uint256 internal constant ORACLE_MAX_DEVIATION_PCT = 5e16;
    uint256 internal constant ORACLE_CB_TRIP_PCT = 1e17;
    // Representative EVM collateral used ONLY to prove the wiring sims. The real
    // basket (WETH/WBTC/USDC/wstETH, …) is onboarded post-deploy — see the
    // MAINNET OPERATIONAL CHECKLIST §B. `WETH_MAX_LTV` is a placeholder value.
    bytes32 internal constant WETH = bytes32("WETH");
    uint256 internal constant WETH_MAX_LTV = 80e16; // placeholder; re-derive per risk model
    uint256 internal constant WETH_THRESHOLD_TO_DELAY = 4e16;

    // ── LAUNCH COLLATERAL (carry-trade GTM, 2026-08) ─────────────────────────
    // Yield-bearing dollar basket. LTVs are competitor-anchored: Membrane's
    // effective liquidation threshold = temp_ltv * (1 + threshold_to_delay), so
    // temp_ltv 88% + 4% buffer ≈ 91.5%, matching the Morpho Blue LLTV tier these
    // collaterals trade at today. Measured 8h-drawdown tails (lending-scan
    // collateral_rank.json, 2026-08): sUSDS p99.9 = 0.4%, scrvUSD = 0.9% —
    // both support the cap; the binding constraint is competitor parity, not risk.
    // Onboarding is via addAssetAtInstantiate (owner path, no 90-day window);
    // each asset's tranches start empty so no existing supplier is exposed.
    //
    // Activation gates (BOTH must land before enabling):
    //  1. ORACLE — no deep UniV3 pool exists for these share tokens. Requires the
    //     ERC-4626 unwrap adapter (share price x underlying UniV3 TWAP) wired as
    //     an Oracle consumer; adapter must enforce the liquid/no-lock rule and a
    //     share-price growth clamp (see ORACLE-4626-ADAPTER spec).
    //  2. SUPPLY-CAP DECIMALS — _enforceSupplyCap compares RAW token units: an
    //     absolute cap for a 6-decimal token (syrupUSDC: 10M = 1e13 < 1e18) is
    //     silently reinterpreted as a ratio cap, and the ratio path sums raw
    //     units across mixed-decimal assets. Normalize cap accounting before
    //     listing any non-18-decimal collateral. Until fixed, syrupUSDC ships
    //     DISABLED below.
    //
    // Mainnet token addresses (env-overridable; address(0) ⇒ asset skipped, so
    // sim runs are unaffected):
    //   SUSDS_TOKEN     0xa3931d71877C0E7A3148CB7Eb4463524FEc27fbD (18 dec)
    //   SYRUPUSDC_TOKEN 0x80ac24aA929eaF5013f6436cdA2a7ba190f5Cc0b (6 dec — see gate 2)
    //   SCRVUSD_TOKEN   0x0655977FEb2f289A4aB78af67BAB0d17aAb84367 (18 dec)
    bytes32 internal constant SUSDS = bytes32("sUSDS");
    uint256 internal constant SUSDS_MAX_LTV = 88e16; // bootstrap temp_ltv (fallback while the Disco pool is below its floor); runs at the 96% cap once covered
    uint256 internal constant SUSDS_SUPPLY_CAP = 25_000_000e18; // absolute, raw 18-dec

    bytes32 internal constant SYRUPUSDC = bytes32("syrupUSDC");
    uint256 internal constant SYRUPUSDC_MAX_LTV = 86e16; // bootstrap temp_ltv (fallback below the Disco floor); exit-queue haircut
    uint256 internal constant SYRUPUSDC_SUPPLY_CAP = 0; // BLOCKED on gate 2 (6-dec cap semantics)

    bytes32 internal constant SCRVUSD = bytes32("scrvUSD");
    uint256 internal constant SCRVUSD_MAX_LTV = 86e16; // bootstrap temp_ltv (fallback below the Disco floor); thinner venue
    uint256 internal constant SCRVUSD_SUPPLY_CAP = 5_000_000e18; // absolute, raw 18-dec

    uint256 internal constant LAUNCH_THRESHOLD_TO_DELAY = 4e16; // 4%/8h window — VOLATILE launch assets only

    // LTV CAP — the listing's ONE risk parameter (owner rulings 2026-09-17/19;
    // CAPITAL_LOSS_SURFACE SCI-A1). `AssetParams.max_ltv_cap` is set at asset
    // CREATION and is IMMUTABLE. Everything else derives from it:
    //   cap == 90% (default)  ⇒ delayed class: 4%/8h window, Disco LTV ≤ 90%
    //   cap  > 90% (≤ 96%)    ⇒ NO-DELAY class: liquidatable the moment LTV > max
    //                            LTV, Disco LTV may be voted up to the cap, and the
    //                            asset never shares a position with delayed collateral.
    // It CANNOT be changed after `addAssetAtInstantiate` — to move an asset,
    // list a NEW segment (same token, new cap) and zero the old supply cap.
    //
    // OWNER RULING 2026-09-17: all three launch assets are no-delay ("label all
    // three launch assets as stablecoins"), with the 96% cap targeted for stable
    // carry (93% borrow LTV). Their bootstrap `temp_ltv` stays 86–88% below.
    uint256 internal constant SUSDS_LTV_CAP = 96e16;
    uint256 internal constant SYRUPUSDC_LTV_CAP = 96e16;
    uint256 internal constant SCRVUSD_LTV_CAP = 96e16;
    uint256 internal constant WETH_LTV_CAP = 90e16; // delayed class (default)

    // ── UNISWAP V3 ROUTE SOURCE (autonomous-collateral pricing) ──────────────
    // `LtvDisco.v3Factory` is written ONCE in `initialize` (no setter). With it
    // zero, STEP BA-3/BA-6 skip route enumeration AND the design's fallback is
    // closed too: `proposeRoute` requires `routeIsCanonical(v3Factory, ...)`,
    // which is `false` for a zero factory, so no route can ever reach the
    // Oracle and an autonomously listed asset can be deposited but never
    // priced or borrowed against (found 2026-09-17). Mainnet canonical
    // addresses are the chainid-1 defaults; every other chain (anvil, CI sim)
    // stays at zero unless the env overrides. Quote set = the three deep USD
    // stables; WETH is the terminal hop. Override: V3_FACTORY, V3_WETH,
    // V3_QUOTE_TOKENS (comma-separated).
    address internal constant UNIV3_FACTORY_MAINNET = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    address internal constant WETH_MAINNET = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant USDC_MAINNET = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDT_MAINNET = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address internal constant DAI_MAINNET = 0x6B175474E89094C44Da98b954EedeAC495271d0F;

    // ── LAUNCH-LISTING REGISTRY (asset-token injectivity) ────────────────────
    // Every (denom, ERC20) pair this script ACTUALLY listed in the CDP, pushed
    // at each `setAssetToken` site via `_recordListing`. Script STORAGE, not a
    // `Sys` field: `Sys` travels as `memory` and a memory array cannot grow.
    // Recording at the call site (not from the constant table) is what keeps a
    // SKIPPED launch asset out of the registry — `_onboardLaunchAsset`
    // early-returns on `token == 0 || supplyCap == 0`, and syrupUSDC ships with
    // a 0 cap today. Consumed by the "asset-token injectivity" leg of
    // `_assertConformance`.
    bytes32[] internal launchDenoms;
    address[] internal launchTokens;

    // Addresses captured during run() for the conformance gate + logging.
    struct Sys {
        MembraneToken cdt;
        MembraneToken mbrn;
        MembraneToken wethToken;
        /// @dev The Transmuter's paired asset (canonical USDC). `address(0)` is
        ///      still a supported Transmuter mode ("swap disabled" per the ctor
        ///      NatSpec) but is no longer what this script deploys — see the
        ///      PAIRED_ASSET resolution in `run`.
        address pairedAsset;
        Oracle oracle;
        OracleTemplateFactory oracleFactory;
        TwalOracle twal;
        Collateral collateral;
        FounderRevenue founderRevenue;
        ProtocolTreasury protocolTreasury;
        RevenueDistributor revdist;
        SystemDiscounts discounts;
        Debt debt;
        Cdp cdp;
        Auction auction;
        LiqQueue liqQueue;
        LiquidationEscrow liqEscrow;
        LiquidationEngine engine;
        UniswapV3SellWallRouter sellWall;
        PointsSystem points;
        VolatilityTracker volTracker;
        Vesting vesting;
        LtvDisco disco;
        Transmuter transmuter;
        SacrificeLedger sacrificeLedger;
        CapController capController;
        CuratorRegistry curatorRegistry;
        CuratorAllocator curatorAllocator;
        CdpRouter cdpRouter;
        CuratorVaultFactory curatorFactory;
        DeploymentVaultFactory dvFactory;
        address dv4626Implementation;
        address dvAaveV3Implementation;
        address dvYearnV2Implementation;
        address dvUsdeImplementation;
        DiscoVaultFactory discoFactory;
        DiscoVault discoVault;
        TrancheVaultFactory trancheFactory;
        TrancheVault trancheVault;
        RedemptionEngine redemptionEngine;
        LiquidityStressController stressController;
        FrontendLens frontendLens;
        DiscoCapVoting capVoting;
        LqProfileRegistry lqRegistry;
        TranchePotAdapter tranchePotAdapter;
        /// @dev Per-position issuer-freeze custody clone implementation. Clones
        ///      are EIP-1167 proxies over this address; see `_wireCustody`.
        PositionCustody positionCustodyImpl;
    }

    /// @dev The system `run()` deployed, kept so a test can run the REAL deploy
    ///      and then exercise the deployed graph (test/regression/
    ///      DeployPegBorrowWiring.t.sol). Read-only test seam: it is
    ///      written once at the end of `run()` and changes nothing that is
    ///      deployed or broadcast.
    Sys internal _deployed;

    function deployed() external view returns (Sys memory) {
        return _deployed;
    }

    function run() external {
        address owner = msg.sender;
        address gov = vm.envOr("GOVERNANCE", address(0xBEEF));

        vm.startBroadcast();

        Sys memory s;

        // ---------- deploy (dependency order) ----------
        s.cdt = new MembraneToken("Membrane CDT", "CDT", owner);
        s.mbrn = new MembraneToken("Membrane MBRN", "MBRN", owner);
        s.wethToken = new MembraneToken("Wrapped Ether", "WETH", owner);

        // ---------- paired asset (canonical USDC) ----------
        // Set PAIRED_ASSET to the real mainnet USDC before launch; the mock
        // fallback is a sim convenience, matching the collateral convention in
        // header note A. This used to be hardcoded `address(0)`, which silently
        // disabled the Transmuter's ENTIRE paired side: `_transmuteCore`'s swap
        // legs, the `cdtSideTotal`/`pairedSideTotal` composition ledgers,
        // `setCompositionTarget` and the deposit-alignment gate, plus both
        // combined-payout arms of `exitVault`. All of that is reachable code
        // that no deployment could reach — and the G11 conformance require
        // below was self-exempting because of it.
        s.pairedAsset = vm.envOr("PAIRED_ASSET", address(0));
        if (s.pairedAsset == address(0)) {
            s.pairedAsset = address(new MembraneToken("USD Coin", "USDC", owner));
        }

        s.oracle = new Oracle(owner, gov, ORACLE_FALLBACK_STALENESS_S, ORACLE_MAX_DEVIATION_PCT, ORACLE_CB_TRIP_PCT);
        // Adapter admission is launch wiring. Template selection, per-SY risk
        // bands and the one-way freeze remain explicit launch checklist steps.
        s.oracleFactory = new OracleTemplateFactory(address(s.oracle), owner);
        s.oracle.setOracleFactory(address(s.oracleFactory));
        s.twal = new TwalOracle(owner, gov);

        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = WETH;
        genesis[0].temp_ltv = WETH_MAX_LTV;
        genesis[0].max_threshold_to_delay = WETH_THRESHOLD_TO_DELAY;
        genesis[0].oracle_source = address(s.oracle);
        genesis[0].enabled = true;
        s.collateral = new Collateral(owner, gov, genesis);

        RevenueDistributor.RevenueSplit memory split = RevenueDistributor.RevenueSplit({
            disco_ratio: 20e16, junior_ratio: 64e16, senior_ratio: 16e16, reserve_ratio: 0
        });
        // Founder revenue skim (PORT-ONLY): the FounderRevenue sweep-vault
        // deploys FIRST so RevDist's immutable recipient can point at it.
        // Expiry = now + 4y; Vesting (deployed below, same tx batch ⇒ same
        // block.timestamp) stamps the identical founderVestStart, asserted
        // in _assertConformance.
        s.founderRevenue = new FounderRevenue(vm.envOr("FOUNDER", SIM_FOUNDER));
        s.revdist = new RevenueDistributor(
            owner,
            gov,
            IERC20(address(s.cdt)),
            split,
            address(s.founderRevenue),
            uint64(block.timestamp) + MembraneConstants.FOUNDER_VEST_DURATION_S
        );

        s.discounts = new SystemDiscounts(owner, gov);

        // Debt then CDP must be ADJACENT — CDP is predicted as the next CREATE.
        uint256 nonce = vm.getNonce(owner);
        address predictedCdp = vm.computeCreateAddress(owner, nonce + 1);
        Debt.Basket memory basket = Debt.Basket({
            cdt_minted: 0,
            pending_revenue: 0,
            debt_cap: DEBT_CAP,
            base_interest_rate: BASE_INTEREST_RATE,
            last_accrued: uint64(block.timestamp),
            circuit_breaker: false,
            distribute_revenue: true
        });
        s.debt = new Debt(owner, gov, predictedCdp, IERC20(address(s.cdt)), basket, BORROW_LIMIT_PCT);

        Cdp.ConstructorParams memory cp;
        cp.owner = owner;
        cp.governance = gov;
        cp.collateral = address(s.collateral);
        cp.debtContract = address(s.debt);
        cp.systemDiscounts = address(s.discounts); // wired (was address(0) in core)
        cp.oracle = address(s.oracle);
        cp.affiliateFeeMax = AFFILIATE_FEE_MAX;
        cp.debtMinimum = DEBT_MINIMUM;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = BASE_INTEREST_RATE;
        cp.maxAdaptiveRate = MAX_ADAPTIVE_RATE;
        s.cdp = new Cdp(cp);
        require(address(s.cdp) == predictedCdp, "CDP address prediction mismatch");

        Auction.Config memory acfg = Auction.Config({
            mbrnDenom: bytes32("MBRN"),
            cdtDenom: bytes32("CDT"),
            desiredAsset: bytes32("MBRN"),
            positionsContract: address(s.cdp),
            stakingContract: address(0), // Auction→Staking deferred (sendToStakers=false)
            twapTimeframeM: 60,
            initialDiscount: 1e16,
            discountIncreaseTimeframeS: 36,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        s.auction = new Auction(owner, gov, IERC20(address(s.cdt)), acfg);

        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(s.cdp),
            osmosisProxyContract: address(0),
            waitingPeriod: LQ_WAITING_PERIOD_S,
            bidAsset: IERC20(address(s.cdt)),
            minimumBid: LQ_MIN_BID,
            maximumWaitingBids: LQ_MAX_WAITING_BIDS
        });
        // N4 (owner ruling 2026-07-24): token custody is a SEPARATE contract.
        // The escrow is deployed FIRST because the queue takes it as an
        // immutable constructor argument (custody can never be missing or
        // re-pointed); the escrow's own SET-ONCE `setQueue` closes the loop
        // below. `owner` is the escrow's `wirer` — it may ONLY call `setQueue`,
        // it has no fund authority of any kind.
        s.liqEscrow = new LiquidationEscrow(IERC20(address(s.cdt)), owner);
        s.liqQueue = new LiqQueue(owner, gov, IERC20(address(s.cdt)), qcfg, address(s.liqEscrow));
        s.liqEscrow.setQueue(address(s.liqQueue));

        s.engine = new LiquidationEngine(owner, gov, LIQUIDATION_DELAY_S, bytes32("CDT"));
        // 2026-08-12 liquidation-parameter study: $100 chunks are toxic at
        // small sizes (keeper no-show -> drift past the seize-all frontier).
        // $2,000 floor keeps every chunk worth servicing; the engine also
        // gas-indexes this floor upward in high-basefee regimes.
        s.engine.setLiqDebtMinimum(2000e18);

        address uniSwapRouter = vm.envOr("UNISWAP_V3_SWAP_ROUTER", address(0));
        // ALWAYS deployed: the LqBidderVault constructor requires a non-zero
        // sell router (its collateral→CDT sale seam), so the sell wall can no
        // longer be conditional on the env. Without the env the V3 router is a
        // documented sim placeholder — swaps revert, which every consumer
        // (CDP sell wall, vault premium loop) treats as a safe no-op/hold.
        // Set UNISWAP_V3_SWAP_ROUTER to the real deadline-bearing v1 router
        // before mainnet (checklist item D).
        if (uniSwapRouter == address(0)) uniSwapRouter = address(0xDEAD0517A9);
        s.sellWall = new UniswapV3SellWallRouter(
            owner, gov, address(s.cdp), address(s.oracle), uniSwapRouter, bytes32("CDT"), address(s.cdt)
        );

        // Epoch-budgeted emissions: PointsSystem mints MBRN lazily on claim
        // (MINTER_ROLE granted in the roles section). No owner/governance —
        // deployer-gated one-shot initialize in _wire is the only wiring.
        s.points = new PointsSystem(IERC20(address(s.mbrn)));
        // Oracle-agnostic volatility tracker feeding the borrower class.
        s.volTracker = new VolatilityTracker(IVolPriceSource(address(s.oracle)));
        // Founder proportional vest (PORT-ONLY): FOUNDER env selects the
        // founder address; defaults to a representative non-zero address so
        // the sim exercises the founder paths. Set the REAL founder wallet
        // before mainnet.
        s.vesting =
            new Vesting(owner, gov, IERC20(address(s.mbrn)), 10_000_000e18, vm.envOr("FOUNDER", SIM_FOUNDER));

        // R76: Staking and Governance are NOT deployed (see the header).

        LtvDisco.Config memory dcfg = LtvDisco.Config({
            // Defense-in-depth vs the LTV-M-03 dust-saturation attack: block
            // dust MBRN deposits at the door (1 MBRN floor). The load-bearing
            // fix is the renounce-proof `MIN_DISCO_LTV_SUPPLY` code constant in
            // `queryAverageLTV`; this config layer is set pre-renounce as a
            // second gate. Zero here would let a 1-wei deposit through.
            minimumDeposit: 1e18,
            unstakingPeriod: 7 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 7 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 7 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16,
            maxManagementFee: 1e18
        });
        s.disco = new LtvDisco(owner, gov, IERC20(address(s.mbrn)), IERC20(address(s.cdt)), dcfg);

        // ACQUISITION REMOVED (protocol-owner ruling): the Acquisition organ is
        // no longer part of the production deployment. It is NOT deployed, NOT
        // granted MBRN MINTER_ROLE, and every consumer is wired to address(0).
        // Both Transmuter consumers guard on `!= address(0)`
        // (Transmuter.sol:1278, :1450), so the acquisition-routed branches are
        // simply inert. LtvDisco's two `msg.sender != acquisitionContract`
        // gates (LtvDisco.sol:855, :1100) become unreachable, which is the
        // intended outcome — `depositOnBehalf` and its sibling are acquisition-
        // only entrypoints with no other caller.
        //
        // NOTE for anyone reviving this: contracts/Acquisition.sol has two
        // known defects that must be fixed first — it never takes custody of
        // deposit tokens (no transfer/transferFrom anywhere), and
        // `sendAcquisitionRewardsToDisco` mints MBRN to itself without the
        // second forwarding call that Rust performs
        // (membrane-core cdp acquisition/src/contract.rs:1263-1274).

        Transmuter.TConfig memory tcfg = Transmuter.TConfig({
            discounts_contract: address(s.discounts),
            cdp_contract: address(s.cdp),
            collateral_contract: address(s.collateral),
            acquisition_contract: address(0), // acquisition organ removed from the deployment
            revenue_distributor: address(s.revdist),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 5e14, // flat 5 bp on public swaps, both directions (T27)
            affiliate_fee: 1e16,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 2e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
        s.transmuter = new Transmuter(owner, gov, tcfg, IERC20(address(s.cdt)), IERC20(s.pairedAsset));

        s.capController = new CapController(address(s.transmuter));

        // Pin the exact borrower-wrapper lineage before any CuratorVault
        // factory exists. CuratorVault cap activation consults this immutable
        // factory and accepts only its funded, ownerless, upgrade-frozen vaults.
        s.dvFactory = new DeploymentVaultFactory(
            owner,
            gov,
            address(s.cdt),
            s.pairedAsset,
            address(s.transmuter),
            address(s.engine),
            address(s.cdp),
            address(s.sellWall)
        );
        s.dv4626Implementation = address(new DeploymentVault4626());
        s.dvAaveV3Implementation = address(new DeploymentVaultAaveV3());
        s.dvYearnV2Implementation = address(new DeploymentVaultYearnV2());
        s.dvUsdeImplementation = address(new DeploymentVaultUSDe());
        s.dvFactory.registerImplementation(bytes32("erc4626"), s.dv4626Implementation);
        s.dvFactory.registerImplementation(bytes32("aave-v3"), s.dvAaveV3Implementation);
        s.dvFactory.registerImplementation(bytes32("yearn-v2"), s.dvYearnV2Implementation);
        s.dvFactory.registerImplementation(bytes32("susde"), s.dvUsdeImplementation);

        // Keep the current CuratorVault/RuleVaultFactory primary path for carry.
        // DiscoVault and TrancheVault add their distinct pooled products.
        (address curatorCodeHead, address curatorCodeTail) = _deployCuratorInitCodeStores();
        s.curatorFactory = new RuleVaultFactory(
            new LqBidderDeployer(),
            address(s.dvFactory),
            address(new CuratorIncentiveFacet()),
            curatorCodeHead,
            curatorCodeTail,
            address(new CuratorCarryLedger()),
            address(new BridgeRecoveryLedger())
        );
        s.curatorRegistry = new CuratorRegistry(owner, gov, IERC20(address(s.cdt)));
        s.curatorAllocator =
            new CuratorAllocator(s.curatorRegistry, address(s.cdt), address(s.transmuter.pairedAsset()));
        s.cdpRouter = new CdpRouter(address(s.cdp), address(s.cdt), address(s.curatorAllocator));

        // ---------- roles ----------
        // CDT: debt mints on borrow; cdp/debt/liqQueue/revdist all burn at runtime
        // (queue consumes bidder CDT; revdist.absorbFromReserve burns the reserve).
        // The core script omits the liqQueue + revdist BURNER grants — a latent
        // runtime gap this full deploy closes.
        s.cdt.grantRole(s.cdt.MINTER_ROLE(), address(s.debt));
        s.cdt.grantRole(s.cdt.BURNER_ROLE(), address(s.cdp));
        s.cdt.grantRole(s.cdt.BURNER_ROLE(), address(s.debt));
        // N4: the ESCROW performs the liquidation burn now (it holds the CDT),
        // so the role follows custody. The queue keeps the grant because the
        // escrow burns the VIRT draw *from the queue's* transient balance, and
        // pre-existing tooling asserts the queue holds it.
        s.cdt.grantRole(s.cdt.BURNER_ROLE(), address(s.liqQueue));
        s.cdt.grantRole(s.cdt.BURNER_ROLE(), address(s.liqEscrow));
        s.cdt.grantRole(s.cdt.BURNER_ROLE(), address(s.revdist));
        // MBRN mint rights go ONLY to the organs that call `Tokenfactory.mint`
        // on it. Acquisition is no longer deployed, so it is NOT granted
        // MINTER_ROLE — a non-deployed organ holding mint rights is the worst
        // of both worlds.
        // R62: Vesting mints in three functions (`withdrawUnlocked`,
        // `withdrawVestedUnlocked`, `withdrawFounderUnlocked`) and held no
        // role, so every vesting and founder withdrawal reverted. Auction
        // sells MBRN that Disco already holds and has no mint call, so it
        // holds no role any more.
        s.mbrn.grantRole(s.mbrn.MINTER_ROLE(), address(s.vesting));
        // PointsSystem mints the 100k/month emissions on claim; the epoch
        // pie is the supply cap (claim formula bounds each class's mint).
        s.mbrn.grantRole(s.mbrn.MINTER_ROLE(), address(s.points));

        // ---------- cross-organ wiring (post-deploy, no timelock) ----------
        _wire(owner, s);

        // ---------- deploy-conformance gate ----------
        // REMOVED (revenue collect-on-repay port): the old gate probed
        // `distribute(bytes32("CDT"))` and required a `ZeroAmount` revert,
        // on the reasoning that the selector was reachable only after a
        // successful zero-drain pull through RevDist → Cdp.debtContract() →
        // Debt.takeRevenue. That chain no longer exists — `takeRevenue` and
        // the basket auto-pull are both deleted — so the probe had become
        // VACUOUS: `epochRevenueAccumulation[bytes32("CDT")]` is now
        // permanently zero, making the revert unconditional and independent
        // of any wiring. It would have passed on a completely mis-wired
        // system.
        //
        // Its INTENT (catch a cross-organ break at deploy time rather than
        // in production) is preserved by the two new links asserted in
        // `_assertConformance` — see the revenue-path block there. The
        // end-to-end behaviour is covered by
        // test/integration/RevenueDistributionIntegration.t.sol.
        _assertConformance(s);

        vm.stopBroadcast();

        _assertEngineAcceptsCdp(s);
        _deployed = s;
        _log(s);
    }

    /// @dev N12 two-sided probe (change-control N10: never assert only the
    ///      safe direction). `_assertConformance` proves a NON-Cdp caller is
    ///      refused with `NotCdp`; this proves the Cdp itself is NOT refused
    ///      by that gate — a gate mutated to the wrong principal would pass
    ///      the refusal probe and the `positionView == cdp` equality alike.
    ///      Pranked, so it must run outside the broadcast window. Under
    ///      STATICCALL the accepted call dies later on the reentrancy guard's
    ///      state write with EMPTY revert data, which is exactly what is
    ///      required here: anything but `NotCdp`.
    function _assertEngineAcceptsCdp(Sys memory s) internal {
        vm.prank(address(s.cdp));
        (bool ok, bytes memory ret) = address(s.engine).staticcall(
            abi.encodeWithSignature("liquidate(uint256,address,address)", uint256(1), address(1), address(1))
        );
        require(
            !ok && !(ret.length == 4 && bytes4(ret) == LiquidationEngine.NotCdp.selector),
            "DEPLOY: engine.liquidate must ACCEPT the Cdp caller (N12 two-sided)"
        );
    }

    function _deployCuratorInitCodeStores() internal returns (address headStore, address tailStore) {
        bytes memory full = type(CuratorVault).creationCode;
        uint256 cut = (full.length + 1) / 2;
        bytes memory head = new bytes(cut);
        bytes memory tail = new bytes(full.length - cut);
        for (uint256 i; i < cut; i += 32) {
            assembly ("memory-safe") { mstore(add(add(head, 32), i), mload(add(add(full, 32), i))) }
        }
        for (uint256 i; i < tail.length; i += 32) {
            assembly ("memory-safe") { mstore(add(add(tail, 32), i), mload(add(add(full, 32), add(cut, i)))) }
        }
        headStore = address(new CuratorVaultInitCodeStore(head));
        tailStore = address(new CuratorVaultInitCodeStore(tail));
    }

    function _wire(address owner, Sys memory s) internal {
        // Collateral: wire LtvDisco as BOTH the disco oracle (queryAverageLTV
        // source for `currentMaxLTV`) AND the ltvDisco contract (authorized
        // `lowerLTV` caller). They are the same LtvDisco instance. Passing
        // `address(0)` for the oracle here was the LTV-wiring defect: it made
        // `currentMaxLTV` short-circuit to `temp_ltv` forever, killing dynamic
        // LTV for every autonomous asset. `initialize` is one-shot + onlyOwner
        // and the owner renounces post-launch, so a null here is unfixable.
        // Asserted in `_assertConformance`.
        s.collateral.initialize(address(s.disco), address(s.disco));

        // Debt: auction + revdist.
        s.debt.initialize(address(s.auction), address(s.revdist));

        // RevenueDistributor: cdp required; sinks DEFERRED then SET-ONCE wired so
        // any revenue distributed in between is held and flushed on wire.
        s.revdist.initialize(address(s.cdp), address(0), address(0));
        s.revdist.setDiscoExcessYield(address(s.disco));
        s.revdist.setTransmuter(address(s.transmuter));

        // CDP: now that LtvDisco + Transmuter exist, wire them (were 0 in core).
        s.cdp
            .initialize(
                address(s.auction),
                address(s.engine),
                address(s.disco), // ltvDisco
                address(s.oracle),
                address(s.revdist),
                address(s.transmuter), // transmuterJunior
                address(s.transmuter) // transmuterSenior
            );
        s.cdp.registerSupplyCap(WETH, type(uint128).max);
        s.cdp.setAssetToken(WETH, address(s.wethToken));
        _recordListing(WETH, address(s.wethToken));
        s.cdp.setSellWallRouter(address(s.sellWall));
        // D7 (2026-08-15): register the oracle key the credit-price ladder
        // reads. `Cdp.ConstructorParams` has NO cdtDenom field and
        // `Cdp.initialize` does not set it — `setCdtDenom` is the ONLY writer
        // (Cdp.sol:1011) and, until this line, NOTHING in the repo called it.
        // Leaving it zero does not revert: `_creditPriceForController` skips
        // the oracle and silently serves `creditPriceSnapshot` (1e18), so
        // every credit-price-dependent path runs on a constant that is
        // indistinguishable from a live feed reading exactly peg. Asserted in
        // `_assertConformance`. NOTE: the `cdtDenom: bytes32("CDT")` a few
        // lines below the `new Cdp(...)` above is `Auction.Config`'s field,
        // not the CDP's — that adjacency is what hid this.
        s.cdp.setCdtDenom(bytes32("CDT"));

        // Peg-debt swap leg (Q26-V1 / Q41-M1, 2026-10-28). `transmuterForPeg`
        // is written ONLY by `Cdp.setTransmuterForPeg` (owner-only, NOT
        // set-once) — `Cdp.initialize` wires `transmuterJunior/Senior`, not
        // this slot. Left zero, every `increaseDebt(..., pegDebt=true)` reverts
        // `TransmuterNotWired` (Cdp `_increaseDebt` STEP 1), so the peg-borrow
        // path was dead on every deployment this script produced. It is the
        // SAME Transmuter instance as the junior/senior absorbers (its
        // `cdp_contract` is this CDP, which is what lets the CDT->paired swap
        // pass the STEP-1 restriction). Must land before checklist F renounces
        // ownership: after that the slot is frozen. Asserted in
        // `_assertConformance`.
        s.cdp.setTransmuterForPeg(address(s.transmuter));

        // Auction: wire its bad-debt MBRN-sale sinks.
        s.auction
            .initialize(
                address(s.cdp), // cdpShortfallHandler
                address(s.debt), // debtBurnSite
                address(s.disco), // ltvDiscoContract
                address(s.disco), // ltvDiscoSink
                address(s.revdist) // revenueRouter
            );

        // LiqQueue: the ENGINE is the caller of q.liquidate, not the CDP.
        s.liqQueue.initialize(address(s.engine));
        s.liqQueue.addQueue(WETH, LQ_MAX_PREMIUM, LQ_BID_THRESHOLD, IERC20(address(s.wethToken)));

        // LiquidationEngine: CDP is positionView + feeExtractor; transmuter for assign.
        s.engine
            .initialize(
                address(s.cdp), // badDebtSink
                address(0), // debtAuction (dropped; bad debt → cascade)
                address(s.cdp), // feeExtractor
                address(s.liqQueue),
                address(s.cdp), // positionView
                address(s.transmuter) // transmuterAssign
            );
        // AAW-R3: permissionless bootstrap calls all three organs as Disco.
        // Wiring only their owner paths lets genesis pass but bricks the first
        // autonomous collateral after renounce (engine rejects NotOwner).
        s.disco.setLiqQueueContract(address(s.liqQueue));
        s.liqQueue.setLtvDiscoContract(address(s.disco));
        s.engine.setLtvDiscoContract(address(s.disco));
        s.engine.setCdtToken(IERC20(address(s.cdt)));
        s.engine.setCollateralToken(WETH, IERC20(address(s.wethToken)));

        // Launch collateral (carry GTM) — each asset onboards only when its
        // token address is provided via env, so sims skip this entirely.
        _onboardLaunchAsset(s, SUSDS, SUSDS_MAX_LTV, SUSDS_SUPPLY_CAP, SUSDS_LTV_CAP,
            vm.envOr("SUSDS_TOKEN", address(0)));
        _onboardLaunchAsset(s, SYRUPUSDC, SYRUPUSDC_MAX_LTV, SYRUPUSDC_SUPPLY_CAP, SYRUPUSDC_LTV_CAP,
            vm.envOr("SYRUPUSDC_TOKEN", address(0)));
        _onboardLaunchAsset(s, SCRVUSD, SCRVUSD_MAX_LTV, SCRVUSD_SUPPLY_CAP, SCRVUSD_LTV_CAP,
            vm.envOr("SCRVUSD_TOKEN", address(0)));

        // Vesting one-shot wiring. (Staking and Governance are not deployed, R76.)
        // Vesting's only wiring arg is the neutron proxy (unset on this chain).
        s.vesting.initialize(address(0));

        // LtvDisco core peers are required for collateral registration and
        // route voting. The V3 route source is REQUIRED on mainnet (see the
        // UNISWAP V3 ROUTE SOURCE block) and optional elsewhere.
        (address v3Factory, address v3Weth, address[] memory quoteTokens) = _v3RouteSource();
        s.disco.initialize(
            address(0), // acquisition organ removed from the deployment
            address(s.auction),
            address(s.cdp),
            address(s.collateral), // collateralStream1: autonomous registration
            address(0), // emissionsVoting
            address(s.engine), // liquidationEngine
            address(s.oracle), // oracleStream1: canonical route destination
            address(s.points),
            quoteTokens,
            address(s.revdist),
            v3Factory,
            v3Weth
        );

        // Authorize Disco route pushes before launch control is renounced.
        s.oracle.initialize(address(s.disco));

        // LTV-M-03 defense-in-depth: set an explicit, auditable per-asset Disco
        // supply floor for the genesis collateral while the onlyOwner setter is
        // still live (pre-renounce). The renounce-proof `MIN_DISCO_LTV_SUPPLY`
        // code constant already floors every asset; this makes the WETH floor
        // visible at the deploy layer and can be raised per the risk model once
        // MBRN price is known. Asserted nonzero in `_assertConformance`.
        s.disco.setAssetLtvSupplyFloor(WETH, MembraneConstants.MIN_DISCO_LTV_SUPPLY);

        // Transmuter ↔ CapController back-wire; LtvDisco bootstrap stream.
        s.transmuter.initialize(address(s.disco), address(s.capController));

        // PointsSystem wiring (allowlist setters retired with the owner-gated
        // surface — auth is one-shot immutable addresses now). LtvDisco's
        // side was already wired via its initialize above; the CDP hook is
        // net-new one-shot wiring.
        s.points
            .initialize(
                address(s.cdp),
                address(s.disco),
                address(s.transmuter),
                address(s.volTracker),
                address(s.curatorRegistry)
            );
        s.cdp.setPointsSystem(address(s.points));
        // Reverse wiring: listed vaults read the points address off the
        // registry to award curator fees as RiskManager weight.
        s.curatorRegistry.setPointsSystem(address(s.points));
        // Transmuter reports realized tranche appreciation as Lender-class
        // points for depositors and their affiliates (POINTS ONLY, no funds).
        s.transmuter.setPointsSystem(address(s.points));
        // SacrificeLedger satellite (docs/SACRIFICE-TITHE-LEDGER.md):
        // keeper-free fee-sacrifice tithe ledger. SET-ONCE both directions.
        s.sacrificeLedger = new SacrificeLedger();
        s.sacrificeLedger.initialize(address(s.transmuter), address(s.points));
        s.transmuter.setSacrificeLedger(address(s.sacrificeLedger));

        // W6 Stage 3 (HP-45/46/47/49/51) transmuter-as-liquidator backstop —
        // its own frame, deliberately BEFORE the curator/HP-41 frames so it
        // never touches their wiring.
        _wireLiquidationBackstop(s);

        // Curator layer wiring lives in its own frame (_wireCurator) to keep
        // _wire's stack margin comfortable under coverage instrumentation.
        _wireCurator(s);

        // W5 (HP-41) deposit-pro-rata supply-cap voting lives in its own frame.
        _wireCapVoting(s);

        // W7 (§A12 HP-58/59) automated rule-based curator flagships — its own
        // frame, AFTER the curator layer is initialized, and touches NONE of the
        // existing curator/HP-41/backstop wiring above.
        _wireRuleVaults(s);

        // Carry-spine (CS-1, PORT-ONLY N4, docs/CARRY-SPINE-DESIGN.md): the
        // borrower deployment surface. Before this frame the DeploymentVault
        // wrapper family was never in the canonical deploy at all — deployed
        // debt could not be zero-rated in the shipped system.
        _wireCarrySpine(owner, s);
        _wireCustody(s);
    }

    /// @dev Carry-spine (CS-1/CS-2, PORT-ONLY N4): deploy the permissionless
    ///      DeploymentVault wrapper factory with the four audited templates.
    ///      Rate eligibility is deliberately absent here: Cdp gets deployed
    ///      principal only from the reciprocally wired CuratorAllocator.
    function _wireCarrySpine(address owner, Sys memory s) internal {
        // Exercise a real paired-asset CuratorVault listing and its recall wire.
        // CuratorRegistry.list() provides factory provenance; the allocator's
        // measured principal, not this vault or the DeploymentVaultFactory,
        // decides whether a borrower amount is deployed.
        CuratorVault coverageVault = CuratorVault(
            s.curatorFactory
                .createCuratorVault(
                    CuratorVault.CoreParams({
                        owner: msg.sender,
                        asset: s.pairedAsset,
                        name: "Containment Coverage Vault",
                        symbol: "ccvUSD",
                        cdt: address(s.cdt),
                        registry: address(s.curatorRegistry),
                        drawTracker: address(s.transmuter),
                        revenueDistributor: address(s.revdist),
                        timelock: 1 days,
                        bufferTargetWad: 0
                    }),
                    keccak256("CS3.containment.coverage")
                )
        );

        // C5: this vault is registered in `Cdp.p.deployedTo[]`, which is ALSO
        // the set the LiquidationEngine recalls from — so it must be recallable
        // or the first liquidation bans it and releases the coverage stamp.
        // OWNER RULING 2026-09-07: `setCdpContract` is now the SINGLE wire and
        // carries both roles — the R4 poke target AND the authority the
        // `onlyLiquidationEngine` gate derives from. `setLiquidationEngine` is
        // deleted: a setter that ACCEPTS an engine address is an operator-error
        // surface on the only path that burns a depositor's shares (HP-A19).
        // One SET-ONCE call, no ordering constraint, nothing to mis-type.
        coverageVault.setCdpContract(address(s.cdp));

        // CuratorVault ownership exists only for construction-time wiring.
        // The deployer self-accepts the explicit curator role, removes the
        // temporary owner, and only then enters factory-backed admission.
        coverageVault.setCurator(owner);
        coverageVault.renounceOwnership();

        s.curatorRegistry.list(address(coverageVault));

        // HP-A19 promises these are deploy-fatal, so they are. An unresolvable
        // LE makes the vault un-recallable, which the LE punishes with a global
        // ban that RELEASES the coverage stamp; an unset Cdp additionally
        // disables the R4 poke and retro-charges a full window on every
        // withdrawal. Both are invisible at runtime — exactly the shape
        // 315db6e3 made fatal.
        require(coverageVault.cdpContract() == address(s.cdp), "DEPLOY: coverage vault cdpContract unwired");
        require(coverageVault.owner() == address(0), "DEPLOY: coverage vault owner not renounced");
        require(coverageVault.curator() == owner, "DEPLOY: coverage vault curator not accepted");
        require(
            s.curatorFactory.isFactoryVault(address(coverageVault)), "DEPLOY: coverage vault ownerless admission failed"
        );
        _assertBridgeRecoveryBinding(s.curatorFactory, address(coverageVault));
        // The DERIVATION, not a stored copy: the vault reads
        // `Cdp.liquidationEngine()` live, so this asserts the whole chain
        // vault -> Cdp -> engine. A Cdp wired to the wrong engine is now
        // deploy-fatal HERE too, which a stored-address assertion could not see.
        require(
            coverageVault.liquidationEngine() == address(s.engine),
            "DEPLOY: coverage vault resolves the wrong LiquidationEngine"
        );

        // Listing is the accepted-template provenance gate. Redemption
        // exposure remains an economic/ladder property, not an interest-rate
        // authority.
        require(s.curatorRegistry.isListed(address(coverageVault)), "DEPLOY: coverage vault not listed");
        require(
            s.curatorRegistry.incentivesEnabled(address(coverageVault)), "DEPLOY: coverage vault incentives disabled"
        );
        require(
            s.curatorRegistry.redemptionExposed(address(coverageVault)), "DEPLOY: coverage vault not redemption-exposed"
        );
    }

    function _assertBridgeRecoveryBinding(CuratorVaultFactory factory, address vault) internal view {
        address bridgeEscrow = factory.bondEscrowOf(vault);
        address recovery = factory.bridgeRecoveryLedgerOf(vault);
        require(bridgeEscrow.code.length != 0 && recovery.code.length != 0, "DEPLOY: bridge recovery missing");
        require(
            address(CuratorBondEscrow(bridgeEscrow).bridgeRecoveryLedger()) == recovery,
            "DEPLOY: bridge recovery escrow mismatch"
        );
        BridgeRecoveryLedger recoveryLedger = BridgeRecoveryLedger(recovery);
        require(
            recoveryLedger.initialized() && recoveryLedger.factory() == address(factory)
                && recoveryLedger.vault() == vault && recoveryLedger.authorized() == bridgeEscrow
                && recoveryLedger.implementationSelf() == factory.bridgeRecoveryLedgerImplementation(),
            "DEPLOY: bridge recovery binding mismatch"
        );
    }

    /// @dev Per-position issuer-freeze custody (PORT-ONLY N4,
    ///      specs/FROZEN_COLLATERAL.md). BOTH branches that built this
    ///      subsystem left it entirely unwired here — zero references — so the
    ///      canonical deploy shipped a system in which `Cdp._custodyFor`
    ///      reverts `CustodyImplUnset` on the first custodied deposit and
    ///      `Auction.startBlacklistAuction` reverts `BlacklistAuctionDisabled`
    ///      forever. The whole freeze/auction pipeline was dead on mainnet
    ///      while every unit test passed, because each test wires its own
    ///      stack. That is precisely the gap this deploy-conformance gate
    ///      exists to catch.
    function _wireCustody(Sys memory s) internal {
        // The clone implementation. EIP-1167 proxies bake this address into
        // their runtime code, so an already-minted clone can never be
        // repointed — see CAPITAL_LOSS_SURFACE row CU-2.
        s.positionCustodyImpl = new PositionCustody();
        s.cdp.setUsdcCustodyImpl(address(s.positionCustodyImpl));

        // The clone FACTORY + recycler live on Collateral (Cdp is far over
        // EIP-170, Collateral has headroom). Without this call the CDP falls
        // back to minting clones locally and `releaseClone` is a no-op, so
        // every closed or demoted position strands a clone that EIP-6780 makes
        // impossible to reclaim — clone count would ratchet with CUMULATIVE
        // positions instead of with concurrently-isolated ones. Wiring is
        // CREATE-ONCE on Collateral's side, hence exactly one call, here.
        // MUST pass the SAME impl as the CDP's slot above: `_assertConformance`
        // pins them together, because a split between the two would mean the
        // fallback path and the recycler mint different implementations.
        s.collateral.wireCustody(address(s.cdp), address(s.positionCustodyImpl));

        // The Auction -> CDP seam the blacklist pipeline calls back through
        // (`isPositionCollateralFrozen` / `quoteFrozenAuction` /
        // `extractFrozenCollateral` / `routeFrozenToBadDebt`). Without it
        // `startBlacklistAuction` reverts `BlacklistAuctionDisabled`, which
        // also makes `routeFrozenToBadDebt` (onlyAuction) unreachable — so a
        // frozen position would have no write-off path at all.
        s.auction.setCdpBlacklistExtraction(address(s.cdp));

        // R75 — the recipient of an unsold frozen custody clone.
        // `Cdp.routeFrozenToBadDebt` detaches the clone to `protocolTreasury`,
        // or to `owner` when that is unset. After the owner renounces, `owner`
        // is zero and `PositionCustody.detach` reverts on zero, so a frozen
        // position that no auction sold could never be written off. The
        // setter is `onlyOwner`, so it must be called HERE.
        // Owner ruling 2026-11-19: "the Treasury address should be created at
        // deploy since no one owns it." So the script creates the treasury and
        // reads NO environment value for it. `ProtocolTreasury` has no owner.
        // Its claim path stays shut until a sink is attached (checklist K).
        s.protocolTreasury = new ProtocolTreasury(address(s.cdp));
        s.cdp.setProtocolTreasury(address(s.protocolTreasury));

        // NOTE — no per-denom custody call here, and none is needed any more.
        // CUSTODY IS DEFAULT-ON (owner ruling 2026-09-18): "we cannot trust
        // depositors or curators to flag an asset as blacklistable, and they
        // may not even know — so detection stays abstract and we custody
        // everything." `Cdp.isCustodiedDenom(denom)` is a DERIVED predicate,
        // `assetToken[denom] != 0`, so every denom this script wires an ERC20
        // for (`setAssetToken`, above and in `_onboardAsset`) is custodied the
        // moment it becomes depositable.
        //
        // THIS SUPERSEDES the old deferred-registration note. That note argued
        // isolation should stay inert until a risk judgement was made per
        // denom. The ruling rejects the premise: which assets carry an issuer
        // freeze is NOT knowable ex ante, which is exactly why the default
        // must be protective. The old note also relied on the registration
        // being "one `setCustodiedDenom` call away" — but that call was
        // `onlyOwner` with no timelock field, so after `renounceOwnership` it
        // was zero calls away from nobody: an autonomously onboarded asset
        // could never be custodied at all.
        //
        // The subsystem is not "wired and broken" by being on: the
        // CUSTODY_VALUE_FLOOR work means a first deposit still pulls into the
        // shared pool under the ordinary "approve the CDP" flow and the CDP
        // migrates the funds itself on promote (Cdp `_reconcileCustody`); the
        // approve-the-CLONE path only ever applies to a position that is
        // ALREADY isolated, and `ensureUsdcCustody` respects the same $5
        // floor. `_wireCustody` above is what makes default-on safe, and
        // `_assertConformance` makes an unset `cdp.usdcCustodyImpl()`
        // deploy-fatal, so the clone source can never be missing in
        // production.
        //
        // THERE IS NO REMAINING LEVER, and that is the headline for this
        // deploy: NOTHING about custody has to be done before
        // `renounceOwnership`, and nothing about it can be done after. The
        // opt-OUT (`setCustodyExempt`) that briefly stood here was removed the
        // same day by a follow-on owner ruling — "there is no need for
        // exemptions" — so custody is a code property, not configuration, and
        // there is no launch-window checklist item for it and no way to
        // mis-configure it.
        //
        // That removal also CLOSED a capital-loss path rather than merely
        // retiring an unused knob. `withdraw` and `closePosition` pick their
        // payout source from `isCustodiedDenom(d)` (STEP 3 / STEP 6) BEFORE
        // reconciling custody (STEP 3.5 / STEP 6.5), so any flip of that
        // predicate from true to FALSE while positions still held the denom in
        // clones would have paid the withdrawer from the SHARED POOL while the
        // funds sat in the clone. `setCustodyExempt` was the only thing that
        // could produce such a flip; `Cdp.setAssetToken` is create-once
        // (`AssetTokenAlreadyWired`), so the predicate is now MONOTONIC and
        // the flip is unreachable. See `specs/CAPITAL_LOSS_SURFACE.md` rows
        // CU-1 / CU-6.
    }

    /// @dev W6 Stage 3 (PORT-ONLY N4, docs/W6-TRANSMUTER-LIQUIDATOR-DESIGN.md):
    ///      deploy the LqProfileRegistry depth ledger + the TranchePotAdapter
    ///      (ILqPot over the transmuter's CDT balance) and wire the
    ///      elect→fill→claim graph. All SET-ONCE / owner calls; the frame
    ///      is self-contained and disturbs no other organ's wiring.
    ///
    ///      HP-49 (SUPERSEDES HP-45): the consumer is the **LiquidationQueue**,
    ///      not the LiquidationEngine. A tranche depositor's election is an
    ///      ORDINARY PER-USER BID inside the queue's own premium slots, so the
    ///      queue is the registry's `liquidator`, the transmuter's
    ///      `liquidationConsumer`, and the ledger the depositor's bids live in.
    ///      There is NO recycle sink (owner, 2026-07-22: won collateral belongs
    ///      to the depositor). The engine's bytecode is UNCHANGED.
    /// @notice Onboard one launch-collateral asset via the owner path (no
    ///         90-day window). Skipped when `token == address(0)` (sim runs)
    ///         or when the asset's supply cap is 0 (blocked pending a fix —
    ///         see the LAUNCH COLLATERAL activation gates above).
    /// @dev    Oracle wiring is NOT done here: each asset still needs its
    ///         price source installed per checklist §C (for these share
    ///         tokens, the ERC-4626 unwrap adapter) before borrowing works —
    ///         getPrice() reverts until then, which is the intended failsafe.
    function _onboardLaunchAsset(
        Sys memory s,
        bytes32 denom,
        uint256 maxLtv,
        uint256 supplyCap,
        uint256 ltvCap,
        address token
    ) internal {
        if (token == address(0) || supplyCap == 0) return;
        Collateral.AssetParams memory p;
        p.denom = denom;
        p.temp_ltv = maxLtv;
        // SCI-A1: a no-delay listing (cap above the 90% hard cap) carries NO
        // window (Collateral reverts `NoDelayAssetHasWindow` otherwise). The
        // cap is immutable.
        p.max_ltv_cap = ltvCap;
        p.max_threshold_to_delay = ltvCap > MembraneConstants.MAX_LTV_HARD_CAP ? 0 : LAUNCH_THRESHOLD_TO_DELAY;
        p.oracle_source = address(s.oracle);
        p.enabled = true;
        s.collateral.addAssetAtInstantiate(p);
        s.cdp.registerSupplyCap(denom, supplyCap);
        s.cdp.setAssetToken(denom, token);
        _recordListing(denom, token);
        s.liqQueue.addQueue(denom, LQ_MAX_PREMIUM, LQ_BID_THRESHOLD, IERC20(token));
        s.engine.setCollateralToken(denom, IERC20(token));
        // LTV-M-03 per-asset Disco supply floor, set while the onlyOwner setter
        // is live (pre-renounce). Owner-ruled 2026-09-20: the code minimum is
        // the number — Disco supply follows the asset's yield, so a pool this
        // small means nobody is using the asset as collateral. Below the floor
        // `currentMaxLTV` falls back from the cap to `temp_ltv`; borrower
        // notice comes from the 14-day unstaking period (stake leaves only at
        // `completeUnstake`) and from the LTV-decrease delay tracked as a
        // follow-up. Asserted nonzero in `_assertConformance`.
        s.disco.setAssetLtvSupplyFloor(denom, MembraneConstants.MIN_DISCO_LTV_SUPPLY);
    }

    /// @dev Conformance leg for the immutable LTV cap. Skips assets this run
    ///      did not onboard (token env unset / cap 0). A no-delay listing must
    ///      also read back a ZERO delay window.
    function _assertLtvCap(Sys memory s, bytes32 denom, uint256 expectedCap) internal view {
        if (!s.collateral.assetExists(denom)) return;
        require(
            s.collateral.ltvCap(denom) == expectedCap,
            "DEPLOY: collateral.ltvCap != declared cap -- IMMUTABLE, redeploy required"
        );
        require(
            !s.collateral.noDelay(denom) || s.collateral.currentThresholdToDelay(denom) == 0,
            "DEPLOY: no-delay listing carries a delay window"
        );
        require(
            !s.collateral.noDelay(denom) || s.disco.assetLtvSupplyFloor(denom) != 0,
            "DEPLOY: no-delay listing has no Disco supply floor -- dust could peg it to its cap"
        );
        // OWNER RULING 2026-09-22 (LTV change cap): every listed asset MUST
        // have its glide seeded. An UNSEEDED asset is not merely un-glided —
        // `currentMaxLTV` degrades to `targetMaxLTV`, i.e. back to the
        // instant-jump behaviour this ruling removes, and it does so SILENTLY.
        // `_registerAsset` seeds on every path, so a failure here means a new
        // registration path was added without one.
        Collateral.LtvGlide memory g = s.collateral.ltvGlideOf(denom);
        require(g.seeded, "DEPLOY: asset LTV glide unseeded -- max LTV would jump instead of gliding");
        require(uint256(g.applied) == _tempLtvOf(s, denom), "DEPLOY: asset LTV glide did not seed at temp_ltv");
        require(g.committed == 0, "DEPLOY: asset LTV glide armed at deploy -- nothing should be in flight");
        require(s.collateral.currentMaxLTV(denom) <= expectedCap, "DEPLOY: glided max LTV above the listing cap");
    }

    /// @dev The registered `temp_ltv` for `denom`. Pulled out so the glide
    ///      conformance check above reads the same field `_registerAsset`
    ///      seeds from.
    function _tempLtvOf(Sys memory s, bytes32 denom) internal view returns (uint256 tempLtv) {
        (, tempLtv,,,,,) = s.collateral.assets(denom);
    }

    /// @notice Record one CDP asset listing for the injectivity conformance leg.
    /// @dev    Called IMMEDIATELY AFTER each `s.cdp.setAssetToken(...)`, never
    ///         before: a listing that reverts (`AssetTokenAlreadyWired` /
    ///         `TokenAlreadyWired`) aborts the script, and a listing that was
    ///         never attempted (skipped launch asset) must not be recorded, or
    ///         the conformance leg would assert against a denom the CDP has
    ///         never heard of.
    function _recordListing(bytes32 denom, address token) internal {
        launchDenoms.push(denom);
        launchTokens.push(token);
    }

    /// @notice The Uniswap V3 route source LtvDisco enumerates autonomous
    ///         assets against: mainnet canonical defaults on chainid 1, zero
    ///         elsewhere, env-overridable everywhere.
    function _v3RouteSource() internal view returns (address factory, address weth_, address[] memory quotes) {
        bool mainnet = block.chainid == 1;
        address[] memory defaultQuotes;
        if (mainnet) {
            defaultQuotes = new address[](3);
            defaultQuotes[0] = USDC_MAINNET;
            defaultQuotes[1] = USDT_MAINNET;
            defaultQuotes[2] = DAI_MAINNET;
        }
        factory = vm.envOr("V3_FACTORY", mainnet ? UNIV3_FACTORY_MAINNET : address(0));
        weth_ = vm.envOr("V3_WETH", mainnet ? WETH_MAINNET : address(0));
        quotes = vm.envOr("V3_QUOTE_TOKENS", ",", defaultQuotes);
        // A factory with NO quote set is strictly worse than no factory: BA-3
        // enumerates nothing and BA-6's atomic gate then rejects EVERY
        // bootstrap (`BootstrapOracleRouteFailed`), swallowed silently by
        // Transmuter.enterVault's try/catch. Refuse the half-config on any chain.
        require(factory == address(0) || quotes.length != 0, "DEPLOY: V3_FACTORY set without V3_QUOTE_TOKENS");
    }

    function _wireLiquidationBackstop(Sys memory s) internal {
        // Adapter reports raw usable pot CDT (cdt.balanceOf(transmuter)); the
        // registry applies the HP-47 80% haircut + never-overstate clamp.
        s.tranchePotAdapter = new TranchePotAdapter(address(s.cdt), address(s.transmuter));
        // Reuse the system governance the engine was constructed with (owner ≠
        // governance is enforced by _initAccessControl).
        s.lqRegistry = new LqProfileRegistry(msg.sender, s.engine.governance());

        // F1 external-pot mode: fills draw against the adapter's usableCdt view
        // (min-of the internal pot is bypassed — the transmuter pot is the
        // backing). SET-ONCE.
        s.lqRegistry.initialize(address(s.tranchePotAdapter));
        // HP-49: the LIQUIDATION QUEUE is the sole liquidation caller of the
        // registry (G10) — it consumes virtual depth from inside its own slot
        // walk, at the premium the depositor elected.
        s.lqRegistry.setLiquidator(address(s.liqQueue));
        // The transmuter is the sole virtual-seeder (SET-ONCE) — toggleLqBid
        // pushes aggregate virtual depth per (asset, tier).
        s.lqRegistry.setVirtualSeeder(address(s.transmuter));

        // Transmuter side (Stage 1/2 setters, SET-ONCE): where toggleLqBid seeds
        // the registry, and who may draw pot CDT for a fill. HP-49: the queue.
        s.transmuter.setLqRegistry(address(s.lqRegistry));
        s.transmuter.setLiquidationConsumer(address(s.liqQueue));

        // Queue side: point the virtual-bid seam at the registry + transmuter
        // (SET-ONCE). No sink argument — a virtual bid's winnings belong to the
        // DEPOSITOR who funded it and are claimed through the ordinary
        // `claimLiquidations`, exactly like any other bidder's.
        s.liqQueue.setLqBackstop(address(s.lqRegistry), address(s.transmuter));

        // NOTE: no new CDT BURNER_ROLE grant is needed — the queue already burns
        // the CDT it consumes (LiqQueue STEP 5) and already holds the role.
    }

    /// @dev W5 (HP-41, PORT-ONLY N4): deploy the deposit-weighted supply-cap
    ///      voting contract and SET-ONCE wire it as the CDP's authorized voted-
    ///      cap writer. It READS LtvDisco's deposit weights + lock state and the
    ///      HP-40 skin lens, and WRITES the guardrailed (time-committed weight /
    ///      continuous symmetric 20%-per-7d glide / overflow-sanity bound) cap
    ///      into the CDP.
    ///      The vote ledger lives here. R136: LtvDisco calls it on deposit
    ///      changes (`setCapVoteHook`, SET-ONCE), so the vote can keep running
    ///      sums and count every staker.
    ///      docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A7 HP-41.
    function _wireCapVoting(Sys memory s) internal {
        // FrontendLens is still deployed for its other read surfaces; the
        // manager-skin metric it once fed to the voting contract is DELETED
        // (§6 RULED 2026-08-23), so DiscoCapVoting no longer takes the lens.
        s.frontendLens = new FrontendLens(address(s.collateral), address(s.cdp), address(s.auction));
        s.capVoting = new DiscoCapVoting(address(s.disco), address(s.cdp));
        // SET-ONCE: the voting contract becomes the sole voted-cap writer.
        s.cdp.setSupplyCapVoter(address(s.capVoting));
        // R136, SET-ONCE: the LtvDisco tells the vote when a deposit's voting
        // stake, slot or owner changes. The vote keeps running sums and
        // refuses to count anything until this is wired (`HookNotWired`).
        s.disco.setCapVoteHook(address(s.capVoting));
    }

    /// @dev W7 (PORT-ONLY N4, docs/DEPLOYMENT-VAULT-HONEYPOT-DESIGN.md §A12
    ///      HP-55..59): deploy ONE flagship of EACH automated rule-based curator
    ///      template — occupying the honey pot day one (HP-59 bootstrap) — over
    ///      the existing curator/tranche machinery, wired + listed, temporary
    ///      owner removed. Touches NONE of the frozen core: the automation lives in
    ///      the new strategist/wrapper contracts; both ride existing machinery.
    ///
    ///      ROLE COLLAPSE (HP-56): curator + allocator authority → immutable
    ///      strategist rule; owner → address(0); guardian → unnecessary. The
    ///      only human act left was the template audit.
    function _wireRuleVaults(Sys memory s) internal {
        RuleVaultFactory f = RuleVaultFactory(address(s.curatorFactory));

        // ── Template 1: RotationStrategist over a standard CuratorVault ──
        // Two passive CDT venues are the rotation set; the strategist is the
        // vault's SOLE allocator (zero-discretion rule crank).
        PassiveVenue4626 venueA = new PassiveVenue4626(IERC20(address(s.cdt)), "Rotation Venue A", "rvA");
        PassiveVenue4626 venueB = new PassiveVenue4626(IERC20(address(s.cdt)), "Rotation Venue B", "rvB");

        CuratorVault cv = CuratorVault(
            f.createCuratorVault(
                CuratorVault.CoreParams({
                    owner: msg.sender,
                    asset: address(s.cdt),
                    name: "Rotation Strategist Vault",
                    symbol: "rsvCDT",
                    cdt: address(s.cdt),
                    registry: address(s.curatorRegistry),
                    drawTracker: address(s.transmuter),
                    revenueDistributor: address(s.revdist),
                    timelock: 1 days,
                    bufferTargetWad: 0
                }),
                keccak256("W7.rotation.flagship")
            )
        );

        address[] memory venues = new address[](2);
        venues[0] = address(venueA);
        venues[1] = address(venueB);
        RotationStrategist strat = new RotationStrategist(cv, venues, 6 hours, 2000);

        // Finish the Cdp wire and seed caps while the temporary deployer role
        // still exists. The RAISE timelock completes post-launch via the
        // permissionless `acceptCap` + `strat.syncSupplyQueue()` keeper cranks.
        cv.setCdpContract(address(s.cdp));
        cv.setCurator(msg.sender);
        cv.submitCap(address(venueA), 5_000_000e18);
        cv.submitCap(address(venueB), 5_000_000e18);

        // The immutable automation contract becomes the accepted curator,
        // which supplies its allocation authority after the owner is removed.
        // Anyone may relay acceptance; CuratorVault itself pins the pending
        // successor to `strat`, so the relay cannot choose another curator.
        cv.setCurator(address(strat));
        strat.acceptCuratorRole();
        cv.renounceOwnership();

        s.curatorRegistry.list(address(cv));
        require(s.curatorRegistry.incentivesEnabled(address(cv)), "DEPLOY: rotation CuratorVault incentives disabled");
        require(cv.owner() == address(0), "DEPLOY: rotation CuratorVault owner not renounced");
        require(cv.curator() == address(strat), "DEPLOY: rotation strategist not accepted curator");
        require(f.isFactoryVault(address(cv)), "DEPLOY: rotation CuratorVault ownerless admission failed");

        // ── Template 2: LqBidderVault over the WETH senior tranche ──
        // Immutable tier ladder (50/30/20 across tiers 1/2/3), 10% protocol take.
        uint256[] memory tiers = new uint256[](3);
        uint256[] memory weights = new uint256[](3);
        tiers[0] = 1;
        tiers[1] = 2;
        tiers[2] = 3;
        weights[0] = 5e17;
        weights[1] = 3e17;
        weights[2] = 2e17;

        address lqbAddr = f.createLqBidderVault(
            LqBidderVault.Params({
                transmuter: address(s.transmuter),
                cdt: address(s.cdt),
                trancheAsset: WETH,
                junior: false,
                registry: address(s.curatorRegistry),
                liqQueue: address(s.liqQueue),
                sellRouter: address(s.sellWall),
                crankFeeBps: 300,
                // Auction leg (HP-A15): kick at 1.3x oracle, decay to the
                // sale floor over 1 day.
                auctionStartMultWad: 13e17,
                auctionDuration: 1 days,
                name: "LQ Bidder Vault",
                symbol: "lqbCDT",
                tiers: tiers,
                weights: weights
            }),
            keccak256("W7.lqbidder.flagship")
        );
        // Listed + declared like any curator vault; it has NO owner (immutable),
        // so there is nothing to renounce — the rule IS the curator.
        s.curatorRegistry.list(lqbAddr);
        LqBidderVault(lqbAddr).syncDeclaredRate();
    }

    /// @dev Curator layer wiring (PORT-ONLY, W2). The registry gates listing
    ///      on the curator vault factory and routes both legacy loss revenue
    ///      and paired-asset phi through the RevenueDistributor, so both source
    ///      allowlists must be wired. The redemption engine (W3) is the sole
    ///      phi trigger and the sole caller of
    ///      each vault's serveRedemption; it is deployed here and passed as
    ///      `initialize`'s 3rd arg (SET-ONCE — the registry has no setter).
    function _wireCurator(Sys memory s) internal {
        // W3: deploy the redemption engine BEFORE registry.initialize (its 3rd
        // arg wires the sole slasher; there is no post-init setter). G11: the
        // served asset IS the Transmuter's paired asset (USDC) — the single
        // canonical source, so servedAsset == pairedAsset == vault-exit asset by
        // construction. The paired asset is now always wired (see the
        // PAIRED_ASSET resolution in `run`), so the old
        // "denom-stubbed zero ⇒ deploy a throwaway USDC" fallback is gone: it
        // used to mint a SECOND, unrelated USDC that nothing else in the system
        // referenced, which is precisely the split-source-of-truth G11 exists to
        // prevent.
        address served = address(s.transmuter.pairedAsset());
        require(served != address(0), "DEPLOY: transmuter.pairedAsset unwired");
        s.redemptionEngine =
            new RedemptionEngine(address(s.curatorRegistry), address(s.cdt), served, address(s.transmuter));

        s.curatorRegistry
            .initialize(
                address(s.revdist), address(s.curatorFactory), address(s.redemptionEngine), address(s.curatorAllocator)
            );
        // Reciprocal SET-ONCE exposure wiring. Transmuter is the sole writer
        // of the Registry's immediate lender-redemption weight.
        s.curatorRegistry.setTransmuter(address(s.transmuter));
        // Measured-principal carry coverage and liquidation-recall pointers
        // require an exact reciprocal Cdp <-> allocator wire. Both setters are
        // one-shot, so complete this before launch ownership is renounced.
        s.cdp.setCuratorAllocator(address(s.curatorAllocator));
        s.curatorAllocator.setCdp(address(s.cdp));
        s.revdist.setRevenueSource(address(s.curatorRegistry), true);
        s.revdist.setTransmuterOnlyRevenueSource(address(s.curatorRegistry), true);

        // G9/G11: legacy loss revenue is attributed under the SERVED-asset denom
        // (USDC == the Transmuter's `paired_asset_denom`), NOT a vault-derived
        // key. Keying under the old `bytes32("CDT")` stranded ~all slash revenue
        // permanently in the RevenueDistributor's held* ledgers (CDT can never
        // be its own collateral). Set immediately (owner) at wiring time; post-
        // renounce this is governance-adjustable via the
        // "curator.served_asset_denom" timelock field. Enforced against the
        // transmuter's paired denom in `_assertConformance`.
        s.curatorRegistry.setServedAssetDenom(bytes32("USDC"));

        // S5 (wrapped-family consolidation, doc §6): the pooled-disco template
        // family. The DiscoVaultFactory is a SECOND approved listing factory
        // (multi-factory registry — RuleVaultFactory is 140 B from EIP-170 and
        // cannot absorb another embedded init code). Flagship instance created
        // + listed so the sim exercises the whole flow; it self-classifies
        // redemption-INCAPABLE (MBRN-denominated ⇒ the engine walk skips it).
        s.discoFactory = new DiscoVaultFactory();
        s.curatorRegistry.addFactory(address(s.discoFactory));
        s.discoVault = DiscoVault(
            s.discoFactory
                .createDiscoVault(
                    DiscoVault.CoreParams({
                        owner: msg.sender,
                        mbrn: address(s.mbrn),
                        name: "Disco Vault MBRN",
                        symbol: "dvMBRN",
                        registry: address(s.curatorRegistry),
                        disco: address(s.disco),
                        cdt: address(s.cdt)
                    }),
                    keccak256("S5.disco.flagship")
                )
        );
        s.curatorRegistry.list(address(s.discoVault));

        // S6 (wrapped-family consolidation, doc §6, FINAL): the tranche template
        // family — the THIRD approved listing factory. Generalizes LqBidderVault
        // as an aligned (L1-3+G) curator-managed vault over a Transmuter tranche
        // (asset = CDT). Flagship instance created + listed over the WETH senior
        // tranche; it self-classifies redemption-INCAPABLE (CDT-denominated ⇒ the
        // engine walk skips it), replacing the DEAD `transmuterManagerFee` (§4 P4).
        s.trancheFactory = new TrancheVaultFactory(address(new TrancheShareHistory()));
        s.curatorRegistry.addFactory(address(s.trancheFactory));
        s.trancheVault = TrancheVault(
            s.trancheFactory
                .createTrancheVault(
                    TrancheVault.CoreParams({
                        owner: msg.sender,
                        cdt: address(s.cdt),
                        name: "Tranche Vault CDT",
                        symbol: "tvCDT",
                        registry: address(s.curatorRegistry),
                        transmuter: address(s.transmuter),
                        mbrn: address(s.mbrn),
                        trancheAsset: WETH
                    }),
                    keccak256("S6.tranche.flagship")
                )
        );
        s.curatorRegistry.list(address(s.trancheVault));

        // W4: wire the draw tracker's vault-auth source (SET-ONCE, HP-23).
        s.transmuter.setCuratorRegistry(address(s.curatorRegistry));

        // W3: point the CDP adaptive-rate seam at the registry as the avoidance
        // rate source (SET-ONCE, owner). The registry implements
        // IAvoidanceRateSource; until this is wired the CDP falls back to
        // `ratesConfig.baseInterestRate` (HP-35 / HP-35b).
        s.cdp.setAvoidanceRateSource(address(s.curatorRegistry));

        // R16: undeployed-debt stress surcharge, charged by the CDP at accrual
        // time off the controller's cumulative index (SET-ONCE). The gate
        // reads Transmuter util + the redemption engine's shortfall stamp.
        s.stressController =
            new LiquidityStressController(address(s.transmuter), address(s.redemptionEngine));
        s.cdp.setStressController(address(s.stressController));
        // Transmuter liquidity entrypoints (deposit, exit, swap, vault draws,
        // tranche-share redemption) checkpoint the gate before and after.
        s.transmuter.setStressController(address(s.stressController));
    }

    /// @dev Cross-organ authorization conformance — a mis-wire here fails the
    ///      deploy SIM instead of mainnet (bug-to-hardening). Each unit/integration
    ///      test wires its own stack, so only this gate sees the real graph.
    /// @dev Simulation default of the FOUNDER env value.
    address internal constant SIM_FOUNDER = address(0xF04D);

    /// @notice R75 class detector. On chain id 1 the founder (1 % revenue skim,
    ///         9 % vest) must not be the simulation default. Other chains
    ///         (anvil, the CI sim) keep the default. The founder can move
    ///         itself later in two steps, so a real address is enough.
    ///         The protocol treasury is NOT a named recipient any more: the
    ///         script creates it (`_requireOwnerlessTreasury`).
    function _requireRealRecipients(uint256 chainId, address founder) internal pure {
        if (chainId != 1) return;
        require(founder != SIM_FOUNDER, "DEPLOY: FOUNDER env unset -- founder is the simulation placeholder");
    }

    /// @notice R75 class detector, owner ruling 2026-11-19. The treasury must
    ///         be the `ProtocolTreasury` this script created for this Cdp, and
    ///         it must answer no `owner()`. An account named by a person, or a
    ///         contract with an owner, fails on every chain.
    function _requireOwnerlessTreasury(address cdp, address treasury, address expected) internal view {
        require(treasury != address(0), "DEPLOY: cdp.protocolTreasury unset -- routeFrozenToBadDebt reverts ZeroAddress after renounce");
        require(treasury == expected, "DEPLOY: cdp.protocolTreasury is not the ProtocolTreasury this deploy created");
        require(treasury.code.length != 0, "DEPLOY: cdp.protocolTreasury is not a contract");
        require(ProtocolTreasury(treasury).cdp() == cdp, "DEPLOY: ProtocolTreasury is bound to another Cdp");
        (bool ok, bytes memory ret) = treasury.staticcall(abi.encodeWithSignature("owner()"));
        require(!(ok && ret.length == 32), "DEPLOY: the protocol treasury has an owner");
    }

    function _assertConformance(Sys memory s) internal {
        // Liquidation core (from DeployLiquidationCore).
        (address queuePositions,,,,,) = s.liqQueue.config();
        require(queuePositions == address(s.engine), "DEPLOY: LiqQueue.positionsContract must be the engine");
        require(address(s.engine.liqQueue()) == address(s.liqQueue), "DEPLOY: engine.liqQueue");
        require(address(s.engine.positionView()) == address(s.cdp), "DEPLOY: engine.positionView==CDP");
        require(address(s.engine.feeExtractor()) == address(s.cdp), "DEPLOY: engine.feeExtractor==CDP");
        require(address(s.engine.badDebtSink()) == address(s.cdp), "DEPLOY: engine.badDebtSink==CDP");
        // change-control N12 (owner ruling 2026-09-17): the engine entry is
        // Cdp-only. BEHAVIOURAL probe, not just the wiring equality above: a
        // static call from this script (a non-Cdp address) must die on the
        // caller gate with `NotCdp`. The gate is applied ahead of
        // `nonReentrant`, so under STATICCALL a missing or reordered gate
        // surfaces as a DIFFERENT revert (the guard's state write) and fails
        // this require.
        {
            (bool ok, bytes memory ret) = address(s.engine).staticcall(
                abi.encodeWithSignature(
                    "liquidate(uint256,address,address)", uint256(1), address(1), address(2)
                )
            );
            require(
                !ok && ret.length == 4 && bytes4(ret) == LiquidationEngine.NotCdp.selector,
                "DEPLOY: engine.liquidate must reject a non-Cdp caller (N12)"
            );
        }

        // Per-position custody + blacklist auction (PORT-ONLY N4). Both of
        // these shipped UNWIRED — the failure mode is silent on every unit
        // test and total on mainnet, which is exactly this gate's remit.
        require(
            s.cdp.usdcCustodyImpl() != address(0), "DEPLOY: cdp.usdcCustodyImpl unset -- custody clones cannot mint"
        );
        require(
            s.cdp.usdcCustodyImpl() == address(s.positionCustodyImpl),
            "DEPLOY: cdp.usdcCustodyImpl must be the deployed PositionCustody"
        );
        // R75 — unset, the frozen write-off path reverts after renounce. And
        // nobody may own the treasury (owner ruling 2026-11-19).
        _requireOwnerlessTreasury(address(s.cdp), s.cdp.protocolTreasury(), address(s.protocolTreasury));
        // The clone factory/recycler on Collateral. Unwired, the CDP silently
        // falls back to local minting and never recycles, so every closed or
        // demoted position strands a permanently un-reclaimable clone.
        require(
            s.collateral.custodyCdp() == address(s.cdp),
            "DEPLOY: collateral.custodyCdp unset -- custody clones are never recycled"
        );
        // Pinned to the SAME implementation as the CDP's own slot: a split
        // would have the recycler and the fallback path mint different
        // PositionCustody code, so a position's behavior would depend on which
        // path happened to serve it.
        require(
            s.collateral.custodyImpl() == s.cdp.usdcCustodyImpl(),
            "DEPLOY: collateral.custodyImpl must match cdp.usdcCustodyImpl"
        );
        require(
            address(s.auction.cdpBlacklistExtraction()) == address(s.cdp),
            "DEPLOY: auction.cdpBlacklistExtraction unset -- frozen collateral has no auction and no write-off path"
        );
        // The CDP must also know the Auction, or the STEP 7 auto-handoff in
        // `liquidate` silently never fires and frozen positions sit open.
        require(s.cdp.auctionContract() == address(s.auction), "DEPLOY: cdp.auctionContract==Auction");

        // AAW deploy regression + class detector: every self-wire caller and
        // destination must match, including the adapter admission factory.
        // Executed by the existing CI DeployFullSystem conformance simulation.
        require(address(s.cdp.ltvDisco()) == address(s.disco), "DEPLOY: cdp.ltvDisco self-wire");
        require(s.disco.cdpContract() == address(s.cdp), "DEPLOY: disco.cdp self-wire");
        // R137 class (a Disco freeze that nothing can lift): the Disco opens
        // its MBRN sale on the Auction and only that Auction lifts the
        // freeze, through the Disco it holds as its sale sink.
        require(s.disco.auctionContract() == address(s.auction), "DEPLOY: disco.auctionContract != Auction");
        require(s.auction.ltvDiscoContract() == address(s.disco), "DEPLOY: auction.ltvDiscoContract != disco");
        require(address(s.auction.ltvDiscoSink()) == address(s.disco), "DEPLOY: auction.ltvDiscoSink != disco");
        require(s.disco.liquidationEngineContract() == address(s.engine), "DEPLOY: disco.engine self-wire");
        require(s.disco.liqQueueContract() == address(s.liqQueue), "DEPLOY: disco.liqQueue self-wire");
        require(s.liqQueue.ltvDiscoContract() == address(s.disco), "DEPLOY: liqQueue.ltvDisco self-wire");
        require(s.engine.ltvDiscoContract() == address(s.disco), "DEPLOY: engine.ltvDisco self-wire");
        require(s.disco.collateralContract() == address(s.collateral), "DEPLOY: disco.collateral bootstrap");
        require(s.disco.oracleContract() == address(s.oracle), "DEPLOY: disco.oracle route-push");
        require(s.oracle.ltvDiscoContract() == address(s.disco), "DEPLOY: oracle.ltvDisco route-push");
        require(s.oracle.oracleFactory() == address(s.oracleFactory), "DEPLOY: oracle.oracleFactory");
        require(s.oracleFactory.oracle() == address(s.oracle), "DEPLOY: oracleFactory.oracle");
        require(s.oracleFactory.owner() == s.oracle.owner(), "DEPLOY: oracleFactory.owner");

        // Revenue sinks SET-ONCE wired (the held-revenue flush target is live).
        require(address(s.revdist.transmuter()) == address(s.transmuter), "DEPLOY: revdist.transmuter");
        require(address(s.revdist.discoExcessYield()) == address(s.disco), "DEPLOY: revdist.discoExcessYield");

        // Dynamic-LTV wiring (LTV-wiring defect). `Collateral.currentMaxLTV`
        // short-circuits to `temp_ltv` and NEVER reads Disco when `discoOracle`
        // is address(0) — dynamic LTV silently dead for every autonomous asset,
        // no revert anywhere. `initialize` is one-shot + onlyOwner and the owner
        // renounces, so a null here is unfixable post-launch. Both the oracle
        // (queryAverageLTV source) and the ltvDisco contract (lowerLTV caller)
        // must be the LtvDisco instance.
        require(
            address(s.collateral.discoOracle()) == address(s.disco),
            "DEPLOY: collateral.discoOracle != disco -- dynamic LTV dead, every autonomous asset pinned to temp_ltv"
        );
        require(
            s.collateral.ltvDiscoContract() == address(s.disco),
            "DEPLOY: collateral.ltvDiscoContract != disco -- lowerLTV would revert NotLtvDisco"
        );
        // SCI-A1 (owner ruling 2026-09-17/19): the LTV cap is IMMUTABLE and
        // cannot be corrected post-deploy, so the registered cap must match
        // this script's declared intent for every asset it onboards.
        _assertLtvCap(s, WETH, WETH_LTV_CAP);
        _assertLtvCap(s, SUSDS, SUSDS_LTV_CAP);
        _assertLtvCap(s, SYRUPUSDC, SYRUPUSDC_LTV_CAP);
        _assertLtvCap(s, SCRVUSD, SCRVUSD_LTV_CAP);
        // LTV-M-03 supply floor must be nonzero, or a 1-wei MBRN deposit pegs a
        // post-window asset to MAX_LTV_HARD_CAP (90%). The renounce-proof code
        // constant is the load-bearing floor; assert it is non-zero (guards a
        // future edit that zeroes it) AND that the deploy-layer per-asset floor
        // for the genesis asset was set pre-renounce.
        require(
            MembraneConstants.MIN_DISCO_LTV_SUPPLY != 0,
            "DEPLOY: MIN_DISCO_LTV_SUPPLY zeroed -- dust deposit could peg asset to its full LTV cap"
        );
        require(
            s.disco.assetLtvSupplyFloor(WETH) != 0,
            "DEPLOY: disco WETH supply floor unset -- dust deposit could peg WETH to its cap"
        );

        // V3 route source. On mainnet a zero factory means every autonomously
        // listed asset is depositable but never priceable (BA-3/BA-6 skipped,
        // route voting dead under the canonical-pool gate, adapter attach
        // owner-only). Gated on chainid so the CI / anvil sims keep the
        // harness path.
        if (block.chainid == 1) {
            require(s.disco.v3Factory() != address(0), "DEPLOY: disco.v3Factory unset -- autonomous assets could never be priced");
            require(s.disco.weth() != address(0), "DEPLOY: disco.weth unset -- no two-hop V3 routes");
            try s.disco.quoteTokens(0) returns (address q0) {
                require(q0 != address(0), "DEPLOY: disco.quoteTokens[0] zero");
            } catch {
                revert("DEPLOY: disco.quoteTokens empty -- V3 route enumeration finds nothing");
            }
        }

        // Asset-token injectivity. In the CDP, denom -> (ERC20, ltvCap) must be a
        // BIJECTION over the listed set: one segment, one denom (owner ruling
        // 2026-09-19: an asset evolves by adding a segment at a new cap). LiqQueue
        // and the engine stay denom-keyed only; they are protected because BA-7
        // hits the CDP first and reverts the whole bootstrap. The defect this
        // closes is an owner string label (bytes32("sUSDS")) and the autonomous
        // address-cast alias bytes32(uint160(token)) both live for one ERC20 at
        // the same cap -- supply cap, custody isolation and delay window then
        // split across two keys the caller picks between per action, with no
        // revert anywhere. `Cdp.setAssetToken` now reverts `TokenAlreadyWired`;
        // this leg is the DEPLOY-side proof the launch basket left the script
        // bijective. At deploy no autonomous segment can exist yet (listings
        // precede disco.initialize), so the address-cast alias must be unwired.
        // The registry is filled at the listing sites, so an empty one means a
        // `_recordListing` call was dropped and the whole leg went vacuous.
        require(launchDenoms.length != 0, "DEPLOY: launch-listing registry empty");
        require(launchDenoms.length == launchTokens.length, "DEPLOY: launch-listing registry desync");
        for (uint256 i; i < launchDenoms.length; ++i) {
            bytes32 listedDenom = launchDenoms[i];
            address listedToken = launchTokens[i];
            // Reverse map names THIS denom for its (token, cap) segment. A
            // mismatch means either a second listing holds the segment or the
            // token was wired BEFORE the denom was registered on Collateral
            // (cap read as 0 at wire time, non-zero now) -- the listing order
            // the guard depends on was violated.
            require(
                s.cdp.denomOfSegment(s.cdp.segmentOf(listedDenom)) == listedDenom,
                "DEPLOY: cdp.denomOfSegment injective"
            );
            // Forward map round-trips back to THIS token (catches a denom whose
            // ERC20 was never wired, which fails open on deposit/withdraw).
            require(address(s.cdp.assetToken(listedDenom)) == listedToken, "DEPLOY: cdp.assetToken round-trip");
            // The autonomous BA-7 alias must not be live at deploy -- unless the
            // alias IS the denom (a launch asset listed under its address cast).
            bytes32 castAlias = bytes32(uint256(uint160(listedToken)));
            require(
                castAlias == listedDenom || address(s.cdp.assetToken(castAlias)) == address(0),
                "DEPLOY: cdp address-cast alias unwired"
            );
            // Pairwise distinct: a duplicated ERC20 makes the reverse-map check
            // pass for whichever entry won and silently mis-key every other one.
            for (uint256 j = i + 1; j < launchTokens.length; ++j) {
                require(launchTokens[j] != listedToken, "DEPLOY: launch tokens pairwise distinct");
            }
        }

        // Interest-revenue pull chain (RDP-15 fix): RevDist resolves Debt
        // through the CDP, and Debt mints revenue only to the RevDist.
        require(address(s.cdp.debtContract()) == address(s.debt), "DEPLOY: cdp.debtContract");
        require(s.debt.revenueDistributor() == address(s.revdist), "DEPLOY: debt.revenueDistributor");

        // Revenue path (collect-on-repay). Both links are load-bearing and
        // FAIL SILENTLY if broken: `Cdp.repay` forwards the interest slice to
        // `revenueDistributor` and calls `recordRevenue`, which authorises on
        // `msg.sender == cdpContract`. A mis-wire on either side makes the
        // forward revert, and the CDP's catch burns the interest instead —
        // revenue quietly destroyed, no revert, no alarm. Assert them here.
        require(
            address(s.cdp.revenueDistributor()) == address(s.revdist),
            "DEPLOY: cdp.revenueDistributor -- repay would burn interest instead of routing it"
        );
        require(
            s.revdist.cdpContract() == address(s.cdp),
            "DEPLOY: revdist.cdpContract -- recordRevenue would reject the CDP"
        );

        // Credit-price source (D7). `Cdp.cdtDenom` is written by exactly one
        // function (`setCdtDenom`) that no deploy path called before
        // 2026-08-15, and a zero denom FAILS SILENTLY: the ladder in
        // `_creditPriceForController` skips the oracle and returns
        // `creditPriceSnapshot`/peg with no event and no revert. The whole
        // system then values debt at a hardcoded 1.0 while presenting as
        // oracle-driven. Assert both the raw key and the resolved tier — the
        // tier check also catches a zero `oracle`, which degrades identically.
        require(
            s.cdp.cdtDenom() != bytes32(0),
            "DEPLOY: cdp.cdtDenom unset -- credit price silently pinned to the peg, no revert anywhere"
        );
        (Cdp.CreditPriceSource cpSource,) = s.cdp.creditPriceSource();
        require(
            cpSource != Cdp.CreditPriceSource.Unconfigured,
            "DEPLOY: cdp credit-price source Unconfigured -- CDT feed never wired"
        );

        // Peg-debt swap leg (Q26-V1 / Q41-M1). FAILS LOUDLY at runtime, but
        // only on the first peg borrow on mainnet: `transmuterForPeg == 0`
        // makes `increaseDebt(..., pegDebt=true)` revert `TransmuterNotWired`.
        // No deploy path called `setTransmuterForPeg` before 2026-10-28.
        // Second leg: the Transmuter's CDT->paired direction is restricted to
        // `config.cdp_contract` (Transmuter `_transmuteCore` STEP 1), so the
        // peg swap also needs the Transmuter to name THIS CDP, or every peg
        // borrow reverts `CdtToPairedRestricted` instead.
        require(
            address(s.cdp.transmuterForPeg()) == address(s.transmuter),
            "DEPLOY: cdp.transmuterForPeg != transmuter -- every peg-debt borrow reverts TransmuterNotWired"
        );
        // R65 — the seeded rate ceiling is inside the code hard cap. The Cdp
        // constructor rejects a higher value; this pins the script constant
        // so a later edit of it fails HERE with a readable reason.
        {
            (, uint256 maxAdaptiveRate,,) = s.cdp.ratesConfig();
            require(
                maxAdaptiveRate <= MembraneConstants.MAX_INTEREST_RATE_BPS,
                "DEPLOY: cdp max adaptive rate above the 100% hard cap"
            );
        }
        (, address tmCdp,,,,,,,,,,,,) = s.transmuter.config();
        require(
            tmCdp == address(s.cdp),
            "DEPLOY: transmuter.cdp_contract != cdp -- peg swap reverts CdtToPairedRestricted"
        );

        // Transmuter ↔ CapController back-wire.
        require(s.capController.transmuter() == address(s.transmuter), "DEPLOY: capController.transmuter");

        // R76 — Staking and Governance are not deployed, so the former
        // `governance.stakingVotingPower == staking` check is gone with them.
        // What must hold in their place: no organ still points at a Staking
        // contract. Auction is the only organ with such a pointer.
        {
            (,,,, address auctionStaking,,,,, bool sendToStakers,) = s.auction.config();
            require(auctionStaking == address(0), "DEPLOY: auction.stakingContract must be zero (Staking not deployed)");
            require(!sendToStakers, "DEPLOY: auction.sendToStakers must be false (Staking not deployed)");
        }

        // CDT burn authority for the runtime burners (the latent gap the core
        // script left open). bytes32 role from the token.
        bytes32 burner = s.cdt.BURNER_ROLE();
        require(s.cdt.hasRole(burner, address(s.liqQueue)), "DEPLOY: liqQueue needs CDT BURNER_ROLE");
        require(s.cdt.hasRole(burner, address(s.liqEscrow)), "DEPLOY: liqEscrow needs CDT BURNER_ROLE");
        require(s.cdt.hasRole(burner, address(s.revdist)), "DEPLOY: revdist needs CDT BURNER_ROLE");

        // R62 — MBRN mint authority. Vesting mints on every vesting and
        // founder withdrawal; without the role those calls revert inside the
        // token. Auction never mints, so a role on it is a spare mint right.
        {
            bytes32 mbrnMinter = s.mbrn.MINTER_ROLE();
            require(s.mbrn.hasRole(mbrnMinter, address(s.vesting)), "DEPLOY: vesting needs MBRN MINTER_ROLE");
            require(s.mbrn.hasRole(mbrnMinter, address(s.points)), "DEPLOY: points needs MBRN MINTER_ROLE");
            require(!s.mbrn.hasRole(mbrnMinter, address(s.auction)), "DEPLOY: auction must not hold MBRN MINTER_ROLE");
        }

        // N4 — LiqQueue <-> LiquidationEscrow conformance. Both directions must
        // be non-zero AND mutually pointing, or the queue is a logic contract
        // wired to nothing and every bid reverts (best case) or escrows into a
        // stranger's contract (worst case). Both bindings are set-once.
        require(address(s.liqEscrow) != address(0), "DEPLOY: liqEscrow not deployed");
        require(address(s.liqQueue.escrow()) == address(s.liqEscrow), "DEPLOY: liqQueue.escrow != liqEscrow");
        require(s.liqEscrow.queue() == address(s.liqQueue), "DEPLOY: liqEscrow.queue != liqQueue");
        require(address(s.liqEscrow.cdt()) == address(s.cdt), "DEPLOY: liqEscrow.cdt != CDT");

        // Founder vest + revenue skim (PORT-ONLY) — the skim's auto-expiry
        // must land exactly 4y after the Vesting vest-start, and the skim
        // must route to the FounderRevenue sweep-vault.
        require(
            s.revdist.founderRevenueRecipient() == address(s.founderRevenue), "DEPLOY: revdist.founderRevenueRecipient"
        );
        require(
            s.revdist.founderRevenueExpiry()
                == s.vesting.founderVestStart() + MembraneConstants.FOUNDER_VEST_DURATION_S,
            "DEPLOY: founder expiry != vestStart + 4y"
        );
        require(s.vesting.founder() != address(0), "DEPLOY: vesting.founder unset");
        require(s.founderRevenue.owner() == s.vesting.founder(), "DEPLOY: founderRevenue.owner != founder");
        // R75 class: the founder has a simulation default. A mainnet deploy
        // must name the real one. (The treasury is created, not named.)
        _requireRealRecipients(block.chainid, s.vesting.founder());

        // Curator layer (PORT-ONLY, W2): the registry must be initialized with
        // the factory + revdist wiring, and allowlisted as a RevenueDistributor
        // revenue source or every bond `slash` reverts NotAuthorized on the
        // `recordRevenue` hand-off.
        require(s.curatorRegistry.isInitialized(), "DEPLOY: curatorRegistry not initialized");
        require(
            s.curatorRegistry.redemptionEngine() == address(s.redemptionEngine),
            "DEPLOY: curatorRegistry.redemptionEngine != engine"
        );
        require(
            address(s.redemptionEngine.registry()) == address(s.curatorRegistry),
            "DEPLOY: redemptionEngine.registry != curatorRegistry"
        );
        address rateIndex = s.curatorRegistry.rateIndex();
        require(rateIndex.code.length != 0, "DEPLOY: curatorRegistry.rateIndex has no code");
        require(
            CuratorRateIndex(rateIndex).registry() == address(s.curatorRegistry),
            "DEPLOY: rateIndex.registry != curatorRegistry"
        );
        // G11: the served asset MUST be the transmuter's paired asset (single
        // canonical USDC). This used to carry a `pairedAsset == 0` exemption,
        // which the script itself always satisfied — so the check never bound
        // on any deployment it produced. Now that the paired asset is always
        // wired, the exemption is removed and the equality is enforced
        // unconditionally.
        require(
            s.redemptionEngine.servedAsset() == address(s.transmuter.pairedAsset()),
            "DEPLOY: engine.servedAsset != transmuter.pairedAsset"
        );
        require(
            s.redemptionEngine.servedAssetDecimals() == s.transmuter.pairedAssetDecimals()
                && s.redemptionEngine.pairedScale() == s.transmuter.pairedScale(),
            "DEPLOY: redemption decimal config mismatch"
        );
        require(s.redemptionEngine.transmuter() == address(s.transmuter), "DEPLOY: engine.transmuter != transmuter");
        // G9/G11: the registry must attribute slash revenue under the SAME denom
        // the Transmuter serves the paired asset as. The transmuter exposes it
        // via the public `config` tuple; `paired_asset_denom` is the 7th member
        // (index 6). A mismatch would re-strand slash revenue under an
        // undeliverable key, so bind it at deploy SIM.
        (,,,,,, bytes32 pairedDenom,,,,,,,) = s.transmuter.config();
        require(
            s.curatorRegistry.servedAssetDenom() == pairedDenom,
            "DEPLOY: curatorRegistry.servedAssetDenom != transmuter.paired_asset_denom"
        );
        require(
            s.curatorRegistry.vaultFactory() == address(s.curatorFactory),
            "DEPLOY: curatorRegistry.vaultFactory != factory"
        );
        // S5: the disco-family factory is an APPROVED extra listing factory and
        // its flagship is listed but redemption-INCAPABLE (MBRN-denominated —
        // the engine walk must skip it or it would be slashed for USDC it
        // structurally cannot serve).
        require(
            s.curatorRegistry.approvedFactory(address(s.discoFactory)),
            "DEPLOY: discoFactory not approved on curatorRegistry"
        );
        require(s.discoFactory.isFactoryVault(address(s.discoVault)), "DEPLOY: discoVault not factory-recognized");
        require(s.curatorRegistry.isListed(address(s.discoVault)), "DEPLOY: discoVault not listed");
        require(
            !s.curatorRegistry.redemptionExposed(address(s.discoVault)),
            "DEPLOY: discoVault must be redemption-incapable"
        );
        require(s.discoVault.asset() == address(s.mbrn), "DEPLOY: discoVault.asset != MBRN");
        require(address(s.discoVault.disco()) == address(s.disco), "DEPLOY: discoVault.disco");
        require(address(s.discoVault.cdt()) == address(s.cdt), "DEPLOY: discoVault.cdt");
        // S6: the tranche-family factory is a THIRD approved listing factory and
        // its flagship is listed but redemption-INCAPABLE (CDT-denominated — the
        // engine walk must skip it).
        require(
            s.curatorRegistry.approvedFactory(address(s.trancheFactory)),
            "DEPLOY: trancheFactory not approved on curatorRegistry"
        );
        require(s.trancheFactory.isFactoryVault(address(s.trancheVault)), "DEPLOY: trancheVault not factory-recognized");
        require(s.curatorRegistry.isListed(address(s.trancheVault)), "DEPLOY: trancheVault not listed");
        require(
            !s.curatorRegistry.redemptionExposed(address(s.trancheVault)),
            "DEPLOY: trancheVault must be redemption-incapable"
        );
        require(s.trancheVault.asset() == address(s.cdt), "DEPLOY: trancheVault.asset != CDT");
        require(address(s.trancheVault.transmuter()) == address(s.transmuter), "DEPLOY: trancheVault.transmuter");
        require(address(s.trancheVault.mbrn()) == address(s.mbrn), "DEPLOY: trancheVault.mbrn");
        require(s.trancheVault.trancheAsset() == WETH, "DEPLOY: trancheVault.trancheAsset != WETH");
        address trancheHistory = s.trancheVault.shareHistory();
        require(trancheHistory.code.length != 0, "DEPLOY: trancheVault share history missing");
        require(
            s.trancheFactory.shareHistoryOf(address(s.trancheVault)) == trancheHistory,
            "DEPLOY: trancheVault share history not factory-recognized"
        );
        require(
            TrancheShareHistory(trancheHistory).vault() == address(s.trancheVault),
            "DEPLOY: trancheVault share history bound to wrong vault"
        );
        require(
            s.transmuter.sacrificeLedger() == address(s.sacrificeLedger),
            "DEPLOY: Transmuter lender history ledger missing"
        );
        require(
            s.sacrificeLedger.transmuter() == address(s.transmuter), "DEPLOY: lender history bound to wrong Transmuter"
        );
        require(s.transmuter.curatorRegistry() == address(s.curatorRegistry), "DEPLOY: transmuter.curatorRegistry");
        require(
            s.curatorRegistry.transmuter() == address(s.transmuter), "DEPLOY: curatorRegistry.transmuter != transmuter"
        );
        require(
            s.curatorRegistry.revenueDistributor() == address(s.revdist),
            "DEPLOY: curatorRegistry.revenueDistributor != revdist"
        );
        require(
            s.revdist.revenueSources(address(s.curatorRegistry)),
            "DEPLOY: curatorRegistry not allowlisted as revenue source"
        );
        require(
            s.revdist.transmuterOnlyRevenueSources(address(s.curatorRegistry)),
            "DEPLOY: curatorRegistry not allowlisted for paired revenue"
        );
        // W3: the CDP adaptive-rate seam must read the registry as its
        // avoidance rate source (SET-ONCE), or the rate destination silently
        // stays on the config fallback at launch.
        require(
            s.cdp.avoidanceRateSource() == address(s.curatorRegistry),
            "DEPLOY: cdp.avoidanceRateSource != curatorRegistry"
        );

        // R16: the surcharge index must be wired and read the live gate inputs,
        // or undeployed debt never pays for lender illiquidity.
        require(
            s.cdp.stressController() == address(s.stressController)
                && s.transmuter.stressController() == address(s.stressController)
                && address(s.stressController.transmuter()) == address(s.transmuter)
                && address(s.stressController.redemptionEngine()) == address(s.redemptionEngine),
            "DEPLOY: cdp.stressController / gate inputs mis-wired"
        );

        // W5 (HP-41): the deposit-vote cap writer must be SET-ONCE wired as the
        // CDP's authorized voted-cap setter, and the voting contract must read
        // the live disco, or cap votes cannot reach the CDP. (The manager-skin
        // lens wiring is DELETED per §6 RULED 2026-08-23.)
        require(s.cdp.supplyCapVoter() == address(s.capVoting), "DEPLOY: cdp.supplyCapVoter != capVoting");
        // R136: without the hook the cap vote cannot follow stake that leaves.
        require(s.disco.capVoteHook() == address(s.capVoting), "DEPLOY: disco.capVoteHook != capVoting");
        require(address(s.capVoting.disco()) == address(s.disco), "DEPLOY: capVoting.disco != disco");
        require(address(s.capVoting.cdp()) == address(s.cdp), "DEPLOY: capVoting.cdp != cdp");

        // W6 Stage 3 (HP-46B/47/49/51): the transmuter's VIRTUAL bids must be
        // wired both directions THROUGH THE QUEUE, or the queue's slot walk sees
        // zero virtual depth (registry unwired) OR the fill-time draw reverts
        // (transmuter consumer unwired). Each leg asserted here.
        require(s.lqRegistry.isInitialized(), "DEPLOY: lqRegistry not initialized");
        require(s.lqRegistry.lqPot() == address(s.tranchePotAdapter), "DEPLOY: lqRegistry.lqPot != tranchePotAdapter");
        require(
            s.tranchePotAdapter.transmuter() == address(s.transmuter),
            "DEPLOY: tranchePotAdapter.transmuter != transmuter"
        );
        require(address(s.tranchePotAdapter.cdt()) == address(s.cdt), "DEPLOY: tranchePotAdapter.cdt != CDT");
        require(s.lqRegistry.liquidator() == address(s.liqQueue), "DEPLOY: lqRegistry.liquidator != liqQueue");
        require(s.lqRegistry.virtualSeeder() == address(s.transmuter), "DEPLOY: lqRegistry.virtualSeeder != transmuter");
        require(s.transmuter.lqRegistry() == address(s.lqRegistry), "DEPLOY: transmuter.lqRegistry");
        require(
            s.transmuter.liquidationConsumer() == address(s.liqQueue),
            "DEPLOY: transmuter.liquidationConsumer != liqQueue"
        );
        require(address(s.liqQueue.lqRegistry()) == address(s.lqRegistry), "DEPLOY: liqQueue.lqRegistry != registry");
        require(
            address(s.liqQueue.lqTransmuter()) == address(s.transmuter), "DEPLOY: liqQueue.lqTransmuter != transmuter"
        );
        // The queue burns the CDT it consumes (native escrow + virtual draw);
        // the grant is pre-existing, asserted here because Stage 3 now relies on
        // it to cover the drawn tranche CDT as well.
        require(s.cdt.hasRole(burner, address(s.liqQueue)), "DEPLOY: liqQueue needs CDT BURNER_ROLE");

        // DeploymentVaultFactory is a template/provenance registry only. It
        // carries no per-target or per-vault interest authority.
        require(
            s.dvFactory.implementations(bytes32("erc4626")) != address(0)
                && s.dvFactory.implementations(bytes32("aave-v3")) != address(0),
            "DEPLOY: dvFactory missing wrapper templates"
        );
        _assertDeploymentVaultTemplates(s);
        require(
            s.curatorFactory.deploymentVaultFactory() == address(s.dvFactory),
            "DEPLOY: curatorFactory provenance mismatch"
        );
        _assertCuratorTemplate(s.curatorFactory);
        require(
            s.curatorRegistry.curatorAllocator() == address(s.curatorAllocator), "DEPLOY: curator allocator unwired"
        );
        require(
            address(s.curatorAllocator.registry()) == address(s.curatorRegistry), "DEPLOY: allocator registry mismatch"
        );
        require(
            s.cdp.curatorAllocator() == address(s.curatorAllocator), "DEPLOY: cdp.curatorAllocator != curatorAllocator"
        );
        require(s.curatorAllocator.cdp() == address(s.cdp), "DEPLOY: allocator.cdp != cdp");
        require(
            s.curatorAllocator.cdt() == address(s.cdt)
                && s.curatorAllocator.pairedAsset() == address(s.transmuter.pairedAsset()),
            "DEPLOY: allocator assets mismatch"
        );
        require(
            address(s.cdpRouter.cdp()) == address(s.cdp) && address(s.cdpRouter.cdt()) == address(s.cdt)
                && address(s.cdpRouter.curatorAllocator()) == address(s.curatorAllocator),
            "DEPLOY: cdp router immutable mismatch"
        );
    }

    function _assertCuratorTemplate(CuratorVaultFactory factory) internal {
        bytes memory expected = type(CuratorVault).creationCode;
        require(factory.curatorVaultInitCodeLength() == expected.length, "DEPLOY: curator template length mismatch");
        require(factory.curatorVaultInitCodeHash() == keccak256(expected), "DEPLOY: curator template hash mismatch");
    }

    function _assertDeploymentVaultTemplates(Sys memory s) internal view {
        require(
            s.dvFactory.implementations(bytes32("erc4626")) == s.dv4626Implementation,
            "DEPLOY: erc4626 template mismatch"
        );
        require(
            s.dvFactory.implementations(bytes32("aave-v3")) == s.dvAaveV3Implementation,
            "DEPLOY: aave-v3 template mismatch"
        );
        require(
            s.dvFactory.implementations(bytes32("yearn-v2")) == s.dvYearnV2Implementation,
            "DEPLOY: yearn-v2 template mismatch"
        );
        require(
            s.dvFactory.implementations(bytes32("susde")) == s.dvUsdeImplementation, "DEPLOY: susde template mismatch"
        );
    }

    function _log(Sys memory s) internal pure {
        console2.log("CDT", address(s.cdt));
        console2.log("MBRN", address(s.mbrn));
        console2.log("Oracle", address(s.oracle));
        console2.log("OracleTemplateFactory (pre-freeze)", address(s.oracleFactory));
        console2.log("TwalOracle", address(s.twal));
        console2.log("Collateral", address(s.collateral));
        console2.log("FounderRevenue", address(s.founderRevenue));
        console2.log("ProtocolTreasury (no owner, sink unset)", address(s.protocolTreasury));
        console2.log("RevenueDistributor", address(s.revdist));
        console2.log("SystemDiscounts", address(s.discounts));
        console2.log("Debt", address(s.debt));
        console2.log("CDP", address(s.cdp));
        console2.log("CdpRouter", address(s.cdpRouter));
        console2.log("Auction", address(s.auction));
        console2.log("LiqQueue", address(s.liqQueue));
        console2.log("LiquidationEscrow", address(s.liqEscrow));
        console2.log("LiquidationEngine", address(s.engine));
        console2.log("PointsSystem", address(s.points));
        console2.log("Vesting", address(s.vesting));
        console2.log("LtvDisco", address(s.disco));
        console2.log("Transmuter", address(s.transmuter));
        console2.log("CapController", address(s.capController));
        console2.log("CuratorVaultFactory", address(s.curatorFactory));
        console2.log("CuratorRegistry", address(s.curatorRegistry));
        console2.log("DeploymentVaultFactory", address(s.dvFactory));
        console2.log("DiscoVaultFactory", address(s.discoFactory));
        console2.log("DiscoVault (flagship)", address(s.discoVault));
        console2.log("TrancheVaultFactory", address(s.trancheFactory));
        console2.log("TrancheVault (flagship)", address(s.trancheVault));
    }
}
