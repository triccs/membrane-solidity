// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";

import {RealWiringFixture} from "../RealWiringFixture.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {LiquidationEngine} from "../../contracts/LiquidationEngine.sol";
import {LiqQueue} from "../../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../../contracts/LiquidationEscrow.sol";
import {LqProfileRegistry} from "../../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../../contracts/TranchePotAdapter.sol";
import {Oracle} from "../../contracts/Oracle.sol";
import {ChainlinkAdapter} from "../../contracts/oracle/ChainlinkAdapter.sol";

import {GasAttribution} from "../../gas-audit/lib/GasAttribution.sol";
import {MembraneBatchLiquidator} from "./BatchLiquidator.sol";
import {
    OracleMinShapeAdapter,
    GasAuditAggregator,
    StubOracleFactory,
    GasAuditControls
} from "./OracleMinShapes.sol";
import {
    ChainlinkShapedOracle,
    TwapShapedOracle,
    AggregatorV3Mock,
    PtOracleMock,
    IAggregatorV3Minimal,
    IPtOracleMinimal
} from "../../gas-audit/morpho/OracleShapes.sol";

/// @title  MembraneLiquidateGas
/// @notice Gas-measurement harness for Membrane's per-position liquidation
///         path (`Cdp.liquidate` -> `LiquidationEngine` -> `LiqQueue` ->
///         `LiquidationEscrow`), the twin of
///         `gas-audit/morpho/MorphoLiquidateGas.t.sol`.
///
///         MEASUREMENT. Every scenario measures with
///         `vm.snapshotGasLastCall("membrane", <name>)` placed immediately
///         after the call (and `vm.prank` immediately before it), so
///         `snapshots/membrane.json` is attributable purely to the liquidation
///         — or, for S6, to the outer call into a wrapper whose entire body is
///         a loop of `Cdp.liquidate`. Each scenario ALSO snapshots
///         `<name>__refund` = `vm.lastCallGas().gasRefunded`: an SSTORE x->0
///         accrues a 4,800 refund and EIP-3529 caps the total at gasUsed/5, so
///         the headline number is NOT what the keeper is billed. A twin
///         `test_attr_*` runs the same call between `attrStart()`/`attrStop()`
///         and writes the cold/warm SLOAD, SSTORE-class, calls-in, reverted-call
///         and log decomposition to
///         `gas-audit/results/attr-<scenario><ATTR_SUFFIX>.json`.
///
///         STEADY STATE vs VIRGIN — the axis this suite exists to separate.
///         The FIRST liquidation an engine ever performs pays a one-off
///         zero->nonzero SSTORE bill that no subsequent one pays: `_lastResult`,
///         the stats ring buffer (removed by PROPOSAL D1), `repayPropagation`
///         (removed by PROPOSAL D2),
///         `lastLiquidationTimestampForAsset` and the fee-recipient balances all
///         go cold-to-warm exactly once (measured: 14 zero->nonzero SSTOREs in
///         the engine on the virgin call; in a 5-position batch, position #1
///         cost 1,074,969 against 509,285 for #2..#5). Quoting a virgin number
///         as "Membrane's liquidation gas" overstates the steady state by more
///         than 2x. So `_prime()` burns one throwaway liquidation (a
///         0.5 WETH / 750 CDT position that exactly drains a 750-CDT tier-0
///         bid — see `_prime` for the MEASURED reason a shortfall cannot be
///         used to do this) through the same engine BEFORE the scenario seeds
///         its own bids, and every
///         headline scenario is `_steady`. `S2_bandBreach_virgin` is kept
///         alongside `S2_bandBreach_steady` so the audit can report the
///         first-call premium explicitly; S3/S3b stay virgin so their deltas
///         (funded-slot count, empty-tier walk) are measured against
///         `S2_bandBreach_virgin`, not against a differently-conditioned
///         baseline.
///
///         PRODUCTION SHAPE. The queue is configured the way
///         `script/DeployFullSystem.s.sol` configures it — `maxPremium = 30`
///         (:203 `LQ_MAX_PREMIUM`), `bidThreshold = 1e24` (:204), and
///         `engine.setLiqDebtMinimum(2_000e18)` (:439). The CDP additionally
///         gets `setCdtDenom(bytes32("CDT"))` (:650, Cdp.sol:1155) — without it
///         `_creditPriceWithSource` (Cdp.sol:5176-5190) short-circuits on
///         `denom == 0` and skips its two oracle calls, which the production
///         path DOES make. `Collateral.discoOracle` is force-wired to the real
///         `LtvDisco` (production passes `address(s.disco)`,
///         DeployFullSystem.s.sol:615) so `currentMaxLTV`
///         (Collateral.sol:376-392) makes its `queryAverageLTV` cross-call
///         instead of short-circuiting on a zero address.
///
///         REAL STACK, NOT MOCKS — with three named doubles. The fixture is
///         `RealWiringFixture`: real Cdp / Collateral / Debt / LiquidationEngine
///         / LtvDisco / Transmuter / RevenueDistributor, wired the way
///         `DeployFullSystem` wires them. The doubles are:
///           * `RW_Oracle`  — the price feed for S1/S2/S3/S3b/S5/S6/S1r: ONE
///             SLOAD per `getPrice`, i.e. the cheapest possible oracle and
///             therefore the FLOOR of Membrane's oracle cost. S7b/S7c/S7d
///             replace it with progressively more realistic shapes and price
///             the difference.
///           * `RW_DiscoLtv` — an `IDiscoOracle` double the fixture declares.
///             NOT on the measured path here: this suite wires the REAL
///             `LtvDisco` into `Collateral.discoOracle` instead.
///           * `usdc` — a plain `MembraneToken` standing in for the Transmuter's
///             paired asset, which is an external token in production anyway.
///
///         BASEFEE. `vm.fee(5 gwei)` in `setUp` is load-bearing on the
///         non-isolated path: the engine's minimum-chunk floor is
///         `max(liqDebtMinimum, 50 x gasStipend)` with
///         `gasStipend = 20e18 x basefee / 5 gwei`
///         (LiquidationEngine.sol:791-793, 2416-2431).
///
///         MEASURED CAVEAT — `--isolate` DROPS THE BASEFEE. Foundry 1.5.1 runs
///         each isolated top-level call with `block.basefee == 0` no matter what
///         `vm.fee` was set to (re-asserting `vm.fee(5 gwei)` on the statement
///         before the measured call changes nothing; `test_probe_basefee` prints
///         the value seen inside a top-level call so the claim is re-checkable
///         from the run log). ONLY THE CHUNK FLOOR IS PINNED against this:
///         `setLiqDebtMinimum(2_000e18)` exceeds the 5-gwei stipend floor
///         (50 x 20e18 = 1,000 CDT), so `max(...)` is 2,000 CDT in BOTH modes
///         and every scenario takes the same repay-size code path. The engine's
///         keeper GAS-STIPEND FEE LEG is NOT pinned — `LiquidationEngine.sol:1534`
///         adds `stipend / repayValue` to the caller rate and
///         `_gasStipendValue()` is basefee-linear, so that leg is ZERO under
///         `--isolate` and non-zero without it. On the timer-expiry path (S1)
///         that is one fewer collateral ERC20 `Transfer` and one fewer CDP call
///         in the isolate run. Read isolate S1 as a stipend-free lower bound,
///         and read every isolate number as excluding the stipend fee leg.
///
///         Position shape (S1/S2/S3/S3b/S6/S1r/S7*): 10 WETH @ $2000 backing
///         15,000 CDT = 75% LTV. maxLTV 80%, delay band (80%, 83.2%] (4% window
///         = 0.8 x 1.04 from the real Collateral's `max_threshold_to_delay`).
///         Price 1850 => LTV 81.08% (timer path). Price 1780 => LTV 84.27%
///         (band-breach, immediate). The partial repay target is NOT
///         `loan x (L-B)/(L x (1-B))` off the 80% max LTV: the engine solves
///         back to the system's `avgMaxBorrowLtv` (0.77 = 80% x the 96.25%
///         borrow-LTV haircut), which at price 1780 makes the repay ~5,626 CDT,
///         not ~3,300. Every bid book below is sized against 5,626.
///
///         ACCRUAL PARITY. Exactly ONE `skip(1 days)` per scenario, after the
///         price move and before the measured call, so interest accrual runs
///         inside the measurement window exactly as it does in the Morpho twin.
///         S1 spends its single warp on `skip(8 hours + 1)` instead and gets no
///         second one — via_ir constant-folds `block.timestamp` across repeated
///         warps, so a second warp in one test body silently no-ops
///         (RealWiringFixture.sol:460-463).
///
///         Run with:
///           forge test --match-path 'test/gas-audit/*' --skip CuratorAprRate.t.sol -vv
///           ATTR_SUFFIX=-isolate forge test --match-path 'test/gas-audit/*' \
///             --skip CuratorAprRate.t.sol --isolate -vv
contract MembraneLiquidateGasTest is RealWiringFixture, GasAttribution {
    address internal constant KEEPER = address(0x4444);
    address internal constant BIDDER = address(0x5555);
    /// @dev `_prime`'s throwaway bidder and position owner — deliberately
    ///      distinct from BIDDER/ALICE so the priming liquidation never warms a
    ///      balance slot the measured scenario then reads as already-warm.
    address internal constant PRIMER_BIDDER = address(0x6666);
    address internal constant PRIMER_OWNER = address(0x7777);
    /// @dev PROPOSAL G4: the keeper that ARMS the delay timer in
    ///      `S9_expiry_withArmerSplit`. Every other scenario arms and closes
    ///      with the same `KEEPER`, which is precisely the case G4b's split
    ///      collapses to a single payment — so the split scenario needs a
    ///      second address to have anything to measure.
    address internal constant ARMER_KEEPER = address(0x8888);

    /// @dev Production queue depth: `script/DeployFullSystem.s.sol:203`
    ///      (`LQ_MAX_PREMIUM = 30`). The engine's slot walk touches EVERY tier
    ///      0..maxPremium in `_processWaitingBids` (LiqQueue.sol:1369-1371)
    ///      regardless of budget, so this is itself a gas axis — S3b parks the
    ///      only funded tier at the very top (30) to price the empty-tier walk.
    uint256 internal constant DEFAULT_MAX_PREMIUM = 30;
    /// @dev `script/DeployFullSystem.s.sol:204` (`LQ_BID_THRESHOLD = 1e24`),
    ///      which is also `LiqQueue.MAX_BID_THRESHOLD`.
    uint256 internal constant BID_THRESHOLD = 1_000_000e18;
    /// @dev `LiqQueue.MAX_PREMIUM` (LiqQueue.sol:255) — the code-constant HARD
    ///      CAP, above the production config of 30. Recorded for contrast only;
    ///      no scenario uses it.
    uint256 internal constant MAX_PREMIUM_HARD_CAP = 50;

    /// @dev `Cdp.oracle`. `Cdp.initialize` is one-shot and the
    ///      fixture already spent it, so the S7 scenarios repoint the CDP at a
    ///      different `IOracleMin` by writing the slot directly. Slot index from
    ///      `forge inspect Cdp storageLayout`.
    ///      PROPOSAL D2 moved this 34 -> 29: deleting `repayPropagation`
    ///      (5 slots, declared ahead of `oracle`) shifts every later Cdp slot
    ///      down by five. `_pointCdpAtOracle`'s `require` makes a wrong index a
    ///      loud failure, not a silently mis-measured scenario.
    uint256 internal constant CDP_ORACLE_SLOT = 29;
    /// @dev `Collateral.discoOracle` (Collateral.sol:86). `Collateral.initialize`
    ///      is likewise one-shot (Collateral.sol:573-585) and the fixture spent
    ///      it with `address(0)`, so the production wiring is restored by slot
    ///      write. Slot index from `forge inspect Collateral storageLayout`.
    uint256 internal constant COLLATERAL_DISCO_ORACLE_SLOT = 7;
    /// @dev `{feeExtractor (offset 0, 20 B) | _liqFee (offset 20, 12 B)}`
    ///      (LiquidationEngine.sol:424-441). Slot index from
    ///      `forge inspect LiquidationEngine storageLayout`.
    ///
    ///      The engine's protocol `liqFee` has NO plain setter — it is one of
    ///      the three timelocked fields
    ///      (`AccessControl.requestConfigChange` :229 →`executeConfigChange`
    ///      :258 → `LiquidationEngine._applyConfigChange` :814), so changing it
    ///      through its own API would need `skip(14 days)` and shift the whole
    ///      accrual timeline; and a freshly-constructed fee-0 engine could not
    ///      be reached at all, because `Cdp.initialize` pins the engine pointer
    ///      one-shot (Cdp.sol:1008) and the fixture already spent it
    ///      (RealWiringFixture.sol:305). Zeroing the packed field in place is
    ///      therefore the only way to hold every OTHER input identical to the
    ///      twin scenario. `_zeroProtocolLiqFee` re-reads both fields
    ///      afterwards, so a layout drift fails loudly instead of silently
    ///      measuring the wrong thing.
    ///      PROPOSAL D3 moved this 16 -> 10: moving `_lastResult` (6 slots,
    ///      declared ahead of every engine pointer) into transient storage
    ///      shifts every later engine slot down by six. The two `require`s in
    ///      `_zeroProtocolLiqFee` make a wrong index a loud failure, not a
    ///      silently mis-measured scenario.
    uint256 internal constant ENGINE_FEE_EXTRACTOR_LIQFEE_SLOT = 10;

    /// @dev `LiquidationEngine.sol:584` / `:583` — the two fee events emitted by
    ///      the SAME per-asset loop (`:1590` guards the protocol leg on
    ///      `protoAmt > 0`).
    bytes32 private constant SIG_PROTOCOL_FEE_PAID = keccak256("ProtocolFeePaid(uint256,address,bytes32,uint256)");
    bytes32 private constant SIG_CALLER_FEE_PAID = keccak256("CallerFeePaid(uint256,address,bytes32,uint256)");

    LiqQueue internal queue;
    LiquidationEscrow internal escrowC;
    LqProfileRegistry internal lqRegistry;
    TranchePotAdapter internal lqPot;
    MembraneBatchLiquidator internal batch;
    GasAuditControls internal controls;

    // ---- S7 oracle plumbing (all zero unless the scenario builds them) ----
    OracleMinShapeAdapter internal shapeAdapter;
    AggregatorV3Mock internal shapeFeed;
    PtOracleMock internal shapePtOracle;
    Oracle internal realOracle;
    ChainlinkAdapter internal realChainlink;
    GasAuditAggregator internal realWethAgg;
    GasAuditAggregator internal realCdtAgg;

    function setUp() public virtual override {
        super.setUp();
        // Mainnet-realistic basefee. See the contract-level BASEFEE note: this
        // pins nothing on its own, the chunk floor is pinned by
        // `setLiqDebtMinimum(2_000e18)` in `_wireEngine`.
        vm.fee(5 gwei);
        batch = new MembraneBatchLiquidator();
        controls = new GasAuditControls();

        // PRODUCTION WIRING the fixture leaves off but the measured path reads.
        // (1) CDT oracle key — DeployFullSystem.s.sol:650. The fixture already
        //     publishes `CDT = 1e18` on the stub oracle
        //     (RealWiringFixture.sol:168); without the denom the CDP never asks.
        vm.prank(OWNER);
        cdp.setCdtDenom(CDT_DENOM);
        // (2) Collateral's LTV oracle — DeployFullSystem.s.sol:615 passes
        //     `address(s.disco)`; the fixture passes `address(0)`
        //     (RealWiringFixture.sol:296) which makes `currentMaxLTV`
        //     short-circuit before the cross-call. With zero MBRN deposited,
        //     `LtvDisco.queryAverageLTV` early-returns 0 on its first SLOAD
        //     (LtvDisco.sol:1701-1702) and `Collateral` falls back to
        //     `temp_ltv` — identical position math, one real cross-call added.
        //     That is the FLOOR of the production shape: a live Disco with
        //     deposits reads ~3 slots instead of 1. Seeding those deposits is
        //     not an option here — a fresh deposit makes `raw == totalVt`, so
        //     `queryAverageLTV` returns 100% capped to `MAX_LTV_HARD_CAP` and
        //     the 75%-LTV position stops being liquidatable at all.
        vm.store(
            address(collateral),
            bytes32(COLLATERAL_DISCO_ORACLE_SLOT),
            bytes32(uint256(uint160(address(disco))))
        );
        require(address(collateral.discoOracle()) == address(disco), "setUp: discoOracle wiring");
    }

    // =================================================================
    // measurement
    // =================================================================

    /// @dev Snapshot the call that just returned, plus its refund. `gasRefunded`
    ///      is sampled AFTER `snapshotGasLastCall` because both read the same
    ///      last-call register and cheatcode frames do not overwrite it.
    function _snap(string memory name) internal {
        vm.snapshotGasLastCall("membrane", name);
        Vm.Gas memory g = vm.lastCallGas();
        int64 refund = g.gasRefunded;
        vm.snapshotValue("membrane", string.concat(name, "__refund"), refund > 0 ? uint256(uint64(refund)) : 0);
    }

    // =================================================================
    // wiring
    // =================================================================

    /// @notice Parameterised twin of `N1CdpThresholdToDelay._wireRealEngine`
    ///         (test/N1CdpThresholdToDelay.t.sol:74-111): real
    ///         LiquidationEscrow + real LiqQueue, engine initialised exactly as
    ///         `script/DeployFullSystem.s.sol:549-559` does (CDP is
    ///         positionView + feeExtractor + badDebtSink).
    /// @dev    Bid seeding is deliberately NOT part of this: `_prime()` has to
    ///         run between the wiring and the scenario's own bids.
    function _wireEngine() internal {
        _wireEngine(DEFAULT_MAX_PREMIUM);
    }

    function _wireEngine(uint256 maxPremium) internal {
        escrowC = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        queue = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(escrowC));
        escrowC.setQueue(address(queue));

        vm.startPrank(OWNER);
        queue.initialize(address(engine));
        queue.addQueue(WETH, maxPremium, BID_THRESHOLD, IERC20(address(wethToken)));
        engine.initialize(
            address(cdp), // badDebtSink
            address(0), // debtAuction
            address(cdp), // feeExtractor
            address(queue), // liqQueue
            address(cdp), // positionView
            OWNER, // protocolFeeRecipient
            address(0) // transmuterAssign
        );
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(WETH, IERC20(address(wethToken)));
        // `script/DeployFullSystem.s.sol:439`. Also the basefee pin: 2,000 CDT
        // exceeds the 5-gwei stipend floor (50 x 20e18 = 1,000 CDT), so
        // `max(liqDebtMinimum, 50 x gasStipend)` is 2,000 in both the isolated
        // (basefee 0) and non-isolated (basefee 5 gwei) runs and no scenario
        // changes code path between modes.
        engine.setLiqDebtMinimum(2_000e18);
        cdt.grantRole(cdt.BURNER_ROLE(), address(queue));
        cdt.grantRole(cdt.BURNER_ROLE(), address(escrowC));
        vm.stopPrank();
    }

    /// @param premiums Premium tier of each seeded bid.
    /// @param amounts  CDT size of each seeded bid (parallel to `premiums`).
    function _seedBids(address bidder, uint256[] memory premiums, uint256[] memory amounts) internal {
        require(premiums.length == amounts.length, "bid arrays");
        uint256 total;
        for (uint256 i; i < amounts.length; ++i) {
            total += amounts[i];
        }
        vm.prank(OWNER);
        cdt.mint(bidder, total);
        vm.startPrank(bidder);
        cdt.approve(address(escrowC), total);
        for (uint256 i; i < premiums.length; ++i) {
            queue.submitBid(WETH, premiums[i], amounts[i], address(0));
        }
        vm.stopPrank();
    }

    /// @notice STEADY STATE. Burn one throwaway liquidation through the freshly
    ///         wired engine so every zero->nonzero slot on the shared path
    ///         (`_lastResult`, the stats ring buffer — removed by PROPOSAL D1,
    ///         `repayPropagation` — removed by PROPOSAL D2,
    ///         `lastLiquidationTimestampForAsset`, the protocol-fee recipient's
    ///         token balances) is already non-zero when the measured call runs.
    /// @dev    MUST run after `_wireEngine()` and BEFORE the scenario seeds its
    ///         own bids: the priming bid is the only depth in the book and sits
    ///         at tier 0, so it MUST end at `totalBidAmount == 0` (asserted) or
    ///         the scenario's own tier would no longer be the first funded tier
    ///         the walk finds — which would silently change the scenario's bid
    ///         book instead of only its warm/cold state.
    ///
    ///         MEASURED (2026-09-15): the obvious priming recipe — a full-size
    ///         10 WETH / 15,000 CDT position against a deliberately UNDERSIZED
    ///         4,000-CDT bid, relying on the "queue ran dry" shortfall branch to
    ///         drain the tier — DOES NOT WORK. It reverts
    ///         `PositionUnsolventPostOp(1, 11000e18, 9636.99e18)`: the engine
    ///         seizes collateral for the full intended chunk but can only repay
    ///         what the queue funded, so the throwaway position ends the call
    ///         underwater and the post-op solvency guard rejects the whole
    ///         liquidation. A partial repay is NOT allowed to leave a position
    ///         insolvent, so a shortfall can never be used to drain a tier.
    ///
    ///         The working recipe instead makes the priming liquidation EXACTLY
    ///         consume its bid: a 0.5 WETH / 750 CDT position is below the
    ///         2,000-CDT chunk floor, so `loanValue < dMin` forces a FULL repay
    ///         (LiquidationEngine.sol:2425-2427) of exactly 750 CDT against a
    ///         750-CDT tier-0 bid. Tier 0 lands on zero, the throwaway position
    ///         ends at zero debt (solvent), and every one-off engine slot is
    ///         warm for the measured call.
    function _prime() internal {
        _seedBids(PRIMER_BIDDER, _u(0), _u(750e18));

        vm.prank(OWNER);
        wethToken.mint(PRIMER_OWNER, 100e18);
        vm.prank(PRIMER_OWNER);
        wethToken.approve(address(cdp), type(uint256).max);

        uint256 pid = _openBorrow(PRIMER_OWNER, 0.5e18, 750e18);
        _setWethPrice(1780e18);
        vm.prank(KEEPER);
        cdp.liquidate(pid, PRIMER_OWNER);

        (uint256 t0,,,,,,) = queue.getSlot(WETH, 0);
        require(t0 == 0, "_prime: tier 0 must be fully drained");
        require(cdp.positionDebt(pid) == 0, "_prime: throwaway position must be fully repaid");
        _setWethPrice(2000e18);
    }

    /// @notice Minimal replica of `_wireLiquidationBackstop`
    ///         (script/DeployFullSystem.s.sol:1028-1057). With this wired,
    ///         `LiqQueue`'s walk gains two pre-walk external calls
    ///         (`biddingEscrowTotalOf`, `potUsable` — LiqQueue.sol:1387-1391)
    ///         plus one `lqRegistry.legConsume(...)` per visited premium tier
    ///         (LiqQueue.sol:2184-2185), even for tiers with zero escrowed
    ///         depth. That per-tier external call is the whole point of S1r.
    /// @dev    Call AFTER `_wireEngine` — `setLqBackstop` is SET-ONCE
    ///         (LiqQueue.sol:791-794) and `submitBid` never touches the
    ///         registry (LiqQueue.sol:1150-1219), so bid seeding order is free.
    function _wireRegistryBackstop() internal {
        lqPot = new TranchePotAdapter(address(cdt), address(transmuter));
        lqRegistry = new LqProfileRegistry(OWNER, GOV);

        vm.startPrank(OWNER);
        lqRegistry.initialize(address(lqPot));
        lqRegistry.setLiquidator(address(queue));
        lqRegistry.setVirtualSeeder(address(transmuter));
        transmuter.setLqRegistry(address(lqRegistry));
        transmuter.setLiquidationConsumer(address(queue));
        queue.setLqBackstop(address(lqRegistry), address(transmuter));
        vm.stopPrank();
    }

    // =================================================================
    // price plumbing — one entrypoint, three back ends
    // =================================================================

    /// @dev Moves the WETH price whichever oracle the CDP is currently pointed
    ///      at. S7b/S7c drive the shared shape mocks' aggregator; S7d/S7e drive
    ///      the real Chainlink aggregator; everything else drives the fixture's
    ///      one-SLOAD stub. 8-decimal feeds take `p18 / 1e10`.
    function _setWethPrice(uint256 p18) internal {
        if (address(shapeFeed) != address(0)) {
            shapeFeed.setAnswer(int256(p18 / 1e10));
            return;
        }
        if (address(realWethAgg) != address(0)) {
            realWethAgg.set(int256(p18 / 1e10), block.timestamp);
            return;
        }
        oracle.setPrice(WETH, p18);
    }

    /// @dev The suite's ONE warp (see the ACCRUAL PARITY note). Real Chainlink
    ///      feeds carry a 3,600s staleness window, so they are re-stamped at the
    ///      post-warp timestamp with their existing answers — the price does not
    ///      move, only `updatedAt`.
    function _skipAccrual() internal {
        skip(1 days);
        if (address(realWethAgg) != address(0)) {
            realWethAgg.set(realWethAgg.answer(), block.timestamp);
            realCdtAgg.set(realCdtAgg.answer(), block.timestamp);
        }
    }

    /// @dev `Cdp.initialize` is one-shot and already spent by the fixture, so
    ///      the S7 scenarios repoint the CDP's `IOracleMin` by slot write.
    function _pointCdpAtOracle(address o) internal {
        vm.store(address(cdp), bytes32(CDP_ORACLE_SLOT), bytes32(uint256(uint160(o))));
        require(address(cdp.oracle()) == o, "_pointCdpAtOracle: slot write failed");
    }

    // =================================================================
    // scenario setups
    // =================================================================

    /// @dev S1: arm the 8h timer in-band, then advance past it. That advance is
    ///      this scenario's ONE warp — no `skip(1 days)` on top.
    function _setupS1steady() internal returns (uint256 pid) {
        _wireEngine();
        _prime();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        oracle.setPrice(WETH, 1850e18); // LTV 81.08% -> inside (80%, 83.2%]
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE); // arms LiquidationTimerStarted
        assertTrue(engine.isTimerActive(pid, ALICE), "S1 precondition: timer armed");
        skip(8 hours + 1);
    }

    function _setupS2steady() internal returns (uint256 pid) {
        _wireEngine();
        _prime();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        oracle.setPrice(WETH, 1780e18); // LTV 84.27% > 83.2% -> immediate
        _skipAccrual();
    }

    /// @dev The virgin twin of S2: identical in every respect EXCEPT that the
    ///      engine has never liquidated before. `S2_virgin - S2_steady` is the
    ///      one-off first-call premium.
    function _setupS2virgin() internal returns (uint256 pid) {
        _wireEngine();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        oracle.setPrice(WETH, 1780e18);
        _skipAccrual();
    }

    /// @dev S3: the ~5,626-CDT repay spread across three funded tiers (1, 2, 3).
    ///      VIRGIN by design — compare against `S2_bandBreach_virgin`.
    function _setupS3virgin() internal returns (uint256 pid) {
        _wireEngine();
        _seedBids(BIDDER, _u3(1, 2, 3), _u3(800e18, 800e18, 10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        oracle.setPrice(WETH, 1780e18);
        _skipAccrual();
    }

    /// @dev S3b: identical depth to S2 but parked at premium 30, the top of the
    ///      production queue, so the walk crosses 30 empty tiers before it finds
    ///      anything. `S3b - S2_virgin` is the empty-tier walk cost.
    function _setupS3bVirgin() internal returns (uint256 pid) {
        _wireEngine();
        _seedBids(BIDDER, _u(DEFAULT_MAX_PREMIUM), _u(10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        oracle.setPrice(WETH, 1780e18);
        _skipAccrual();
    }

    /// @dev S5: 0.5 WETH @ $2000 backing 750 CDT. 750 < the 2,000-CDT floor, so
    ///      `loanValue < dMin` forces a FULL repay
    ///      (LiquidationEngine.sol:2425-2427). NOTE the position is NOT closed:
    ///      the debt goes to zero but the residual WETH stays deposited, so this
    ///      is a debt-zeroing partial-seizure, not Morpho's full-close shape.
    function _setupS5steady() internal returns (uint256 pid) {
        _wireEngine();
        _prime();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        pid = _openBorrow(ALICE, 0.5e18, 750e18);
        oracle.setPrice(WETH, 1780e18);
        _skipAccrual();
    }

    function _setupS6steady(uint256 n) internal returns (uint256[] memory pids, address[] memory owners) {
        _wireEngine();
        _prime();
        _seedBids(BIDDER, _u(1), _u(200_000e18));
        pids = new uint256[](n);
        owners = new address[](n);
        for (uint256 i; i < n; ++i) {
            address o = address(uint160(0x9000 + i));
            owners[i] = o;
            vm.prank(OWNER);
            wethToken.mint(o, 100e18);
            vm.prank(o);
            wethToken.approve(address(cdp), type(uint256).max);
            pids[i] = _openBorrow(o, 10e18, 15_000e18);
        }
        oracle.setPrice(WETH, 1780e18);
        _skipAccrual();
    }

    function _setupS1rSteady() internal returns (uint256 pid) {
        _wireEngine();
        _wireRegistryBackstop();
        _prime();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        oracle.setPrice(WETH, 1780e18);
        _skipAccrual();
    }

    /// @dev S7b: price WETH through `ChainlinkShapedOracle` — ONE external call
    ///      plus TWO SLOADs — the SAME mock the Morpho twin's M7b uses, behind
    ///      an `IOracleMin` face. Everything else is S2_steady.
    function _setupS7b() internal returns (uint256 pid) {
        AggregatorV3Mock feed = new AggregatorV3Mock();
        ChainlinkShapedOracle shape = new ChainlinkShapedOracle(IAggregatorV3Minimal(address(feed)), 1e28);
        shapeAdapter = new OracleMinShapeAdapter(WETH, address(shape), 1e18);
        shapeAdapter.setFlatPrice(CDT_DENOM, 1e18);
        shapeFeed = feed;
        _setWethPrice(2000e18);
        _pointCdpAtOracle(address(shapeAdapter));

        _wireEngine();
        _prime();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        _setWethPrice(1780e18);
        _skipAccrual();
    }

    /// @dev S7c: price WETH through `TwapShapedOracle` — TWO external calls and
    ///      FIVE SLOADs (a 4-slot simulated observation buffer plus the feed) —
    ///      the SAME mock as the Morpho twin's M7c. `S7c - S7b` is the
    ///      TWAP-over-Chainlink oracle premium, measurable on both protocols.
    function _setupS7c() internal returns (uint256 pid) {
        AggregatorV3Mock feed = new AggregatorV3Mock();
        PtOracleMock pt = new PtOracleMock(1e18);
        TwapShapedOracle shape = new TwapShapedOracle(
            IPtOracleMinimal(address(pt)), IAggregatorV3Minimal(address(feed)), address(0xBEEF), 1800
        );
        shapeAdapter = new OracleMinShapeAdapter(WETH, address(shape), 1e18);
        shapeAdapter.setFlatPrice(CDT_DENOM, 1e18);
        shapeFeed = feed;
        shapePtOracle = pt;
        _setWethPrice(2000e18);
        _pointCdpAtOracle(address(shapeAdapter));

        _wireEngine();
        _prime();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        _setWethPrice(1780e18);
        _skipAccrual();
    }

    /// @dev S7d: the REAL `contracts/Oracle.sol` + REAL
    ///      `contracts/oracle/ChainlinkAdapter.sol`, the shape a production
    ///      Membrane deployment actually prices through. The ONLY double in the
    ///      chain is `StubOracleFactory`, which exists because
    ///      `OracleTemplateFactory` has no Chainlink template kind and so can
    ///      never authorise a `ChainlinkAdapter` through
    ///      `Oracle.setAdapterSource`'s `isAdapter` gate (Oracle.sol:259-266).
    ///      Oracle params mirror the deploy script: staleness 600
    ///      (DeployFullSystem.s.sol:205 `ORACLE_FALLBACK_STALENESS_S`),
    ///      max deviation 5e16 (:206).
    function _setupS7d() internal returns (uint256 pid) {
        _buildRealChainlinkOracle();
        _pointCdpAtOracle(address(realOracle));

        _wireEngine();
        _prime();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        _setWethPrice(1780e18);
        _skipAccrual();
    }

    function _buildRealChainlinkOracle() internal {
        realWethAgg = new GasAuditAggregator(8);
        realCdtAgg = new GasAuditAggregator(8);
        realWethAgg.set(2000e8, block.timestamp);
        realCdtAgg.set(1e8, block.timestamp);

        realChainlink = new ChainlinkAdapter(address(this));
        realChainlink.setFeed(WETH, address(realWethAgg), 8, 3600);
        realChainlink.setFeed(CDT_DENOM, address(realCdtAgg), 8, 3600);

        StubOracleFactory f = new StubOracleFactory();
        f.approve(address(realChainlink));

        realOracle = new Oracle(OWNER, GOV, 600, 5e16, 1e17);
        vm.startPrank(OWNER);
        realOracle.setOracleFactory(address(f));
        realOracle.setAdapterSource(WETH, address(realChainlink));
        realOracle.setAdapterSource(CDT_DENOM, address(realChainlink));
        vm.stopPrank();

        (uint256 p,) = realOracle.getPrice(WETH);
        require(p == 2000e18, "S7d: real oracle must price WETH at 2000e18");
    }

    // =================================================================
    // S1 — timer expiry, one funded slot
    // =================================================================

    function test_S1_timerExpiry_steady() public {
        uint256 pid = _setupS1steady();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S1_timerExpiry_steady");

        assertLt(cdp.positionDebt(pid), debtBefore, "S1: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S1: true partial");
        assertFalse(engine.isTimerActive(pid, ALICE), "S1: timer cleared");
    }

    function test_attr_S1_timerExpiry_steady() public {
        uint256 pid = _setupS1steady();
        uint256 debtBefore = cdp.positionDebt(pid);

        (address[] memory a, string[] memory l) = _attrAccounts();
        vm.prank(KEEPER);
        attrStart();
        cdp.liquidate(pid, ALICE);
        attrStop("S1_timerExpiry_steady", a, l);

        assertLt(cdp.positionDebt(pid), debtBefore, "S1 attr: debt repaid");
    }

    // =================================================================
    // S2 — band breach, one funded slot (the headline baseline)
    // =================================================================

    function test_S2_bandBreach_steady() public {
        uint256 pid = _setupS2steady();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S2_bandBreach_steady");

        assertLt(cdp.positionDebt(pid), debtBefore, "S2: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S2: true partial");
        assertFalse(engine.isTimerActive(pid, ALICE), "S2: breach path arms no timer");
    }

    function test_attr_S2_bandBreach_steady() public {
        uint256 pid = _setupS2steady();
        uint256 debtBefore = cdp.positionDebt(pid);

        (address[] memory a, string[] memory l) = _attrAccounts();
        vm.prank(KEEPER);
        attrStart();
        cdp.liquidate(pid, ALICE);
        attrStop("S2_bandBreach_steady", a, l);

        assertLt(cdp.positionDebt(pid), debtBefore, "S2 attr: debt repaid");
    }

    /// @notice Slot-level twin of `test_attr_S2_bandBreach_steady`: identical
    ///         setup and identical measured call, but the recording is dumped
    ///         as one JSONL row per storage access (in execution order) so each
    ///         slot can be attributed to a declared variable.
    /// @dev    Run NON-isolate — `--isolate` re-frames the call and the row
    ///         order is what the mapper reads:
    ///           forge test --skip CuratorAprRate.t.sol \
    ///             --match-path 'test/gas-audit/*' --match-test 'test_slots_' -vv
    function test_slots_S2_bandBreach_steady() public {
        uint256 pid = _setupS2steady();
        uint256 debtBefore = cdp.positionDebt(pid);

        (address[] memory a, string[] memory l) = _attrAccounts();
        vm.prank(KEEPER);
        slotsStart();
        cdp.liquidate(pid, ALICE);
        slotsStop("S2_bandBreach_steady", a, l);

        assertLt(cdp.positionDebt(pid), debtBefore, "S2 slots: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S2 slots: true partial");
    }

    function test_S2_bandBreach_virgin() public {
        uint256 pid = _setupS2virgin();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S2_bandBreach_virgin");

        assertLt(cdp.positionDebt(pid), debtBefore, "S2v: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S2v: true partial");
    }

    function test_attr_S2_bandBreach_virgin() public {
        uint256 pid = _setupS2virgin();
        uint256 debtBefore = cdp.positionDebt(pid);

        (address[] memory a, string[] memory l) = _attrAccounts();
        vm.prank(KEEPER);
        attrStart();
        cdp.liquidate(pid, ALICE);
        attrStop("S2_bandBreach_virgin", a, l);

        assertLt(cdp.positionDebt(pid), debtBefore, "S2v attr: debt repaid");
    }

    // =================================================================
    // S3 — band breach spanning three funded slots (virgin)
    // =================================================================

    function test_S3_bandBreach_3slots_virgin() public {
        uint256 pid = _setupS3virgin();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S3_bandBreach_3slots_virgin");

        assertLt(cdp.positionDebt(pid), debtBefore, "S3: debt repaid");
        _assertThreeSlotConsumption();
    }

    function test_attr_S3_bandBreach_3slots_virgin() public {
        uint256 pid = _setupS3virgin();
        uint256 debtBefore = cdp.positionDebt(pid);

        (address[] memory a, string[] memory l) = _attrAccounts();
        vm.prank(KEEPER);
        attrStart();
        cdp.liquidate(pid, ALICE);
        attrStop("S3_bandBreach_3slots_virgin", a, l);

        assertLt(cdp.positionDebt(pid), debtBefore, "S3 attr: debt repaid");
        _assertThreeSlotConsumption();
    }

    /// @dev `LiqQueue.getSlot` (LiqQueue.sol:1629) is the per-tier observable:
    ///      a fully drained tier is zeroed by `_drainSlot` (LiqQueue.sol:1966),
    ///      a partially filled tier keeps `total - cdtToConsume` via
    ///      `_partialDraw` (LiqQueue.sol:2023).
    function _assertThreeSlotConsumption() internal view {
        (uint256 t1,,,,,,) = queue.getSlot(WETH, 1);
        (uint256 t2,,,,,,) = queue.getSlot(WETH, 2);
        (uint256 t3,,,,,,) = queue.getSlot(WETH, 3);
        assertEq(t1, 0, "S3: tier 1 fully consumed");
        assertEq(t2, 0, "S3: tier 2 fully consumed");
        assertGt(t3, 0, "S3: tier 3 only partially consumed");
        assertLt(t3, 10_000e18, "S3: tier 3 was drawn on");
    }

    // =================================================================
    // S3b — band breach, depth parked above 30 empty tiers (virgin)
    // =================================================================

    function test_S3b_bandBreach_walk30_virgin() public {
        uint256 pid = _setupS3bVirgin();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S3b_bandBreach_walk30_virgin");

        assertLt(cdp.positionDebt(pid), debtBefore, "S3b: debt repaid");
        (uint256 tTop,,,,,,) = queue.getSlot(WETH, DEFAULT_MAX_PREMIUM);
        assertLt(tTop, 10_000e18, "S3b: the top-tier bid was drawn on");
    }

    // =================================================================
    // S5 — sub-floor position whose debt is forced to zero
    // =================================================================

    function test_S5_smallPosition_debtZeroed_steady() public {
        uint256 pid = _setupS5steady();
        assertLt(cdp.positionDebt(pid), 2_000e18, "S5 precondition: debt < the 2,000-CDT floor");

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S5_smallPosition_debtZeroed_steady");

        assertEq(cdp.positionDebt(pid), 0, "S5: forced FULL repay, no residual debt");
    }

    function test_attr_S5_smallPosition_debtZeroed_steady() public {
        uint256 pid = _setupS5steady();

        (address[] memory a, string[] memory l) = _attrAccounts();
        vm.prank(KEEPER);
        attrStart();
        cdp.liquidate(pid, ALICE);
        attrStop("S5_smallPosition_debtZeroed_steady", a, l);

        assertEq(cdp.positionDebt(pid), 0, "S5 attr: forced FULL repay");
    }

    // =================================================================
    // S6 — N-position batch through one wrapper call
    // =================================================================

    function test_S6_batch_N1_steady() public {
        _runBatch(1, "S6_batch_N1_steady");
    }

    function test_S6_batch_N5_steady() public {
        _runBatch(5, "S6_batch_N5_steady");
    }

    function test_S6_batch_N20_steady() public {
        _runBatch(20, "S6_batch_N20_steady");
    }

    function _runBatch(uint256 n, string memory name) internal {
        (uint256[] memory pids, address[] memory owners) = _setupS6steady(n);
        uint256[] memory before = _debts(pids);

        vm.prank(KEEPER);
        batch.liquidateMany(address(cdp), pids, owners);
        _snap(name);

        _assertAllReduced(pids, before);
    }

    function test_attr_S6_batch_N5_steady() public {
        (uint256[] memory pids, address[] memory owners) = _setupS6steady(5);
        uint256[] memory before = _debts(pids);

        (address[] memory a, string[] memory l) = _attrAccounts();
        vm.prank(KEEPER);
        attrStart();
        batch.liquidateMany(address(cdp), pids, owners);
        attrStop("S6_batch_N5_steady", a, l);

        _assertAllReduced(pids, before);
    }

    function _debts(uint256[] memory pids) internal view returns (uint256[] memory d) {
        d = new uint256[](pids.length);
        for (uint256 i; i < pids.length; ++i) {
            d[i] = cdp.positionDebt(pids[i]);
        }
    }

    function _assertAllReduced(uint256[] memory pids, uint256[] memory before) internal view {
        for (uint256 i; i < pids.length; ++i) {
            assertLt(cdp.positionDebt(pids[i]), before[i], "S6: every position's debt reduced");
        }
    }

    // =================================================================
    // S1r — band breach with the LqProfileRegistry backstop wired
    // =================================================================

    function test_S1r_bandBreach_registryWired_steady() public {
        uint256 pid = _setupS1rSteady();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S1r_bandBreach_registryWired_steady");

        assertLt(cdp.positionDebt(pid), debtBefore, "S1r: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S1r: true partial");
    }

    function test_attr_S1r_bandBreach_registryWired_steady() public {
        uint256 pid = _setupS1rSteady();
        uint256 debtBefore = cdp.positionDebt(pid);

        (address[] memory a, string[] memory l) = _attrAccountsWithRegistry();
        vm.prank(KEEPER);
        attrStart();
        cdp.liquidate(pid, ALICE);
        attrStop("S1r_bandBreach_registryWired_steady", a, l);

        assertLt(cdp.positionDebt(pid), debtBefore, "S1r attr: debt repaid");
    }

    /// @notice Slot-level twin of `test_attr_S1r_bandBreach_registryWired_steady`
    ///         (the production shape: LqProfileRegistry backstop wired).
    function test_slots_S1r_bandBreach_registryWired_steady() public {
        uint256 pid = _setupS1rSteady();
        uint256 debtBefore = cdp.positionDebt(pid);

        (address[] memory a, string[] memory l) = _attrAccountsWithRegistry();
        vm.prank(KEEPER);
        slotsStart();
        cdp.liquidate(pid, ALICE);
        slotsStop("S1r_bandBreach_registryWired_steady", a, l);

        assertLt(cdp.positionDebt(pid), debtBefore, "S1r slots: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S1r slots: true partial");
    }

    // =================================================================
    // fee0 — the owner-ruled production shape: protocol liquidation fee 0
    // =================================================================
    //
    // The owner ruled the protocol liquidation fee is 0 in production (the
    // deploy scripts set `LIQ_FEE = 0`), and the engine already skips the
    // protocol leg when the amount is 0 (`LiquidationEngine.sol:1590`
    // `if (protoAmt > 0)`). These two scenarios price that shape.
    //
    // They are the fee-0 twins of `S2_bandBreach_steady` and
    // `S1r_bandBreach_registryWired_steady`: IDENTICAL setup, identical bids,
    // identical position, identical warm/cold state — the fee is zeroed as the
    // very LAST setup step, AFTER `_prime()`, so everything the twin warms is
    // warmed here too and the ONLY difference is inside the measured call.

    /// @dev Zero the engine's protocol `liqFee` in place, preserving the
    ///      `feeExtractor` that shares its slot. See
    ///      `ENGINE_FEE_EXTRACTOR_LIQFEE_SLOT` for why this is a slot write and
    ///      not a setter call.
    function _zeroProtocolLiqFee() internal {
        address ext = address(engine.feeExtractor());
        require(ext != address(0), "fee0: call after _wireEngine");
        require(engine.liqFee() != 0, "fee0: fee already 0, scenario is not a twin");

        bytes32 slot = bytes32(ENGINE_FEE_EXTRACTOR_LIQFEE_SLOT);
        uint256 w = uint256(vm.load(address(engine), slot));
        // Keep the low 160 bits (`feeExtractor`), clear the high 96 (`_liqFee`).
        vm.store(address(engine), slot, bytes32(w & uint256(type(uint160).max)));

        require(engine.liqFee() == 0, "fee0: liqFee slot write failed (layout drift?)");
        require(address(engine.feeExtractor()) == ext, "fee0: slot write clobbered feeExtractor");
    }

    function _setupS2steadyFee0() internal returns (uint256 pid) {
        pid = _setupS2steady();
        _zeroProtocolLiqFee();
    }

    function _setupS1rSteadyFee0() internal returns (uint256 pid) {
        pid = _setupS1rSteady();
        _zeroProtocolLiqFee();
    }

    /// @dev With `liqFee == 0` the protocol leg is skipped for every asset, so
    ///      `ProtocolFeePaid` must be absent — while `CallerFeePaid` must still
    ///      fire, because the keeper rate carries the gas stipend independently
    ///      of the protocol rate (`LiquidationEngine.sol:1559-1563`).
    function _assertFee0Events() internal {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool keeperPaid;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            bytes32 sig = logs[i].topics[0];
            assertTrue(sig != SIG_PROTOCOL_FEE_PAID, "fee0: ProtocolFeePaid must not be emitted");
            if (sig == SIG_CALLER_FEE_PAID) keeperPaid = true;
        }
        assertTrue(keeperPaid, "fee0: the keeper fee is still paid");
    }

    function test_S2_bandBreach_steady_fee0() public {
        uint256 pid = _setupS2steadyFee0();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.recordLogs();
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S2_bandBreach_steady_fee0");

        _assertFee0Events();
        assertLt(cdp.positionDebt(pid), debtBefore, "S2 fee0: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S2 fee0: true partial");
        assertFalse(engine.isTimerActive(pid, ALICE), "S2 fee0: breach path arms no timer");
    }

    function test_S1r_bandBreach_registryWired_steady_fee0() public {
        uint256 pid = _setupS1rSteadyFee0();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.recordLogs();
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S1r_bandBreach_registryWired_steady_fee0");

        _assertFee0Events();
        assertLt(cdp.positionDebt(pid), debtBefore, "S1r fee0: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S1r fee0: true partial");
    }

    // =================================================================
    // S7 — oracle shapes
    // =================================================================

    function test_S7b_oracleChainlinkShape_steady() public {
        uint256 pid = _setupS7b();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S7b_oracleChainlinkShape_steady");

        assertLt(cdp.positionDebt(pid), debtBefore, "S7b: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S7b: true partial");
    }

    function test_attr_S7b_oracleChainlinkShape_steady() public {
        uint256 pid = _setupS7b();
        uint256 debtBefore = cdp.positionDebt(pid);

        (address[] memory a, string[] memory l) = _attrAccountsWithOracleChain();
        vm.prank(KEEPER);
        attrStart();
        cdp.liquidate(pid, ALICE);
        attrStop("S7b_oracleChainlinkShape_steady", a, l);

        assertLt(cdp.positionDebt(pid), debtBefore, "S7b attr: debt repaid");
    }

    function test_S7c_oracleTwapShape_steady() public {
        uint256 pid = _setupS7c();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S7c_oracleTwapShape_steady");

        assertLt(cdp.positionDebt(pid), debtBefore, "S7c: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S7c: true partial");
    }

    function test_attr_S7c_oracleTwapShape_steady() public {
        uint256 pid = _setupS7c();
        uint256 debtBefore = cdp.positionDebt(pid);

        (address[] memory a, string[] memory l) = _attrAccountsWithOracleChain();
        vm.prank(KEEPER);
        attrStart();
        cdp.liquidate(pid, ALICE);
        attrStop("S7c_oracleTwapShape_steady", a, l);

        assertLt(cdp.positionDebt(pid), debtBefore, "S7c attr: debt repaid");
    }

    function test_S7d_oracleRealChainlinkAdapter_steady() public {
        uint256 pid = _setupS7d();
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S7d_oracleRealChainlinkAdapter_steady");

        assertLt(cdp.positionDebt(pid), debtBefore, "S7d: debt repaid");
        assertGt(cdp.positionDebt(pid), 0, "S7d: true partial");
    }

    function test_attr_S7d_oracleRealChainlinkAdapter_steady() public {
        uint256 pid = _setupS7d();
        uint256 debtBefore = cdp.positionDebt(pid);

        (address[] memory a, string[] memory l) = _attrAccountsWithOracleChain();
        vm.prank(KEEPER);
        attrStart();
        cdp.liquidate(pid, ALICE);
        attrStop("S7d_oracleRealChainlinkAdapter_steady", a, l);

        assertLt(cdp.positionDebt(pid), debtBefore, "S7d attr: debt repaid");
    }

    // =================================================================
    // controls + probes
    // =================================================================

    /// Instrument floor: an empty external function on a bare contract.
    /// Whatever this reports is pure call-frame overhead that every other
    /// number in the table also carries.
    // =================================================================
    // S9 — PROPOSAL G4: arming the delay timer, and paying the armer
    //
    // S9 prices the FIRST of the delay path's two keeper transactions. Today
    // that first call is a full `liquidate` that early-exits after writing the
    // timer, so `S9_armViaLiquidate_single` is the CONTROL: the same position,
    // the same arm, through the door that exists today.
    //
    // Batch scenarios come in pairs: `...NoMemo...` calls
    // `LiquidationEngine.armTimers` directly (every position resolves its
    // prices live), the plain name routes through `Cdp.armTimers`, which opens
    // ONE D4-narrow memo epoch for the whole batch. The pair IS the answer to
    // "does the memo pay", on the stub oracle and on the real Chainlink
    // adapter both.
    //
    // Same priming rules as every other headline scenario: `_wireEngine()`,
    // `_prime()`, then the scenario's own bids and positions, and exactly ONE
    // accrual warp.
    // =================================================================

    /// @dev The S1 shape STOPPED BEFORE THE ARM: LTV 81.08%, inside
    ///      (80%, 83.2%], so the position is armable and nothing has armed it.
    function _setupS9inBand() internal returns (uint256 pid) {
        _wireEngine();
        _prime();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        _setWethPrice(1850e18);
        _skipAccrual();
    }

    function _setupS9batch(uint256 n) internal returns (uint256[] memory pids, address[] memory owners) {
        _wireEngine();
        _prime();
        _seedBids(BIDDER, _u(1), _u(200_000e18));
        pids = new uint256[](n);
        owners = new address[](n);
        for (uint256 i; i < n; ++i) {
            address o = address(uint160(0xA000 + i));
            owners[i] = o;
            vm.prank(OWNER);
            wethToken.mint(o, 100e18);
            vm.prank(o);
            wethToken.approve(address(cdp), type(uint256).max);
            pids[i] = _openBorrow(o, 10e18, 15_000e18);
        }
        _setWethPrice(1850e18);
        _skipAccrual();
    }

    /// @dev CONTROL: today's arm. A full `liquidate` that runs the accrual, the
    ///      unconditional venue-recall probe and the collateral assess, writes
    ///      the timer and early-exits before the fee transfer.
    function test_S9_armViaLiquidate_single() public {
        uint256 pid = _setupS9inBand();
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S9_armViaLiquidate_single");
        assertTrue(engine.isTimerActive(pid, ALICE), "S9 control: timer armed");
    }

    function test_S9_armTimer_single() public {
        uint256 pid = _setupS9inBand();
        vm.prank(KEEPER);
        engine.armTimer(pid, ALICE);
        _snap("S9_armTimer_single");
        assertTrue(engine.isTimerActive(pid, ALICE), "S9: timer armed");
    }

    function test_S9_armTimers_N5() public {
        _runArmBatch(5, true, "S9_armTimers_N5");
    }

    function test_S9_armTimers_N20() public {
        _runArmBatch(20, true, "S9_armTimers_N20");
    }

    function test_S9_armTimersNoMemo_N5() public {
        _runArmBatch(5, false, "S9_armTimersNoMemo_N5");
    }

    function test_S9_armTimersNoMemo_N20() public {
        _runArmBatch(20, false, "S9_armTimersNoMemo_N20");
    }

    function _runArmBatch(uint256 n, bool throughCdp, string memory name) internal {
        (uint256[] memory pids, address[] memory owners) = _setupS9batch(n);
        vm.prank(KEEPER);
        if (throughCdp) {
            cdp.armTimers(pids, owners);
        } else {
            engine.armTimers(pids, owners);
        }
        _snap(name);
        for (uint256 i; i < n; ++i) {
            assertTrue(engine.isTimerActive(pids[i], owners[i]), "S9 batch: every timer armed");
        }
    }

    /// @dev The same pair on the REAL Chainlink adapter, where an oracle round
    ///      actually costs something and the memo has something to save.
    function test_S9_armTimers_N20_realOracle() public {
        _runArmBatchRealOracle(20, true, "S9_armTimers_N20_realOracle");
    }

    function test_S9_armTimersNoMemo_N20_realOracle() public {
        _runArmBatchRealOracle(20, false, "S9_armTimersNoMemo_N20_realOracle");
    }

    function _runArmBatchRealOracle(uint256 n, bool throughCdp, string memory name) internal {
        _buildRealChainlinkOracle();
        _pointCdpAtOracle(address(realOracle));
        (uint256[] memory pids, address[] memory owners) = _setupS9batch(n);
        vm.prank(KEEPER);
        if (throughCdp) {
            cdp.armTimers(pids, owners);
        } else {
            engine.armTimers(pids, owners);
        }
        _snap(name);
        for (uint256 i; i < n; ++i) {
            assertTrue(engine.isTimerActive(pids[i], owners[i]), "S9 real-oracle batch: every timer armed");
        }
    }

    /// @dev The pair that actually PRICES the split.
    ///
    ///      `S9_expiry_withArmerSplit` below cannot: `--isolate` runs at
    ///      basefee 0, the gas stipend is therefore 0, and on the DelayExpired
    ///      path `callerRate = (L - refLtv)/L` with `L <= refLtv` by the
    ///      classification itself — so the caller fee is EXACTLY ZERO and there
    ///      is nothing to divide. BrokeWindow is the firing path that both
    ///      carries an armer AND charges a caller fee, so it is where the
    ///      second `pullFee` leg can be measured at all.
    ///
    ///      Arm in-band at 1850e18, then breach to 1780e18 (LTV 84.27% > 83.2%)
    ///      and close. Exactly ONE accrual warp, taken BEFORE the arm so the
    ///      2xdelay stale-timer amnesty cannot clear the timer under us.
    function _setupS9brokeWindow(uint256 shareBps) internal returns (uint256 pid) {
        _wireEngine();
        if (shareBps != 0) {
            bytes32 fid = bytes32("le.armer_fee_share");
            vm.prank(OWNER);
            engine.requestConfigChange(fid, abi.encode(shareBps));
            skip(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
            engine.executeConfigChange(fid);
        }
        _prime();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        pid = _openBorrow(ALICE, 10e18, 15_000e18);
        _skipAccrual();
        _setWethPrice(1850e18);
        vm.prank(ARMER_KEEPER);
        engine.armTimer(pid, ALICE);
        _setWethPrice(1780e18);
    }

    function test_S9_brokeWindow_noSplit() public {
        uint256 pid = _setupS9brokeWindow(0);
        uint256 debtBefore = cdp.positionDebt(pid);
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S9_brokeWindow_noSplit");
        assertLt(cdp.positionDebt(pid), debtBefore, "S9 BW: debt repaid");
        assertFalse(engine.isTimerActive(pid, ALICE), "S9 BW: timer cleared");
    }

    function test_S9_brokeWindow_withArmerSplit() public {
        uint256 pid = _setupS9brokeWindow(5000);
        uint256 debtBefore = cdp.positionDebt(pid);
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S9_brokeWindow_withArmerSplit");
        assertLt(cdp.positionDebt(pid), debtBefore, "S9 BW split: debt repaid");
        assertFalse(engine.isTimerActive(pid, ALICE), "S9 BW split: timer cleared");
    }

    /// @dev S1's timer-expiry close, but ARMED BY A DIFFERENT KEEPER and with
    ///      `le.armer_fee_share` at 50%, so Step 9 runs the second `pullFee`
    ///      leg. Compare against `S1_timerExpiry_steady`: the delta IS the cost
    ///      of paying the armer.
    ///
    ///      The share is set BEFORE the position exists: its timelock leg warps
    ///      14 days, which would otherwise both distort accrual and blow past
    ///      the 2xdelay stale-timer amnesty.
    function test_S9_expiry_withArmerSplit() public {
        _wireEngine();
        bytes32 fid = bytes32("le.armer_fee_share");
        vm.prank(OWNER);
        engine.requestConfigChange(fid, abi.encode(uint256(5000)));
        skip(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        engine.executeConfigChange(fid);

        _prime();
        _seedBids(BIDDER, _u(1), _u(10_000e18));
        uint256 pid = _openBorrow(ALICE, 10e18, 15_000e18);
        _setWethPrice(1850e18);
        vm.prank(ARMER_KEEPER);
        engine.armTimer(pid, ALICE);
        assertTrue(engine.isTimerActive(pid, ALICE), "S9 split: timer armed");
        skip(8 hours + 1);

        uint256 debtBefore = cdp.positionDebt(pid);
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        _snap("S9_expiry_withArmerSplit");

        assertLt(cdp.positionDebt(pid), debtBefore, "S9 split: debt repaid");
        assertFalse(engine.isTimerActive(pid, ALICE), "S9 split: timer cleared");
    }

    function test_C0_noopCall() public {
        GasAuditControls target = controls;

        vm.prank(KEEPER);
        target.noop();
        _snap("C0_noopCall");
    }

    /// One warm SLOAD behind an external view call on the real CDP — the
    /// cheapest non-trivial thing Membrane can be asked to do.
    function test_C1_ownerView() public {
        cdp.owner(); // warm the slot in non-isolated mode

        vm.prank(KEEPER);
        cdp.owner();
        _snap("C1_ownerView");
    }

    /// @notice Re-checkable evidence for the `--isolate` basefee claim in the
    ///         contract header. `vm.fee(5 gwei)` is set in `setUp`; under
    ///         `--isolate` the value observed INSIDE a top-level call is 0.
    function test_probe_basefee() public {
        console2.log("PROBE basefee testBody =", block.basefee);
        vm.prank(KEEPER);
        uint256 inner = controls.probeBasefee();
        console2.log("PROBE basefee innerCall =", inner);
    }

    // =================================================================
    // helpers
    // =================================================================

    function _attrAccounts() internal view returns (address[] memory a, string[] memory l) {
        a = new address[](12);
        l = new string[](12);
        a[0] = address(cdp);
        l[0] = "cdp";
        a[1] = address(engine);
        l[1] = "engine";
        a[2] = address(queue);
        l[2] = "liqQueue";
        a[3] = address(escrowC);
        l[3] = "escrow";
        a[4] = address(cdp.oracle());
        l[4] = "oracle";
        a[5] = address(cdt);
        l[5] = "cdt";
        a[6] = address(wethToken);
        l[6] = "weth";
        a[7] = address(debt);
        l[7] = "debt";
        a[8] = address(collateral);
        l[8] = "collateral";
        a[9] = address(discounts);
        l[9] = "systemDiscounts";
        a[10] = address(transmuter);
        l[10] = "transmuter";
        a[11] = address(disco);
        l[11] = "disco";
    }

    function _attrAccountsWithRegistry() internal view returns (address[] memory a, string[] memory l) {
        (address[] memory b, string[] memory m) = _attrAccounts();
        address[] memory extraA = new address[](2);
        string[] memory extraL = new string[](2);
        extraA[0] = address(lqRegistry);
        extraL[0] = "lqRegistry";
        extraA[1] = address(lqPot);
        extraL[1] = "tranchePotAdapter";
        (a, l) = _concat(b, m, extraA, extraL);
    }

    /// @dev Labels every hop of whichever oracle chain the S7 scenario built, so
    ///      the attribution JSON separates "the CDP asked for a price" from
    ///      "the feed/adapter answered it".
    function _attrAccountsWithOracleChain() internal view returns (address[] memory a, string[] memory l) {
        (address[] memory b, string[] memory m) = _attrAccounts();
        address[] memory extraA = new address[](4);
        string[] memory extraL = new string[](4);
        extraA[0] = address(shapeAdapter) != address(0) ? shapeAdapter.SHAPE() : address(realChainlink);
        extraL[0] = "oracleAdapter";
        extraA[1] = address(shapeFeed) != address(0) ? address(shapeFeed) : address(realWethAgg);
        extraL[1] = "feed";
        extraA[2] = address(shapePtOracle);
        extraL[2] = "ptOracle";
        extraA[3] = address(realCdtAgg);
        extraL[3] = "cdtFeed";
        (a, l) = _concat(b, m, extraA, extraL);
    }

    function _concat(address[] memory b, string[] memory m, address[] memory extraA, string[] memory extraL)
        private
        pure
        returns (address[] memory a, string[] memory l)
    {
        a = new address[](b.length + extraA.length);
        l = new string[](m.length + extraL.length);
        for (uint256 i; i < b.length; ++i) {
            a[i] = b[i];
            l[i] = m[i];
        }
        for (uint256 i; i < extraA.length; ++i) {
            a[b.length + i] = extraA[i];
            l[m.length + i] = extraL[i];
        }
    }

    function _u(uint256 x0) internal pure returns (uint256[] memory x) {
        x = new uint256[](1);
        x[0] = x0;
    }

    function _u3(uint256 x0, uint256 x1, uint256 x2) internal pure returns (uint256[] memory x) {
        x = new uint256[](3);
        x[0] = x0;
        x[1] = x1;
        x[2] = x2;
    }
}
