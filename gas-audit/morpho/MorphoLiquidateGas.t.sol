// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.19;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {Morpho} from "morpho-blue/Morpho.sol";
import {MarketParams, Id} from "morpho-blue/interfaces/IMorpho.sol";
import {MarketParamsLib} from "morpho-blue/libraries/MarketParamsLib.sol";
import {MathLib, WAD} from "morpho-blue/libraries/MathLib.sol";
import {UtilsLib} from "morpho-blue/libraries/UtilsLib.sol";
import {
    ORACLE_PRICE_SCALE,
    LIQUIDATION_CURSOR,
    MAX_LIQUIDATION_INCENTIVE_FACTOR
} from "morpho-blue/libraries/ConstantsLib.sol";

import {ERC20Mock} from "morpho-blue/mocks/ERC20Mock.sol";
import {OracleMock} from "morpho-blue/mocks/OracleMock.sol";
import {IrmMock} from "morpho-blue/mocks/IrmMock.sol";

import {AdaptiveCurveIrm} from "morpho-blue-irm/adaptive-curve-irm/AdaptiveCurveIrm.sol";

import {MorphoBatchLiquidator} from "./MorphoBatchLiquidator.sol";
import {MorphoCallbackLiquidator, StubSwap} from "./MorphoCallbackLiquidator.sol";
import {ChainlinkShapedOracle, TwapShapedOracle, AggregatorV3Mock, PtOracleMock} from "./OracleShapes.sol";

import {GasAttribution} from "../lib/GasAttribution.sol";

/// @notice Empty external target used by the `C0_noopCall` control.
contract NoopTarget {
    function noop() external {}
}

