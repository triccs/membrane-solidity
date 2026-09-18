// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {Oracle} from "../contracts/Oracle.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {RevenueDistributor} from "../contracts/RevenueDistributor.sol";
import {Debt} from "../contracts/Debt.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {Auction} from "../contracts/Auction.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
import {UniswapV3SellWallRouter} from "../contracts/UniswapV3SellWallRouter.sol";

/// @title  DeployLiquidationCore
/// @notice Foundry port of the liquidation-critical slice of the Rust launch
///         script `membrane-core/deploy/osmosis_deploy.sh`. Deploys the core
///         lending + liquidation stack in dependency order, wires the cross-
///         organ addresses, and applies the canonical InstantiateMsg values
///         (mirrored from osmosis_deploy.sh — to be RE-EVALUATED before mainnet).
///
///         The headline of this branch is wired here: the LiquidationEngine's
///         `positionView` and `feeExtractor` are set to the CDP, so liquidation
///         actually reads the position and seizes/sells collateral (steps 1-9
///         of the engine), rather than running in the prior accounting-only
///         no-op mode.
///
/// @dev    Scope: the liquidation core (Oracle, Collateral, RevenueDistributor,
///         Debt, CDP, Auction, LiqQueue, LiquidationEngine + CDT/MBRN tokens and
///         a representative collateral). The remaining organs (Staking, LtvDisco,
///         Transmuter, Acquisition, PointsSystem, SystemDiscounts, Governance,
///         Vesting) plug in via the same one-shot `initialize` pattern and the
///         osmosis_deploy.sh wiring matrix; they are OPTIONAL on the CDP/Engine
///         (address(0) ⇒ guarded no-op) so this core is independently deployable.
///
///         The Uniswap V3 sell-wall adapter (implementing `ISellWallRouter`) is
///         a separate contract; set `SELL_WALL_ROUTER` to its address (or leave
///         0 to skip the sell wall — leftover debt then flows to the cascade).
contract DeployLiquidationCore is Script {
    // ---- canonical values mirrored from membrane-core/deploy/osmosis_deploy.sh ----
    uint256 internal constant DECIMAL = 1e18;

    // Debt (osmosis_deploy.sh:583-606)
    uint256 internal constant DEBT_MINIMUM = 20e18; // 20 CDT (sh: "20000000" @ 6dp; EVM 18dp)
    uint256 internal constant CREDIT_TWAP_S = 480; // 8 min
    uint256 internal constant BASE_INTEREST_RATE = 3e16; // 3%
    uint256 internal constant DEBT_CAP = 1_000_000_000e18;
    uint256 internal constant AFFILIATE_FEE_MAX = 1e16; // 1%
    uint256 internal constant MAX_ADAPTIVE_RATE = 2e18; // 200%
    uint256 internal constant BORROW_LIMIT_PCT = 1e17; // daily mint quota = 10% of minted

    // Liquidation (engine + queue) (osmosis_deploy.sh:615-647, 713-745, 1649-1709)
    uint256 internal constant LIQ_FEE = 1e16; // protocol liq fee 1% (sh instantiates 0, set later)
    uint256 internal constant LIQUIDATION_DELAY_S = 8 hours; // protective delay window
    uint64 internal constant LQ_WAITING_PERIOD_S = 60;
    uint256 internal constant LQ_MIN_BID = 5e18; // 5 CDT (sh "5000000" @ 6dp)
    uint256 internal constant LQ_MAX_WAITING_BIDS = 5000;
    uint256 internal constant LQ_MAX_PREMIUM = 30; // 30 slots for volatile assets
    uint256 internal constant LQ_BID_THRESHOLD = 1e24; // bids below this activate immediately (max of [1e6,1e24])

    // Oracle (osmosis_deploy.sh:501-547 collateral oracle limits)
    uint256 internal constant ORACLE_FALLBACK_STALENESS_S = 600; // 10 min
    uint256 internal constant ORACLE_MAX_DEVIATION_PCT = 5e16; // 5%
    uint256 internal constant ORACLE_CB_TRIP_PCT = 1e17; // 10%

    // Representative collateral (full table in osmosis_deploy.sh:1550-1647:
    // OSMO 50% / ATOM 55% / allBTC 70% / NobleUSDC 96%).
    bytes32 internal constant ATOM = bytes32("ATOM");
    uint256 internal constant ATOM_MAX_LTV = 55e16;
    uint256 internal constant ATOM_THRESHOLD_TO_DELAY = 4e16; // per-asset delay threshold 4%

    // Uniswap V3 SwapRouter address for the sell wall (chain-specific). MUST be
    // the ORIGINAL deadline-bearing SwapRouter the adapter's ISwapRouter targets
    // — Ethereum mainnet `0xE592427A0AEce92De3Edee1F18E0157C05861564`. (Do NOT use
    // SwapRouter02 0x68b3…Fc45 without editing the adapter's struct — it dropped
    // `deadline`.) 0 ⇒ no adapter deployed and the sell wall stays off.
    // Override via `UNISWAP_V3_SWAP_ROUTER` env var.

    function run() external {
        address owner = msg.sender;
        address governance = vm.envOr("GOVERNANCE", address(0xBEEF));

        vm.startBroadcast();

        // [1] Protocol tokens (Rust: tokenfactory denoms via osmosis-proxy).
        MembraneToken cdt = new MembraneToken("Membrane CDT", "CDT", owner);
        MembraneToken atomToken = new MembraneToken("Cosmos Hub", "ATOM", owner);

        // [2] Oracle.
        Oracle oracle =
            new Oracle(owner, governance, ORACLE_FALLBACK_STALENESS_S, ORACLE_MAX_DEVIATION_PCT, ORACLE_CB_TRIP_PCT);

        // [3] Collateral registry (genesis basket).
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = ATOM;
        genesis[0].temp_ltv = ATOM_MAX_LTV;
        genesis[0].max_threshold_to_delay = ATOM_THRESHOLD_TO_DELAY;
        genesis[0].oracle_source = address(oracle);
        genesis[0].enabled = true;
        Collateral collateral = new Collateral(owner, governance, genesis);

        // [4] RevenueDistributor (four-way split: disco/junior/senior/reserve;
        //     reserve default 0 — junior-weighted 20/64/16/0).
        RevenueDistributor.RevenueSplit memory split =
            RevenueDistributor.RevenueSplit({disco_ratio: 20e16, junior_ratio: 64e16, senior_ratio: 16e16, reserve_ratio: 0});
        RevenueDistributor revdist = new RevenueDistributor(owner, governance, IERC20(address(cdt)), split, address(0), 0);

        // [5] Debt — needs the CDP address; predict it (next CREATE from `owner`).
        uint256 nonce = vm.getNonce(owner);
        // tokens(2)+oracle(1)+collateral(1)+revdist(1) already consumed `nonce-5..nonce-1`;
        // Debt is THIS create (nonce), CDP is the NEXT (nonce+1).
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
        Debt debt = new Debt(owner, governance, predictedCdp, IERC20(address(cdt)), basket, BORROW_LIMIT_PCT);

        // [6] CDP.
        Cdp.ConstructorParams memory cp;
        cp.owner = owner;
        cp.governance = governance;
        cp.collateral = address(collateral);
        cp.debtContract = address(debt);
        cp.systemDiscounts = address(0); // optional organ
        cp.oracle = address(oracle);
        cp.liqFee = LIQ_FEE;
        cp.affiliateFeeMax = AFFILIATE_FEE_MAX;
        cp.debtMinimum = DEBT_MINIMUM;
        cp.liquidationStatLimit = 100;
        cp.baseInterestRate = BASE_INTEREST_RATE;
        cp.maxAdaptiveRate = MAX_ADAPTIVE_RATE;
        Cdp cdp = new Cdp(cp);
        require(address(cdp) == predictedCdp, "CDP address prediction mismatch");

        // [7] Auction (bad-debt MBRN sale; CDP.initialize requires it non-zero).
        Auction.Config memory acfg = Auction.Config({
            mbrnDenom: bytes32("MBRN"),
            cdtDenom: bytes32("CDT"),
            desiredAsset: bytes32("MBRN"),
            positionsContract: address(cdp),
            stakingContract: address(0),
            twapTimeframeM: 60,
            initialDiscount: 1e16, // 1% (sh:1064)
            discountIncreaseTimeframeS: 36,
            discountIncrease: 1e16,
            sendToStakers: false,
            delayWindowM: 60
        });
        Auction auction = new Auction(owner, governance, IERC20(address(cdt)), acfg);

        // [8] LiqQueue (premium-slot bidding).
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(cdp),
            osmosisProxyContract: address(0),
            waitingPeriod: LQ_WAITING_PERIOD_S,
            bidAsset: IERC20(address(cdt)),
            minimumBid: LQ_MIN_BID,
            maximumWaitingBids: LQ_MAX_WAITING_BIDS
        });
        // N4: custody lives in `LiquidationEscrow`; deploy it first (the queue
        // takes it as an immutable ctor arg) and close the loop with setQueue.
        LiquidationEscrow liqEscrow = new LiquidationEscrow(IERC20(address(cdt)), owner);
        LiqQueue liqQueue = new LiqQueue(owner, governance, IERC20(address(cdt)), qcfg, address(liqEscrow));
        liqEscrow.setQueue(address(liqQueue));
        cdt.grantRole(cdt.BURNER_ROLE(), address(liqEscrow));
        require(address(liqQueue.escrow()) == address(liqEscrow), "DEPLOY: liqQueue.escrow != liqEscrow");
        require(liqEscrow.queue() == address(liqQueue), "DEPLOY: liqEscrow.queue != liqQueue");

        // [9] LiquidationEngine.
        LiquidationEngine engine =
            new LiquidationEngine(owner, governance, LIQ_FEE, LIQUIDATION_DELAY_S, bytes32("CDT"));

        // [10] Uniswap V3 sell-wall adapter (only if a SwapRouter is provided).
        address uniSwapRouter = vm.envOr("UNISWAP_V3_SWAP_ROUTER", address(0));
        UniswapV3SellWallRouter sellWall;
        if (uniSwapRouter != address(0)) {
            sellWall = new UniswapV3SellWallRouter(
                owner, governance, address(cdp), address(oracle), uniSwapRouter, bytes32("CDT"), address(cdt)
            );
            // POST-DEPLOY per-asset onboarding (chain-specific, not done here):
            //   sellWall.setSwapConfig(token, denom, abi.encodePacked(token, fee, [mid, fee,] CDT));
            //   oracle.addAsset(bytes32("CDT"), <CDT/USD source>); // adapter prices CDT
            // The adapter sources real CDT from the pool — it needs NO mint role.
        }

        // ---- roles ----
        cdt.grantRole(cdt.MINTER_ROLE(), address(debt));
        cdt.grantRole(cdt.BURNER_ROLE(), address(cdp));
        cdt.grantRole(cdt.BURNER_ROLE(), address(debt));

        // ---- one-shot cross-organ wiring (Phase O Stream 3.A) ----
        // DELIBERATE null: this liquidation-only core deploy does NOT deploy
        // LtvDisco (see the organ list at the top of this file — LtvDisco is
        // among the "remaining organs" a later phase adds). With no Disco to
        // wire, both `discoOracle_` and `ltvDiscoContract_` are address(0), so
        // `Collateral.currentMaxLTV` falls back to `temp_ltv` — correct for a
        // partial deployment with no autonomous-collateral coverage yet. The
        // FULL deploy (DeployFullSystem) wires the real LtvDisco into BOTH
        // params and asserts it in `_assertConformance`; do NOT copy this null
        // into a full deployment.
        collateral.initialize(address(0), address(0));
        debt.initialize(address(auction), address(revdist));
        // The Transmuter + Disco sinks are deferred (deployed in a later phase).
        // They are wired post-deploy via the SET-ONCE `revdist.setTransmuter` /
        // `revdist.setDiscoExcessYield`, which flush any revenue that accrued to
        // the held ledgers while they were unset. Until then the junior/senior/
        // disco portions are held (not stranded) and the reserve accrues normally.
        revdist.initialize(address(cdp), address(0), address(0));

        cdp.initialize(
            address(auction), // auction (required)
            address(engine), // liquidationEngine (required)
            address(0), // ltvDisco (optional)
            address(oracle), // oracle (required)
            address(revdist), // revenueDistributor (required)
            address(0), // transmuterJunior (optional)
            address(0) // transmuterSenior (optional)
        );
        cdp.registerSupplyCap(ATOM, type(uint128).max);
        cdp.setAssetToken(ATOM, address(atomToken));
        cdp.setSellWallRouter(address(sellWall)); // address(0) ⇒ sell wall off

        // LiqQueue authorizes its `positionsContract` to call `liquidate` — and
        // the ENGINE is the caller (Cdp -> engine._step4 -> queue.liquidate), NOT
        // the CDP. Wiring this to the CDP makes every queue liquidation revert
        // NotPositionsContract. (Regression: LiquidationQueueWiring.t.sol.)
        liqQueue.initialize(address(engine));
        liqQueue.addQueue(ATOM, LQ_MAX_PREMIUM, LQ_BID_THRESHOLD, IERC20(address(atomToken)));

        // *** The headline wiring of this branch: CDP as positionView + feeExtractor. ***
        engine.initialize(
            address(cdp), // badDebtSink
            address(0), // debtAuction (dropped in the port; bad debt → cascade)
            address(cdp), // feeExtractor  ← CDP seizes/sells collateral
            address(liqQueue), // liqQueue
            address(cdp), // positionView  ← CDP serves the snapshot
            owner, // protocolFeeRecipient
            address(0) // transmuterAssign (optional)
        );
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(ATOM, IERC20(address(atomToken)));

        // === Deploy-conformance gate (bug-to-hardening: cross-organ auth mismatch) ===
        // The unit/integration tests each wire their OWN stack, so a mis-wire in THIS
        // script is invisible to them. The class that shipped: liqQueue.initialize(cdp)
        // when the ENGINE is the caller of q.liquidate → every queue liquidation reverts
        // NotPositionsContract on mainnet. Assert the critical authorizations here so a
        // bad wire fails the deploy simulation instead of production.
        (address queuePositionsContract,,,,,) = liqQueue.config();
        require(queuePositionsContract == address(engine), "DEPLOY: LiqQueue.positionsContract must be the engine");
        require(address(engine.liqQueue()) == address(liqQueue), "DEPLOY: engine.liqQueue must be the queue");
        require(address(engine.positionView()) == address(cdp), "DEPLOY: engine.positionView must be the CDP");
        require(address(engine.feeExtractor()) == address(cdp), "DEPLOY: engine.feeExtractor must be the CDP");
        require(address(engine.badDebtSink()) == address(cdp), "DEPLOY: engine.badDebtSink must be the CDP");
        // change-control N12: the engine entry is Cdp-only. Behavioural probe —
        // a STATICCALL from a non-Cdp address must revert `NotCdp` (the gate
        // runs ahead of `nonReentrant`, so a missing gate reverts differently).
        {
            (bool ok, bytes memory ret) = address(engine).staticcall(
                abi.encodeWithSignature(
                    "liquidate(uint256,address,address)", uint256(1), address(1), address(2)
                )
            );
            require(
                !ok && ret.length == 4 && bytes4(ret) == LiquidationEngine.NotCdp.selector,
                "DEPLOY: engine.liquidate must reject a non-Cdp caller (N12)"
            );
        }

        vm.stopBroadcast();

        // N12 two-sided probe (N10): the Cdp itself must NOT be refused by the
        // caller gate. Pranked ⇒ outside the broadcast window. The accepted
        // call dies on the reentrancy guard's state write under STATICCALL
        // (empty revert data) — anything but `NotCdp` passes.
        {
            vm.prank(address(cdp));
            (bool ok, bytes memory ret) = address(engine).staticcall(
                abi.encodeWithSignature("liquidate(uint256,address,address)", uint256(1), address(1), address(1))
            );
            require(
                !ok && !(ret.length == 4 && bytes4(ret) == LiquidationEngine.NotCdp.selector),
                "DEPLOY: engine.liquidate must ACCEPT the Cdp caller (N12 two-sided)"
            );
        }

        console2.log("CDT", address(cdt));
        console2.log("Oracle", address(oracle));
        console2.log("Collateral", address(collateral));
        console2.log("RevenueDistributor", address(revdist));
        console2.log("Debt", address(debt));
        console2.log("CDP", address(cdp));
        console2.log("Auction", address(auction));
        console2.log("LiqQueue", address(liqQueue));
        console2.log("LiquidationEscrow", address(liqEscrow));
        console2.log("LiquidationEngine", address(engine));
        console2.log("SellWallAdapter", address(sellWall));
    }
}