/// @title MorphoLiquidateGas
/// @notice Gas-measurement harness for Morpho Blue v1.0.0's `liquidate`
/// (lib/morpho-blue, pragma 0.8.19, built with via-ir + optimizer_runs =
/// 999999 — see [profile.morpho] in foundry.toml).
///
/// MEASUREMENT WINDOW — what is and is not counted
/// -----------------------------------------------
/// Every scenario measures with `vm.snapshotGasLastCall(group, name)` placed
/// immediately after the measured external call. Forge records the gas of the
/// LAST external call from the CALLEE's perspective, so the recorded number
/// is the gas burned INSIDE the called frame.
///
/// INSIDE the window:
///   * the whole `Morpho.liquidate` frame — `_accrueInterest` (including the
///     external `IIrm.borrowRate` call and its storage writes), the oracle
///     `price()` external call, the health check, the liquidation math, every
///     `position`/`market` SLOAD and SSTORE, the `Liquidate` event, the
///     collateral `safeTransfer`, the optional `onMorphoLiquidate` callback,
///     and the loan-token `safeTransferFrom` pull-back;
///   * for M6/M7, the outer liquidator-contract frame instead: its loop /
///     callback plumbing PLUS every nested `liquidate` frame it triggers.
///
/// OUTSIDE the window:
///   * the 21,000-gas intrinsic transaction cost and calldata cost;
///   * ABI encoding of the arguments and the CALL opcode's own gas;
///   * every `MarketParams` SLOAD done by the TEST to build the argument —
///     each scenario copies `marketParams` into a local `MarketParams memory`
///     BEFORE the measured call precisely so those 5 SLOADs cannot leak in;
///   * all setup: market creation, supply, borrow, price moves, `skip`.
///
/// CONTROLS. `C0_noopCall` (an empty external function on a bare contract)
/// and `C1_ownerView` (a single warm SLOAD behind `Morpho.owner()`) bound the
/// floor of what the instrument itself reports, so the liquidation numbers can
/// be read net of harness overhead.
///
/// INTEREST ACCRUAL. Every scenario performs exactly ONE `skip(1 days)` after
/// the price move and before the measured call, so `block.timestamp >
/// market.lastUpdate` and `_accrueInterest` (Morpho.sol:484-485) does NOT take
/// its `elapsed == 0` early return: the IRM call, the totalBorrow/totalSupply
/// writes and the `lastUpdate` write are all inside the window. Exactly one
/// warp per test is deliberate — under via-ir, repeated `block.timestamp` reads
/// inside one function get common-subexpression-folded, so a second
/// `skip`/`warp` can silently resolve to the same target timestamp.
///
/// MOCKS AND FEES.
///   * `ERC20Mock`, `OracleMock` and `IrmMock` are Morpho's OWN mocks, shipped
///     in lib/morpho-blue/src/mocks and used by Morpho's own test-suite —
///     they are not bespoke to this harness. `ERC20Mock` is a plain
///     nonzero-to-nonzero-balance ERC20 (no fee-on-transfer, no hooks), so the
///     transfer legs inside `liquidate` are warm-ish 18-decimal ERC20
///     transfers, the cheapest realistic shape.
///   * `IrmMock` is a trivial utilization-linear IRM (one pure computation,
///     zero storage). `M1_partial_adaptiveIrm` re-runs M1 against the REAL
///     mainnet `AdaptiveCurveIrm` instead, which adds an exp-approximation and
///     one `rateAtTarget[id]` SSTORE inside the window.
///   * The market fee is 0 (Morpho's default; `setFee` is never called), so
///     `_accrueInterest` skips the `feeRecipient` supply-share minting branch
///     entirely. This matches mainnet: the large majority of Morpho Blue
///     markets run with fee == 0, so fee-share minting is NOT part of the
///     typical liquidation cost.
///
/// Run with:
///   FOUNDRY_PROFILE=morpho forge test --match-path 'gas-audit/morpho/*' -vv
///   FOUNDRY_PROFILE=morpho forge test --match-path 'gas-audit/morpho/*' -vv --isolate
///
/// SCENARIO MAP (Morpho name -> what it is / Membrane analogue)
///   M1_partial_cold        partial liquidation, ~25% of debt repaid, all slots
///                          cold. Control-analogue of Membrane S2 (band-breach
///                          partial liquidation).
///   M1_partial_prewarm     M1 with every slot `liquidate` touches pre-read.
///                          Analogue of Membrane's warm-path partial.
///   M1_partial_adaptiveIrm M1 priced through the real mainnet AdaptiveCurveIrm.
///   M5_fullClose_noBadDebt full close by repaidShares, collateral still covers
///                          the debt -> no bad debt. Analogue of Membrane S5
///                          (small-position full close).
///   M5b_fullClose_badDebt  full seize of all collateral while debt remains ->
///                          Morpho's bad-debt socialization branch runs.
///   M6_batch_N1/N5/N20     N liquidations inside ONE external call, to read the
///                          marginal cost of the Nth. Analogue of Membrane S6.
///   M7_callbackLiquidator  liquidator holding no loan tokens, repaying out of
///                          the seized collateral via `onMorphoLiquidate`.
///   M7b_oracleChainlinkShape  M1 priced through a Chainlink-shaped oracle.
///   M7c_oracleTwapShape       M1 priced through a heavier TWAP-shaped oracle.
///   C0_noopCall            empty external function: instrument floor.
///   C1_ownerView           `Morpho.owner()`: one warm SLOAD behind a call.
contract MorphoLiquidateGasTest is Test, GasAttribution {
    using MathLib for uint256;
    using MarketParamsLib for MarketParams;

    uint256 internal constant LLTV = 0.8e18;
    uint256 internal constant COLLATERAL_AMOUNT = 100e18;
    // Just under the LLTV-implied max borrow at the initial 1:1 price
    // (100e18 collateral * 0.8 LLTV = 80e18); 79.9e18 also divides evenly by
    // the market's liquidation-incentive factor (1/0.94, see
    // _liquidationIncentiveFactor) so the worked examples in this file's
    // final report land on round numbers.
    uint256 internal constant BORROW_AMOUNT = 79.9e18;
    uint256 internal constant SUPPLY_AMOUNT = 10_000e18;

    /// @dev Fraction of the borrower's debt each partial scenario repays.
    uint256 internal constant PARTIAL_REPAY_BPS = 2_500;

    /// @dev `keccak256("Liquidate(bytes32,address,address,uint256,uint256,uint256,uint256,uint256)")`
    /// — `Id` is a user-defined value type over `bytes32`, which ABI-encodes as
    /// its underlying type. See lib/morpho-blue/src/libraries/EventsLib.sol:112.
    bytes32 internal constant LIQUIDATE_TOPIC0 =
        keccak256("Liquidate(bytes32,address,address,uint256,uint256,uint256,uint256,uint256)");

    /// @dev AdaptiveCurveIrm's `rateAtTarget` mapping lives in storage slot 0
    /// (`MORPHO` is immutable, so the contract has no other storage).
    uint256 internal constant ADAPTIVE_IRM_RATE_AT_TARGET_SLOT = 0;

    /// @dev ConstantsLib.INITIAL_RATE_AT_TARGET = 4%/year, per second, WAD.
    uint256 internal constant INITIAL_RATE_AT_TARGET = uint256(0.04e18) / uint256(365 days);

    Morpho internal morpho;
    ERC20Mock internal loanToken;
    ERC20Mock internal collateralToken;
    OracleMock internal oracle;
    IrmMock internal irm;
    NoopTarget internal noopTarget;

    MarketParams internal marketParams;
    Id internal id;

    address internal constant OWNER = address(0xDEAD);
    address internal SUPPLIER;
    address internal LIQUIDATOR;

    function setUp() public {
        SUPPLIER = makeAddr("supplier");
        LIQUIDATOR = makeAddr("liquidator");

        morpho = new Morpho(OWNER);
        loanToken = new ERC20Mock();
        collateralToken = new ERC20Mock();
        oracle = new OracleMock();
        irm = new IrmMock();
        noopTarget = new NoopTarget();

        oracle.setPrice(ORACLE_PRICE_SCALE); // 1e36 == 1:1 (both tokens 18 decimals)

        vm.startPrank(OWNER);
        morpho.enableIrm(address(irm));
        morpho.enableLltv(LLTV);
        vm.stopPrank();

        marketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(irm),
            lltv: LLTV
        });
        morpho.createMarket(marketParams);
        id = marketParams.id();

        _supply(marketParams, SUPPLY_AMOUNT);

        loanToken.setBalance(LIQUIDATOR, type(uint128).max);
        vm.prank(LIQUIDATOR);
        loanToken.approve(address(morpho), type(uint256).max);

        // Steady-state liquidator: a pre-existing nonzero collateral-token
        // balance, as a liquidator who has liquidated before would already
        // hold. Without this, every scenario's collateral `safeTransfer` pays
        // a one-off zero -> nonzero SSTORE (~20k gas) on LIQUIDATOR's balance
        // slot that a real repeat-liquidator never pays — the Morpho
        // analogue of Membrane's `_prime()` steady-state convention. Batch
        // and callback liquidators get the same treatment where they are
        // constructed (`_setupBatch`, `_setupM7`).
        collateralToken.setBalance(LIQUIDATOR, 1e18);
    }

    /* ----------------------------- helpers ----------------------------- */

    /// @dev Mirrors Morpho.sol's liquidate() incentive-factor formula exactly
    /// (Morpho.sol:366-369): min(MAX_LIQUIDATION_INCENTIVE_FACTOR,
    /// 1 / (1 - LIQUIDATION_CURSOR * (1 - lltv))).
    function _liquidationIncentiveFactor(uint256 lltv) internal pure returns (uint256) {
        return UtilsLib.min(MAX_LIQUIDATION_INCENTIVE_FACTOR, WAD.wDivDown(WAD - LIQUIDATION_CURSOR.wMulDown(WAD - lltv)));
    }

    /// @dev Inverts Morpho.sol's forward seizedAssets -> repaidShares formula
    /// (Morpho.sol:371-376) to find the `seizedAssets` input that repays
    /// approximately `targetRepaidAssets` of debt, so callers can request a
    /// partial liquidation of a given size without the call reverting.
    /// Rounds up at each step (mulDivUp) so the actual repay is >= target
    /// rather than under-shooting it.
    function _seizedAssetsForRepay(uint256 targetRepaidAssets, uint256 price, uint256 lltv)
        internal
        pure
        returns (uint256)
    {
        uint256 incentiveFactor = _liquidationIncentiveFactor(lltv);
        uint256 seizedAssetsQuoted = targetRepaidAssets.mulDivUp(incentiveFactor, WAD);
        return seizedAssetsQuoted.mulDivUp(ORACLE_PRICE_SCALE, price);
    }

    function _supply(MarketParams memory mp, uint256 assets) internal {
        loanToken.setBalance(SUPPLIER, loanToken.balanceOf(SUPPLIER) + assets);
        vm.startPrank(SUPPLIER);
        loanToken.approve(address(morpho), type(uint256).max);
        morpho.supply(mp, assets, 0, SUPPLIER, "");
        vm.stopPrank();
    }

    function _newBorrower(string memory label, MarketParams memory mp) internal returns (address borrower) {
        borrower = makeAddr(label);
        collateralToken.setBalance(borrower, COLLATERAL_AMOUNT);
        vm.startPrank(borrower);
        collateralToken.approve(address(morpho), type(uint256).max);
        morpho.supplyCollateral(mp, COLLATERAL_AMOUNT, borrower, "");
        morpho.borrow(mp, BORROW_AMOUNT, 0, borrower, borrower);
        vm.stopPrank();
    }

    function _dropPrice(uint256 bps) internal {
        oracle.setPrice(ORACLE_PRICE_SCALE * (10_000 - bps) / 10_000);
    }

    function _borrowShares(Id marketId, address borrower) internal view returns (uint128 shares) {
        (, shares,) = morpho.position(marketId, borrower);
    }

    function _collateral(Id marketId, address borrower) internal view returns (uint128 collateral) {
        (,, collateral) = morpho.position(marketId, borrower);
    }

    /// @dev Creates a second market on the same token pair with a different
    /// oracle (S7b/S7c shapes) and seeds it with supply.
    function _createMarketWithOracle(address oracleAddr) internal returns (MarketParams memory mp, Id mpId) {
        mp = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: oracleAddr,
            irm: address(irm),
            lltv: LLTV
        });
        morpho.createMarket(mp);
        mpId = mp.id();
        _supply(mp, SUPPLY_AMOUNT);
    }

    /// @dev Pulls the `badDebtAssets` / `badDebtShares` fields out of the
    /// `Liquidate` event recorded by `vm.recordLogs()`. Reverts the test if no
    /// `Liquidate` event was emitted at all, so a silently-skipped liquidation
    /// cannot pass as "no bad debt".
    function _liquidateEventBadDebt(Vm.Log[] memory logs)
        internal
        view
        returns (uint256 badDebtAssets, uint256 badDebtShares)
    {
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(morpho)) continue;
            if (logs[i].topics.length == 0 || logs[i].topics[0] != LIQUIDATE_TOPIC0) continue;
            (,,, badDebtAssets, badDebtShares) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256));
            found = true;
        }
        require(found, "no Liquidate event emitted");
    }

    /* ------------------------- attribution helpers ----------------------- */

    /// @dev Base account set for `attrStart()`/`attrStop()`: the five core
    /// Morpho components every scenario touches. `oracleAddr`/`irmAddr` are
    /// parameters (not the shared `oracle`/`irm` state vars directly) because
    /// several scenarios liquidate through a market wired to a DIFFERENT
    /// oracle or IRM instance (M1_partial_adaptiveIrm, M7c_oracleTwapShape) —
    /// the label must point at whichever contract is actually in the call
    /// path for that scenario.
    function _attrAccountsBase(address oracleAddr, address irmAddr)
        internal
        view
        returns (address[] memory a, string[] memory l)
    {
        a = new address[](5);
        l = new string[](5);
        a[0] = address(morpho);
        l[0] = "morpho";
        a[1] = address(loanToken);
        l[1] = "loanToken";
        a[2] = address(collateralToken);
        l[2] = "collateralToken";
        a[3] = oracleAddr;
        l[3] = "oracle";
        a[4] = irmAddr;
        l[4] = "irm";
    }

    function _attrAccountsWithOne(address oracleAddr, address irmAddr, address extra, string memory extraLabel)
        internal
        view
        returns (address[] memory a, string[] memory l)
    {
        (address[] memory b, string[] memory m) = _attrAccountsBase(oracleAddr, irmAddr);
        a = new address[](b.length + 1);
        l = new string[](m.length + 1);
        for (uint256 i; i < b.length; ++i) {
            a[i] = b[i];
            l[i] = m[i];
        }
        a[b.length] = extra;
        l[m.length] = extraLabel;
    }

    function _attrAccountsWithTwo(
        address oracleAddr,
        address irmAddr,
        address extra1,
        string memory label1,
        address extra2,
        string memory label2
    ) internal view returns (address[] memory a, string[] memory l) {
        (address[] memory b, string[] memory m) = _attrAccountsBase(oracleAddr, irmAddr);
        a = new address[](b.length + 2);
        l = new string[](m.length + 2);
        for (uint256 i; i < b.length; ++i) {
            a[i] = b[i];
            l[i] = m[i];
        }
        a[b.length] = extra1;
        l[m.length] = label1;
        a[b.length + 1] = extra2;
        l[m.length + 1] = label2;
    }

    /* --------------------------- measurement ------------------------------ */

    /// @dev Snapshot the call that just returned, plus its refund. Twin of
    /// `MembraneLiquidateGas.t.sol`'s `_snap`: `gasRefunded` is sampled AFTER
    /// `snapshotGasLastCall` because both read the same last-call register and
    /// cheatcode frames do not overwrite it. An SSTORE x->0 accrues a 4,800
    /// refund and EIP-3529 caps the total at gasUsed/5, so the headline number
    /// is NOT what the liquidator is billed — `<name>__refund` makes that
    /// explicit alongside it.
    function _snap(string memory name) internal {
        vm.snapshotGasLastCall("morpho", name);
        Vm.Gas memory g = vm.lastCallGas();
        int64 refund = g.gasRefunded;
        vm.snapshotValue("morpho", string.concat(name, "__refund"), refund > 0 ? uint256(uint64(refund)) : 0);
    }

    /* ------------------------------ M1 ---------------------------------- */

    /// Partial liquidation repaying ~25% of the borrower's debt, every slot
    /// cold. Membrane analogue: S2 (band-breach partial liquidation).
    /// @dev Shared setup for M1_partial_cold and its `test_attr_*` twin, so
    /// both measure the identical pre-call state. `label` lets each caller use
    /// a distinct borrower address — safe either way, since Foundry gives
    /// every test function a fresh EVM state via `setUp()`, but distinct
    /// labels keep traces easy to tell apart.
    function _setupM1PartialCold(string memory label)
        internal
        returns (MarketParams memory mp, address borrower, uint256 seized, uint128 sharesBefore)
    {
        mp = marketParams;
        borrower = _newBorrower(label, mp);
        _dropPrice(1_000); // 10% drop -> undercollateralized
        skip(1 days); // force _accrueInterest to actually run inside the window

        seized = _seizedAssetsForRepay(BORROW_AMOUNT * PARTIAL_REPAY_BPS / 10_000, oracle.price(), LLTV);
        sharesBefore = _borrowShares(id, borrower);
    }

    function test_M1_partial_cold() public {
        (MarketParams memory mp, address borrower, uint256 seized, uint128 sharesBefore) =
            _setupM1PartialCold("borrower_m1");

        vm.prank(LIQUIDATOR);
        morpho.liquidate(mp, borrower, seized, 0, "");
        _snap("M1_partial_cold");

        _assertPartialLiquidated(id, borrower, sharesBefore, "M1");
    }

    /// @notice Twin of `test_M1_partial_cold` — same setup, but the measured
    /// call is bracketed by `attrStart()`/`attrStop()` instead of
    /// `vm.snapshotGasLastCall`, decomposing it into cold/warm SLOADs, SSTORE
    /// classes, calls-in and logs per labelled account
    /// (`gas-audit/results/attr-morpho-M1_partial_cold.json`).
    function test_attr_M1_partial_cold() public {
        (MarketParams memory mp, address borrower, uint256 seized, uint128 sharesBefore) =
            _setupM1PartialCold("borrower_m1_attr");

        (address[] memory a, string[] memory l) = _attrAccountsBase(address(oracle), address(irm));
        vm.prank(LIQUIDATOR);
        attrStart();
        morpho.liquidate(mp, borrower, seized, 0, "");
        attrStop("morpho-M1_partial_cold", a, l);

        _assertPartialLiquidated(id, borrower, sharesBefore, "M1_attr");
    }

    /// Same as M1_partial_cold, but every slot `liquidate` touches is
    /// pre-warmed by a read just before the measured call, so in non-isolated
    /// mode the snapshot excludes the cold-SLOAD tax. (`--isolate` re-colds
    /// everything regardless, so the two converge there.)
    function test_M1_partial_prewarm() public {
        MarketParams memory mp = marketParams;
        address borrower = _newBorrower("borrower_m1_warm", mp);
        _dropPrice(1_000);
        skip(1 days);

        uint256 seized = _seizedAssetsForRepay(BORROW_AMOUNT * PARTIAL_REPAY_BPS / 10_000, oracle.price(), LLTV);

        morpho.position(id, borrower);
        morpho.market(id);
        morpho.idToMarketParams(id);
        loanToken.balanceOf(address(morpho));
        loanToken.balanceOf(LIQUIDATOR);
        collateralToken.balanceOf(address(morpho));
        collateralToken.balanceOf(LIQUIDATOR);
        oracle.price();

        uint128 sharesBefore = _borrowShares(id, borrower);

        vm.prank(LIQUIDATOR);
        morpho.liquidate(mp, borrower, seized, 0, "");
        _snap("M1_partial_prewarm");

        _assertPartialLiquidated(id, borrower, sharesBefore, "M1_prewarm");
    }

    /// M1 against the REAL mainnet interest-rate model (morpho-blue-irm's
    /// `AdaptiveCurveIrm`, pinned as a submodule) instead of Morpho's trivial
    /// `IrmMock`. This is the accrual shape a mainnet liquidation actually
    /// pays: an exp-approximated curve plus one `rateAtTarget[id]` SSTORE
    /// inside the window.
    /// @dev `rateAtTarget[id]` must already be NONZERO when the measured call
    /// runs, so the accrual's SSTORE is the mainnet steady-state
    /// nonzero -> nonzero write and not a one-off zero -> nonzero first-touch.
    /// Morpho's own `createMarket` gives us that for free — it calls
    /// `IIrm.borrowRate` once at creation precisely to initialize stateful IRMs
    /// — and the `vm.store` below pins the slot to the IRM's
    /// INITIAL_RATE_AT_TARGET so the starting point is explicit and independent
    /// of that initialization detail. (The IRM exposes no setter, and warming it
    /// with a real accrual would need a second warp, which via-ir's
    /// timestamp folding makes unsafe.)
    /// @dev Shared setup for M1_partial_adaptiveIrm and its `test_attr_*`
    /// twin. `rateAtTarget[id]` must already be NONZERO when the measured
    /// call runs, so the accrual's SSTORE is the mainnet steady-state
    /// nonzero -> nonzero write and not a one-off zero -> nonzero first-touch.
    /// Morpho's own `createMarket` gives us that for free — it calls
    /// `IIrm.borrowRate` once at creation precisely to initialize stateful
    /// IRMs — and the `vm.store` below pins the slot to the IRM's
    /// INITIAL_RATE_AT_TARGET so the starting point is explicit and
    /// independent of that initialization detail.
    function _setupM1AdaptiveIrm(string memory label)
        internal
        returns (
            MarketParams memory mp,
            Id mpId,
            address borrower,
            uint256 seized,
            uint128 sharesBefore,
            AdaptiveCurveIrm adaptiveIrm
        )
    {
        adaptiveIrm = new AdaptiveCurveIrm(address(morpho));
        vm.prank(OWNER);
        morpho.enableIrm(address(adaptiveIrm));

        mp = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(adaptiveIrm),
            lltv: LLTV
        });
        morpho.createMarket(mp);
        mpId = mp.id();
        _supply(mp, SUPPLY_AMOUNT);

        bytes32 rateSlot = keccak256(abi.encode(Id.unwrap(mpId), ADAPTIVE_IRM_RATE_AT_TARGET_SLOT));
        vm.store(address(adaptiveIrm), rateSlot, bytes32(INITIAL_RATE_AT_TARGET));

        borrower = _newBorrower(label, mp);
        _dropPrice(1_000);
        skip(1 days);

        seized = _seizedAssetsForRepay(BORROW_AMOUNT * PARTIAL_REPAY_BPS / 10_000, oracle.price(), LLTV);
        sharesBefore = _borrowShares(mpId, borrower);
    }

    function test_M1_partial_adaptiveIrm() public {
        (
            MarketParams memory mp,
            Id mpId,
            address borrower,
            uint256 seized,
            uint128 sharesBefore,
            AdaptiveCurveIrm adaptiveIrm
        ) = _setupM1AdaptiveIrm("borrower_m1_adaptive");

        vm.prank(LIQUIDATOR);
        morpho.liquidate(mp, borrower, seized, 0, "");
        _snap("M1_partial_adaptiveIrm");

        _assertPartialLiquidated(mpId, borrower, sharesBefore, "M1_adaptiveIrm");

        // Read the IRM's `rateAtTarget[id]` through the raw slot rather than its
        // getter: morpho-blue-irm resolves morpho-blue through its OWN nested
        // lib path, so solc compiles a SECOND, type-incompatible `Id` for it and
        // `adaptiveIrm.rateAtTarget(mpId)` will not typecheck from this file.
        bytes32 rateSlot = keccak256(abi.encode(Id.unwrap(mpId), ADAPTIVE_IRM_RATE_AT_TARGET_SLOT));
        uint256 rateAfter = uint256(vm.load(address(adaptiveIrm), rateSlot));
        assertGt(rateAfter, 0, "M1_adaptiveIrm: IRM rateAtTarget must stay nonzero");
        assertTrue(
            rateAfter != INITIAL_RATE_AT_TARGET,
            "M1_adaptiveIrm: IRM rateAtTarget must have been re-written inside the window"
        );
    }

    /// @notice Twin of `test_M1_partial_adaptiveIrm`. The `irm` label points
    /// at `adaptiveIrm` — the contract actually in `mp`'s call path for this
    /// scenario — not the unused `IrmMock` from `setUp`.
    function test_attr_M1_partial_adaptiveIrm() public {
        (
            MarketParams memory mp,
            Id mpId,
            address borrower,
            uint256 seized,
            uint128 sharesBefore,
            AdaptiveCurveIrm adaptiveIrm
        ) = _setupM1AdaptiveIrm("borrower_m1_adaptive_attr");

        (address[] memory a, string[] memory l) = _attrAccountsBase(address(oracle), address(adaptiveIrm));
        vm.prank(LIQUIDATOR);
        attrStart();
        morpho.liquidate(mp, borrower, seized, 0, "");
        attrStop("morpho-M1_partial_adaptiveIrm", a, l);

        _assertPartialLiquidated(mpId, borrower, sharesBefore, "M1_adaptiveIrm_attr");
    }

    /// @dev Proves the measured call really performed the intended ~25%
    /// partial: shares fell to ~75% of the pre-liquidation balance, the
    /// position is still open (shares > 0) and still collateralized
    /// (collateral > 0).
    function _assertPartialLiquidated(Id marketId, address borrower, uint128 sharesBefore, string memory tag)
        internal
        view
    {
        uint128 sharesAfter = _borrowShares(marketId, borrower);
        assertGt(sharesAfter, 0, string.concat(tag, ": position should remain open (partial, not full close)"));
        assertGt(_collateral(marketId, borrower), 0, string.concat(tag, ": collateral should remain"));
        assertApproxEqRel(
            uint256(sharesAfter),
            uint256(sharesBefore) * (10_000 - PARTIAL_REPAY_BPS) / 10_000,
            0.02e18,
            string.concat(tag, ": ~25% of borrowShares should have been repaid")
        );
    }

    /* ------------------------------ M5 ---------------------------------- */

    /// Full close via repaidShares = 100% of the position's borrowShares, at a
    /// price drop small enough (10%) that the collateral seized to cover the
    /// whole debt (~94.44e18 of the 100e18 posted) leaves dust collateral
    /// behind — i.e. the position closes with NO bad debt. Membrane analogue:
    /// S5 (small-position full close).
    function test_M5_fullClose_noBadDebt() public {
        MarketParams memory mp = marketParams;
        address borrower = _newBorrower("borrower_m5", mp);
        _dropPrice(1_000); // 10% drop
        skip(1 days);

        uint128 sharesBefore = _borrowShares(id, borrower);
        uint128 collateralBefore = _collateral(id, borrower);

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        morpho.liquidate(mp, borrower, 0, sharesBefore, "");
        _snap("M5_fullClose_noBadDebt");
        (uint256 badDebtAssets, uint256 badDebtShares) = _liquidateEventBadDebt(vm.getRecordedLogs());

        assertEq(_borrowShares(id, borrower), 0, "M5: debt should be fully closed");
        uint128 collateralAfter = _collateral(id, borrower);
        assertGt(collateralAfter, 0, "M5: dust collateral should remain (no bad debt)");
        assertLt(collateralAfter, collateralBefore, "M5: collateral should have been seized");
        assertEq(badDebtAssets, 0, "M5: Liquidate event must report zero badDebtAssets");
        assertEq(badDebtShares, 0, "M5: Liquidate event must report zero badDebtShares");
    }

    /// Full seize of ALL collateral at a price drop steep enough (50%) that the
    /// collateral's value no longer covers the debt: collateral goes to exactly
    /// 0 while borrowShares remain, so Morpho's bad-debt socialization branch
    /// runs (Morpho.sol:392-403), pushing the loss onto totalSupplyAssets.
    /// @dev Shared setup for M5b_fullClose_badDebt and its `test_attr_*`
    /// twin.
    function _setupM5b(string memory label)
        internal
        returns (MarketParams memory mp, address borrower, uint128 collateralBefore, uint128 totalSupplyBefore)
    {
        mp = marketParams;
        borrower = _newBorrower(label, mp);
        _dropPrice(5_000); // 50% drop -> deeply underwater
        skip(1 days);

        collateralBefore = _collateral(id, borrower);
        (totalSupplyBefore,,,,,) = morpho.market(id);
    }

    function test_M5b_fullClose_badDebt() public {
        (MarketParams memory mp, address borrower, uint128 collateralBefore, uint128 totalSupplyBefore) =
            _setupM5b("borrower_m5b");

        vm.recordLogs();
        vm.prank(LIQUIDATOR);
        morpho.liquidate(mp, borrower, collateralBefore, 0, "");
        _snap("M5b_fullClose_badDebt");
        (uint256 badDebtAssets, uint256 badDebtShares) = _liquidateEventBadDebt(vm.getRecordedLogs());

        assertEq(_collateral(id, borrower), 0, "M5b: all collateral should be seized");
        assertEq(_borrowShares(id, borrower), 0, "M5b: remaining debt should be socialized as bad debt");
        (uint128 totalSupplyAfter,,,,,) = morpho.market(id);
        assertLt(totalSupplyAfter, totalSupplyBefore, "M5b: bad debt should reduce totalSupplyAssets");
        assertGt(badDebtAssets, 0, "M5b: Liquidate event must report nonzero badDebtAssets");
        assertGt(badDebtShares, 0, "M5b: Liquidate event must report nonzero badDebtShares");
    }

    /// @notice Twin of `test_M5b_fullClose_badDebt`. `attrStart()` already
    /// calls `vm.recordLogs()` internally, so this twin skips the standalone
    /// `vm.recordLogs()`/`_liquidateEventBadDebt` dance — `attrStop` drains
    /// the recorded logs itself and the bad-debt outcome is asserted directly
    /// off post-call state instead.
    function test_attr_M5b_fullClose_badDebt() public {
        (MarketParams memory mp, address borrower, uint128 collateralBefore,) = _setupM5b("borrower_m5b_attr");

        (address[] memory a, string[] memory l) = _attrAccountsBase(address(oracle), address(irm));
        vm.prank(LIQUIDATOR);
        attrStart();
        morpho.liquidate(mp, borrower, collateralBefore, 0, "");
        attrStop("morpho-M5b_fullClose_badDebt", a, l);

        assertEq(_collateral(id, borrower), 0, "M5b attr: all collateral should be seized");
        assertEq(_borrowShares(id, borrower), 0, "M5b attr: remaining debt should be socialized as bad debt");
    }

    /* ------------------------------ M6 ---------------------------------- */

    function test_M6_batch_N1() public {
        _runBatch(1, "M6_batch_N1");
    }

    function test_M6_batch_N5() public {
        _runBatch(5, "M6_batch_N5");
    }

    function test_M6_batch_N20() public {
        _runBatch(20, "M6_batch_N20");
    }

    /// @dev Shared setup for `_runBatch` and the M6_batch_N5 `test_attr_*`
    /// twin.
    function _setupBatch(uint256 n)
        internal
        returns (
            MarketParams memory mp,
            MorphoBatchLiquidator batch,
            address[] memory borrowers,
            uint256 seized,
            uint128[] memory sharesBefore
        )
    {
        mp = marketParams;

        batch = new MorphoBatchLiquidator(morpho, loanToken);
        loanToken.setBalance(address(batch), SUPPLY_AMOUNT);
        // Steady-state: see the collateralToken.setBalance(LIQUIDATOR, ...)
        // note in setUp() — same reasoning for the batch liquidator.
        collateralToken.setBalance(address(batch), 1e18);

        borrowers = new address[](n);
        for (uint256 i; i < n; ++i) {
            borrowers[i] = _newBorrower(string.concat("batch_borrower_", vm.toString(i)), mp);
        }

        _dropPrice(1_000); // 10% drop, once, hits every borrower in this market
        skip(1 days);

        seized = _seizedAssetsForRepay(BORROW_AMOUNT * PARTIAL_REPAY_BPS / 10_000, oracle.price(), LLTV);

        sharesBefore = new uint128[](n);
        for (uint256 i; i < n; ++i) {
            sharesBefore[i] = _borrowShares(id, borrowers[i]);
        }
    }

    function _assertBatchReduced(address[] memory borrowers, uint128[] memory sharesBefore) internal view {
        for (uint256 i; i < borrowers.length; ++i) {
            assertLt(
                _borrowShares(id, borrowers[i]),
                sharesBefore[i],
                string.concat("M6: borrower ", vm.toString(i), " debt should decrease")
            );
            assertGt(
                _borrowShares(id, borrowers[i]),
                0,
                string.concat("M6: borrower ", vm.toString(i), " should remain open (partial)")
            );
        }
    }

    function _runBatch(uint256 n, string memory snapshotName) internal {
        (
            MarketParams memory mp,
            MorphoBatchLiquidator batch,
            address[] memory borrowers,
            uint256 seized,
            uint128[] memory sharesBefore
        ) = _setupBatch(n);

        batch.liquidateMany(mp, borrowers, seized);
        _snap(snapshotName);

        _assertBatchReduced(borrowers, sharesBefore);
    }

    /// @notice Twin of `test_M6_batch_N5` (`_runBatch(5, ...)`). No
    /// `vm.prank` around the measured call, matching `_runBatch`: the batch
    /// liquidator is pre-funded and called directly by the test contract.
    function test_attr_M6_batch_N5() public {
        (
            MarketParams memory mp,
            MorphoBatchLiquidator batch,
            address[] memory borrowers,
            uint256 seized,
            uint128[] memory sharesBefore
        ) = _setupBatch(5);

        (address[] memory a, string[] memory l) =
            _attrAccountsWithOne(address(oracle), address(irm), address(batch), "batch");
        attrStart();
        batch.liquidateMany(mp, borrowers, seized);
        attrStop("morpho-M6_batch_N5", a, l);

        _assertBatchReduced(borrowers, sharesBefore);
    }

    /* ------------------------------ M7 ---------------------------------- */

    /// Liquidator contract holding NO loan tokens up-front: it repays out of
    /// the seized collateral via a callback + external swap.
    /// @dev Shared setup for M7_callbackLiquidator and its `test_attr_*`
    /// twin. Deliberately no `loanToken.setBalance(address(callbackLiquidator), ...)`:
    /// it must earn its repayment inside the callback.
    function _setupM7(string memory label)
        internal
        returns (
            MarketParams memory mp,
            address borrower,
            uint256 seized,
            uint128 sharesBefore,
            StubSwap swap,
            MorphoCallbackLiquidator callbackLiquidator
        )
    {
        mp = marketParams;

        swap = new StubSwap(collateralToken, loanToken);
        loanToken.setBalance(address(swap), SUPPLY_AMOUNT);
        // Steady-state: see the collateralToken.setBalance(LIQUIDATOR, ...)
        // note in setUp() — a swap venue that has never held the collateral
        // leg is not representative of a live DEX pool/route.
        collateralToken.setBalance(address(swap), 1e18);

        callbackLiquidator = new MorphoCallbackLiquidator(morpho, swap, collateralToken, loanToken);
        // Steady-state: same reasoning — the callback liquidator itself
        // receives the seized collateral leg first, inside `liquidate`,
        // before forwarding it to `swap`.
        collateralToken.setBalance(address(callbackLiquidator), 1e18);

        borrower = _newBorrower(label, mp);
        _dropPrice(1_000);
        skip(1 days);

        seized = _seizedAssetsForRepay(BORROW_AMOUNT * PARTIAL_REPAY_BPS / 10_000, oracle.price(), LLTV);
        sharesBefore = _borrowShares(id, borrower);
    }

    function test_M7_callbackLiquidator() public {
        (
            MarketParams memory mp,
            address borrower,
            uint256 seized,
            uint128 sharesBefore,
            ,
            MorphoCallbackLiquidator callbackLiquidator
        ) = _setupM7("borrower_m7");

        callbackLiquidator.liquidate(mp, borrower, seized);
        _snap("M7_callbackLiquidator");

        _assertPartialLiquidated(id, borrower, sharesBefore, "M7");
        assertEq(
            loanToken.balanceOf(address(callbackLiquidator)), 0, "M7: liquidator should hold no leftover loan tokens"
        );
    }

    /// @notice Twin of `test_M7_callbackLiquidator`. No `vm.prank` around the
    /// measured call, matching the snapshot twin: `callbackLiquidator.liquidate`
    /// is called directly by the test contract.
    function test_attr_M7_callbackLiquidator() public {
        (
            MarketParams memory mp,
            address borrower,
            uint256 seized,
            uint128 sharesBefore,
            StubSwap swap,
            MorphoCallbackLiquidator callbackLiquidator
        ) = _setupM7("borrower_m7_attr");

        (address[] memory a, string[] memory l) = _attrAccountsWithTwo(
            address(oracle), address(irm), address(callbackLiquidator), "callback", address(swap), "stubSwap"
        );
        attrStart();
        callbackLiquidator.liquidate(mp, borrower, seized);
        attrStop("morpho-M7_callbackLiquidator", a, l);

        _assertPartialLiquidated(id, borrower, sharesBefore, "M7_attr");
        assertEq(
            loanToken.balanceOf(address(callbackLiquidator)),
            0,
            "M7 attr: liquidator should hold no leftover loan tokens"
        );
    }

    /* ------------------------- M7b / M7c -------------------------------- */

    /// Repeats M1_partial_cold, but priced through a Chainlink-shaped oracle
    /// (one `latestRoundData()` external call, which itself does one SLOAD of
    /// the feed's stored answer, plus one SLOAD of the adapter's scale factor —
    /// 2 SLOADs total) instead of OracleMock's single SLOAD, to isolate
    /// oracle-read overhead inside `liquidate`.
    function test_M7b_oracleChainlinkShape() public {
        AggregatorV3Mock feed = new AggregatorV3Mock();
        feed.setAnswer(1e8); // 1e8 * scale(1e28) == 1e36 == 1:1
        ChainlinkShapedOracle chainlinkOracle = new ChainlinkShapedOracle(feed, 1e28);

        (MarketParams memory mp, Id mpId) = _createMarketWithOracle(address(chainlinkOracle));
        address borrower = _newBorrower("borrower_m7b", mp);

        feed.setAnswer(0.9e8); // 10% drop, same price level as _dropPrice(1_000)
        skip(1 days);

        uint256 seized =
            _seizedAssetsForRepay(BORROW_AMOUNT * PARTIAL_REPAY_BPS / 10_000, chainlinkOracle.price(), LLTV);
        uint128 sharesBefore = _borrowShares(mpId, borrower);

        vm.prank(LIQUIDATOR);
        morpho.liquidate(mp, borrower, seized, 0, "");
        _snap("M7b_oracleChainlinkShape");

        _assertPartialLiquidated(mpId, borrower, sharesBefore, "M7b");
    }

    /// Repeats M1_partial_cold, but priced through a TWAP-shaped oracle (one
    /// PT-oracle external call doing 4 internal SLOADs, then one
    /// Chainlink-style feed external call doing 1 SLOAD, then a multiply)
    /// instead of a single SLOAD, to isolate a heavier oracle-read shape's
    /// overhead inside `liquidate`.
    /// @dev Shared setup for M7c_oracleTwapShape and its `test_attr_*` twin.
    function _setupM7c(string memory label)
        internal
        returns (
            MarketParams memory mp,
            Id mpId,
            address borrower,
            uint256 seized,
            uint128 sharesBefore,
            AggregatorV3Mock feed,
            PtOracleMock ptOracle,
            TwapShapedOracle twapOracle
        )
    {
        feed = new AggregatorV3Mock();
        feed.setAnswer(1e8);
        ptOracle = new PtOracleMock(1e18); // 1:1 PT-to-asset rate
        address ptMarket = makeAddr("ptMarket");
        twapOracle = new TwapShapedOracle(ptOracle, feed, ptMarket, 900);
        // 1e18 (WAD) * 1e8 (answer) * 1e10 == 1e36 == 1:1

        (mp, mpId) = _createMarketWithOracle(address(twapOracle));
        borrower = _newBorrower(label, mp);

        feed.setAnswer(0.9e8); // 10% drop, same price level as _dropPrice(1_000)
        skip(1 days);

        seized = _seizedAssetsForRepay(BORROW_AMOUNT * PARTIAL_REPAY_BPS / 10_000, twapOracle.price(), LLTV);
        sharesBefore = _borrowShares(mpId, borrower);
    }

    function test_M7c_oracleTwapShape() public {
        (MarketParams memory mp, Id mpId, address borrower, uint256 seized, uint128 sharesBefore,,,) =
            _setupM7c("borrower_m7c");

        vm.prank(LIQUIDATOR);
        morpho.liquidate(mp, borrower, seized, 0, "");
        _snap("M7c_oracleTwapShape");

        _assertPartialLiquidated(mpId, borrower, sharesBefore, "M7c");
    }

    /// @notice Twin of `test_M7c_oracleTwapShape`. The `oracle` label points
    /// at `twapOracle` — the contract actually wired into `mp` for this
    /// scenario — not the shared `OracleMock`; `feed` and `ptOracle` are the
    /// two external hops the TWAP-shaped oracle makes internally.
    function test_attr_M7c_oracleTwapShape() public {
        (
            MarketParams memory mp,
            Id mpId,
            address borrower,
            uint256 seized,
            uint128 sharesBefore,
            AggregatorV3Mock feed,
            PtOracleMock ptOracle,
            TwapShapedOracle twapOracle
        ) = _setupM7c("borrower_m7c_attr");

        (address[] memory a, string[] memory l) = _attrAccountsWithTwo(
            address(twapOracle), address(irm), address(feed), "feed", address(ptOracle), "ptOracle"
        );
        vm.prank(LIQUIDATOR);
        attrStart();
        morpho.liquidate(mp, borrower, seized, 0, "");
        attrStop("morpho-M7c_oracleTwapShape", a, l);

        _assertPartialLiquidated(mpId, borrower, sharesBefore, "M7c_attr");
    }

    /* --------------------------- controls ------------------------------- */

    /// Instrument floor: an empty external function on a bare contract. Whatever
    /// this reports is pure call-frame overhead that every other number in the
    /// table also carries.
    function test_C0_noopCall() public {
        NoopTarget target = noopTarget;

        vm.prank(LIQUIDATOR);
        target.noop();
        _snap("C0_noopCall");
    }

    /// One warm SLOAD behind an external view call on the real Morpho
    /// contract — the cheapest non-trivial thing Morpho can be asked to do.
    function test_C1_ownerView() public {
        morpho.owner(); // warm the slot in non-isolated mode

        vm.prank(LIQUIDATOR);
        morpho.owner();
        _snap("C1_ownerView");
    }
}
