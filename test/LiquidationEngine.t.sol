// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
// PROPOSAL D1: the `_stats` ring and its `statsLength()`/`statAt()` views are
// gone; the same fields are read back out of the `StatsAppended` log.
import {StatsAppendedProbe} from "./StatsAppendedProbe.sol";
import {
    LiquidationEngine,
    ILiquidationPositionView,
    ICollateralFeeExtractor,
    IDebtAuctionStarter
} from "../contracts/LiquidationEngine.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneDeploymentDefaults} from "../contracts/lib/DeploymentDefaults.sol";
import {ILiqQueueLiquidate, ICdpBadDebtSink, ITransmuterAssignBadDebt} from "../contracts/interfaces/IPhaseD.sol";

// =====================================================================
// Mocks
// =====================================================================

contract MockPositionView is ILiquidationPositionView {
    uint256 internal _totalDebt;
    uint256 internal _creditPrice;
    uint256 internal _venueRecall;

    bytes32[] internal _assets;
    uint256[] internal _amounts;
    uint256[] internal _ratios;
    uint256[] internal _prices;
    uint256 internal _avgMaxLtv;
    uint256 internal _avgMaxBorrowLtv;
    uint256 internal _avgMaxThresholdToDelay;
    uint256 internal _currentLtv;
    bool internal _anyAssetFrozen;

    uint256 internal _sellWall;

    /// @notice CL-3 instrumentation: count `accrueAndReadDebt` invocations
    ///         and flip a `mutated` flag inside the non-view call so tests
    ///         can prove Step-1 hit the MUTATING accrual path (LE-D-04).
    uint256 public accrueCallCount;
    bool public mutated;

    function setDebt(uint256 td, uint256 cp, uint256 vra) external {
        _totalDebt = td;
        _creditPrice = cp;
        _venueRecall = vra;
    }

    function setCollateral(
        bytes32[] memory assets,
        uint256[] memory amounts,
        uint256[] memory ratios,
        uint256[] memory prices,
        uint256 avgMaxLtv,
        uint256 avgMaxBorrowLtv,
        uint256 avgMaxThresholdToDelay,
        uint256 currentLtv,
        bool anyAssetFrozen
    ) external {
        delete _assets;
        delete _amounts;
        delete _ratios;
        delete _prices;
        for (uint256 i = 0; i < assets.length; i++) {
            _assets.push(assets[i]);
            _amounts.push(amounts[i]);
            _ratios.push(ratios[i]);
            _prices.push(prices[i]);
        }
        _avgMaxLtv = avgMaxLtv;
        _avgMaxBorrowLtv = avgMaxBorrowLtv;
        _avgMaxThresholdToDelay = avgMaxThresholdToDelay;
        _currentLtv = currentLtv;
        _anyAssetFrozen = anyAssetFrozen;
    }

    function setSellWall(uint256 amount) external {
        _sellWall = amount;
    }

    function positionDebt(uint256, address) external view returns (uint256, uint256, uint256) {
        return (_totalDebt, _creditPrice, _venueRecall);
    }

    /// @dev Test mock: aliases `positionDebt`. Real impl mutates Debt's
    ///      accumulator (LE-D-04 fix); the mock returns canned values so
    ///      we can stress every Step-2 path without wiring a full Debt.
    ///      CL-3: bumps `accrueCallCount` + flips `mutated` so tests can
    ///      prove the engine took the MUTATING path (not the `view` shim).
    ///      N4: this mock has no venue surface at all (it does not implement
    ///      `ICdpDeploymentVenueView`), so `venueCount` is always 0 — which is
    ///      exactly what `getDeployedTo` would have "returned" here: the engine
    ///      caught the revert and skipped. Same step-1.5 outcome, one CALL less.
    function accrueAndReadDebt(uint256, address) external returns (uint256, uint256, uint256, uint256) {
        accrueCallCount += 1;
        mutated = true;
        return (_totalDebt, _creditPrice, _venueRecall, 0);
    }

    function positionCollateral(uint256, address)
        external
        view
        returns (
            bytes32[] memory,
            uint256[] memory,
            uint256[] memory,
            uint256[] memory,
            uint256,
            uint256,
            uint256,
            uint256,
            bool
        )
    {
        return (
            _assets,
            _amounts,
            _ratios,
            _prices,
            _avgMaxLtv,
            _avgMaxBorrowLtv,
            _avgMaxThresholdToDelay,
            _currentLtv,
            _anyAssetFrozen
        );
    }

    function sellWallAbsorb(uint256, address) external view returns (uint256) {
        return _sellWall;
    }
}

contract MockLiqQueue is ILiqQueueLiquidate {
    mapping(bytes32 => uint256) public soldFor;
    mapping(bytes32 => uint256) public receivedFor;
    bool public called;
    uint256 public callCount;

    function setReturn(bytes32 asset, uint256 sold, uint256 received) external {
        soldFor[asset] = sold;
        receivedFor[asset] = received;
    }

    function liquidate(bytes32 asset, uint256, uint256, address)
        external
        returns (uint256 amountSold, uint256 amountReceived)
    {
        called = true;
        callCount++;
        return (soldFor[asset], receivedFor[asset]);
    }

    function totalBidSupply(bytes32) external pure returns (uint256) {
        return type(uint256).max;
    }
}

contract MockBadDebtSink is ICdpBadDebtSink {
    bytes32 public lastAsset;
    uint256 public lastAmount;
    uint256 public callCount;

    /// @dev LE-D-16: a multi-collateral position splits its shortfall across
    ///      its own denoms, so the sink is invoked once PER ASSET. `last*`
    ///      alone cannot express that; these record every leg.
    bytes32[] public seenAssets;
    uint256[] public seenAmounts;

    function recordPendingBadDebt(bytes32 asset, uint256 amount) external {
        lastAsset = asset;
        lastAmount = amount;
        callCount++;
        seenAssets.push(asset);
        seenAmounts.push(amount);
    }

    function seenCount() external view returns (uint256) {
        return seenAssets.length;
    }

    function totalSeen() external view returns (uint256 t) {
        for (uint256 i; i < seenAmounts.length; ++i) {
            t += seenAmounts[i];
        }
    }
}

contract MockTransmuterAssign is ITransmuterAssignBadDebt {
    bytes32 public lastAsset;
    uint256 public lastAmount;
    uint256 public callCount;

    function assignBadDebt(bytes32 asset, uint256 amount) external {
        lastAsset = asset;
        lastAmount = amount;
        callCount++;
    }
}

contract MockDebtAuction is IDebtAuctionStarter {
    bytes32 public lastAsset;
    uint256 public lastAmount;
    uint256 public callCount;

    function startMBRNSale(bytes32 asset, uint256 amount) external {
        lastAsset = asset;
        lastAmount = amount;
        callCount++;
    }
}

/// @notice CL-3: records every `pullFee` invocation so tests can assert
///         (recipient, asset, amount) tuples for Step 3 (prefund) and
///         Step 9 (caller / protocol fees). Optionally moves ERC20 tokens
///         from a pre-funded `lockbox` address to `recipient` so tests can
///         observe actual `balanceOf(queue)` deltas for the M1-LE-1 /
///         M1-LE-2 prefund regression.
contract MockFeeExtractor is ICollateralFeeExtractor {
    struct PullFeeCall {
        uint256 positionId;
        address positionOwner;
        bytes32 asset;
        uint256 amount;
        address recipient;
    }

    PullFeeCall[] public calls;

    /// @notice Optional per-asset ERC20 wiring. When set, `pullFee` performs
    ///         an actual `transfer(recipient, amount)` from `lockbox` (which
    ///         must approve / pre-fund the extractor). Tests that only need
    ///         accounting assertions leave these unset.
    mapping(bytes32 => IERC20) public assetToken;
    address public lockbox;

    function setAssetToken(bytes32 asset, IERC20 token) external {
        assetToken[asset] = token;
    }

    function setLockbox(address lb) external {
        lockbox = lb;
    }

    /// @notice Denoms this mock reports issuer-frozen from `pullFee` /
    ///         `sellCollateralViaWall` (mirrors the CDP's SeizureTransfer
    ///         verdict without moving tokens).
    mapping(bytes32 => bool) public frozenDenom;

    function setFrozenDenom(bytes32 asset, bool frozen) external {
        frozenDenom[asset] = frozen;
    }

    function pullFee(uint256 positionId, address owner_, bytes32 asset, uint256 amount, address recipient)
        external
        returns (bool frozenSkip)
    {
        if (frozenDenom[asset]) return true;
        calls.push(PullFeeCall({
            positionId: positionId,
            positionOwner: owner_,
            asset: asset,
            amount: amount,
            recipient: recipient
        }));
        IERC20 tok = assetToken[asset];
        if (address(tok) != address(0) && amount > 0 && lockbox != address(0)) {
            // The extractor is the `msg.sender` of this transfer; the lockbox
            // must have `approve`d the extractor up-front. The tests below
            // wire an in-test mintable ERC20 that auto-approves.
            tok.transferFrom(lockbox, recipient, amount);
        }
        return false;
    }

    /// @notice Configurable realized sell-wall proceeds (default 0 ⇒ no-op).
    uint256 public sellWallRealized;

    function setSellWallRealized(uint256 amount) external {
        sellWallRealized = amount;
    }

    function sellCollateralViaWall(uint256, address, bytes32[] calldata denoms, uint256[] calldata, uint256)
        external
        view
        returns (uint256, bool[] memory)
    {
        bool[] memory fz = new bool[](denoms.length);
        for (uint256 i = 0; i < denoms.length; i++) {
            fz[i] = frozenDenom[denoms[i]];
        }
        return (sellWallRealized, fz);
    }

    function callsLength() external view returns (uint256) {
        return calls.length;
    }
}

/// @notice CL-3: minimal mintable ERC20 used by the prefund regression. The
///         `lockbox` (engine-side surrogate for the position's collateral
///         vault) holds the balance; the fee-extractor pulls via `transferFrom`.
contract MintableERC20 is IERC20 {
    string public name = "Mock";
    string public symbol = "MOCK";
    uint8 public constant decimals = 18;
    uint256 internal _totalSupply;
    mapping(address => uint256) internal _bal;
    mapping(address => mapping(address => uint256)) internal _allow;

    function totalSupply() external view returns (uint256) { return _totalSupply; }
    function balanceOf(address a) external view returns (uint256) { return _bal[a]; }
    function allowance(address o, address s) external view returns (uint256) { return _allow[o][s]; }
    function approve(address s, uint256 v) external returns (bool) {
        _allow[msg.sender][s] = v;
        return true;
    }
    function transfer(address to, uint256 v) external returns (bool) {
        _bal[msg.sender] -= v;
        _bal[to] += v;
        return true;
    }
    function transferFrom(address from, address to, uint256 v) external returns (bool) {
        if (_allow[from][msg.sender] != type(uint256).max) {
            _allow[from][msg.sender] -= v;
        }
        _bal[from] -= v;
        _bal[to] += v;
        return true;
    }
    function mint(address to, uint256 v) external {
        _totalSupply += v;
        _bal[to] += v;
    }
}

/// @notice CL-3: extends `MockLiqQueue` to capture every `liquidate` call's
///         (maxAmount, sentAmount) arguments. Used by
///         `test_LE_LqQueue_UsesCdtEquivalent` to assert the LE-D-02 scaling.
contract MockLiqQueueWithArgs is ILiqQueueLiquidate {
    struct LiquidateArgs {
        bytes32 asset;
        uint256 maxAmount;
        uint256 sentAmount;
        address owner;
    }

    LiquidateArgs[] public liqArgs;
    mapping(bytes32 => uint256) public soldFor;
    mapping(bytes32 => uint256) public receivedFor;
    mapping(bytes32 => uint256) public supplyFor;
    bool public supplySet;
    uint256 public callCount;

    function setReturn(bytes32 asset, uint256 sold, uint256 received) external {
        soldFor[asset] = sold;
        receivedFor[asset] = received;
    }

    function setSupply(bytes32 asset, uint256 supply) external {
        supplyFor[asset] = supply;
        supplySet = true;
    }

    function totalBidSupply(bytes32 asset) external view returns (uint256) {
        // Default to unbounded so tests that don't care about supply sizing
        // behave as before; tests exercising C3 call `setSupply`.
        return supplySet ? supplyFor[asset] : type(uint256).max;
    }

    function liquidate(bytes32 asset, uint256 maxAmount, uint256 sentAmount, address owner)
        external
        returns (uint256 amountSold, uint256 amountReceived)
    {
        liqArgs.push(LiquidateArgs({
            asset: asset,
            maxAmount: maxAmount,
            sentAmount: sentAmount,
            owner: owner
        }));
        callCount++;
        return (soldFor[asset], receivedFor[asset]);
    }

    function liqArgsLength() external view returns (uint256) {
        return liqArgs.length;
    }
}

// =====================================================================
// Test contract
// =====================================================================

contract LiquidationEngineTest is Test {
    LiquidationEngine internal engine;
    MockPositionView internal view_;
    MockLiqQueue internal lq;
    MockBadDebtSink internal sink;
    MockTransmuterAssign internal tm;
    MockDebtAuction internal da;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant LIQUIDATOR = address(0x1111);
    address internal constant POS_OWNER = address(0x2222);

    uint256 internal constant ONE = 1e18;
    uint256 internal constant FIVE_PCT = 5e16; // matches MAX_LIQ_FEE_LE
    uint256 internal constant DELAY = 28800;

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant OSMO = bytes32("OSMO");
    bytes32 internal constant CDT = bytes32("cdt");

    function setUp() public {
        engine = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        view_ = new MockPositionView();
        lq = new MockLiqQueue();
        sink = new MockBadDebtSink();
        tm = new MockTransmuterAssign();
        da = new MockDebtAuction();

        // Phase O Stream 3.A — fold the per-sibling setters into `initialize`.
        // `transmuterAssign`, `feeExtractor`, `protocolFeeRecipient` start
        // zero — tests that exercise those paths set up a fresh engine.
        vm.prank(OWNER);
        engine.initialize(
            address(sink),     // badDebtSink
            address(da),       // debtAuction
            address(0),        // feeExtractor
            address(lq),       // liqQueue
            address(view_),    // positionView
            address(0),        // protocolFeeRecipient
            address(0)         // transmuterAssign
        );
    }

    // -----------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------

    function test_Constructor_HappyPath() public view {
        assertEq(engine.owner(), OWNER);
        assertEq(engine.governance(), GOV);
        assertEq(engine.liqFee(), FIVE_PCT);
        assertEq(engine.liquidationDelay(), DELAY);
        assertEq(engine.creditDenom(), CDT);
    }

    /// @notice F1 deploy defaults are applied at instantiation (no setter call
    ///         needed) — `residualDustValue` ~$1, `liqDebtMinimum` ~$100.
    function test_Constructor_AppliesDeployDefaults() public view {
        assertEq(engine.residualDustValue(), MembraneDeploymentDefaults.RESIDUAL_DUST_VALUE, "residualDustValue default");
        assertEq(engine.liqDebtMinimum(), MembraneDeploymentDefaults.DEBT_MINIMUM, "liqDebtMinimum default");
        assertEq(engine.residualDustValue(), 1e18, "~$1");
        assertEq(engine.liqDebtMinimum(), 100e18, "~$100");
    }

    function test_Constructor_RejectsLiqFeeAboveCap() public {
        vm.expectRevert(abi.encodeWithSelector(LiquidationEngine.LiqFeeAboveCap.selector, FIVE_PCT + 1, FIVE_PCT));
        new LiquidationEngine(OWNER, GOV, FIVE_PCT + 1, DELAY, CDT);
    }

    function test_Constructor_RejectsZeroDelay() public {
        vm.expectRevert(LiquidationEngine.LiquidationDelayZero.selector);
        new LiquidationEngine(OWNER, GOV, FIVE_PCT, 0, CDT);
    }

    function test_Constructor_AcceptsExactlyCap() public {
        LiquidationEngine e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, 1, CDT);
        assertEq(e.liqFee(), FIVE_PCT);
        assertEq(e.liquidationDelay(), 1);
    }

    /// @notice PROPOSAL D14 — `liquidationDelay` is stored packed as a `uint64`,
    ///         so the constructor gains an upper bound it never had. Above the
    ///         bound it must REVERT, not truncate.
    function test_Constructor_RejectsDelayAboveUint64Cap() public {
        uint256 over = uint256(type(uint64).max) + 1;
        vm.expectRevert(
            abi.encodeWithSelector(LiquidationEngine.ConfigValueAboveCap.selector, over, uint256(type(uint64).max))
        );
        new LiquidationEngine(OWNER, GOV, FIVE_PCT, over, CDT);
    }

    /// @notice PROPOSAL D14 — the boundary value is still ACCEPTED and reads
    ///         back exactly, i.e. the narrowing does not truncate at the edge.
    function test_Constructor_AcceptsDelayAtUint64Cap() public {
        LiquidationEngine e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, uint256(type(uint64).max), CDT);
        assertEq(e.liquidationDelay(), uint256(type(uint64).max));
    }

    // -----------------------------------------------------------------
    // Setters
    // -----------------------------------------------------------------

    function test_Initialize_OwnerOnly() public {
        LiquidationEngine e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(address(0xBAD));
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        e.initialize(
            address(sink), address(da), address(0), address(lq), address(view_), address(0), address(tm)
        );
    }

    function test_Initialize_OwnerSucceeds() public {
        LiquidationEngine e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        e.initialize(
            address(sink), address(da), address(0), address(lq), address(view_), address(0), address(tm)
        );
        assertEq(address(e.liqQueue()), address(lq));
        assertEq(address(e.debtAuction()), address(da));
        assertEq(address(e.badDebtSink()), address(sink));
        assertEq(address(e.transmuterAssign()), address(tm));
        assertEq(address(e.positionView()), address(view_));
    }

    function test_Initialize_RevertsSecondCall() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        engine.initialize(
            address(sink), address(da), address(0), address(lq), address(view_), address(0), address(tm)
        );
    }

    function test_RenounceOwnership_BlocksSetters() public {
        vm.prank(OWNER);
        engine.renounceOwnership();
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        engine.setCollateralToken(bytes32("ATOM"), IERC20(address(0)));
    }

    // -----------------------------------------------------------------
    // ApplyConfigChange (timelocked path)
    // -----------------------------------------------------------------

    function test_ConfigChange_LiqFee() public {
        bytes32 fid = bytes32("le.liq_fee");
        bytes memory v = abi.encode(uint256(2e16));

        vm.prank(OWNER);
        engine.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        engine.executeConfigChange(fid);
        assertEq(engine.liqFee(), 2e16);
    }

    function test_ConfigChange_LiqFee_RejectsAboveCap() public {
        bytes32 fid = bytes32("le.liq_fee");
        bytes memory v = abi.encode(uint256(FIVE_PCT + 1));

        vm.prank(OWNER);
        engine.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(abi.encodeWithSelector(LiquidationEngine.LiqFeeAboveCap.selector, FIVE_PCT + 1, FIVE_PCT));
        engine.executeConfigChange(fid);
    }

    function test_ConfigChange_LiquidationDelay() public {
        bytes32 fid = bytes32("le.liquidation_delay");
        bytes memory v = abi.encode(uint256(60));

        vm.prank(OWNER);
        engine.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        engine.executeConfigChange(fid);
        assertEq(engine.liquidationDelay(), 60);
    }

    function test_ConfigChange_LiquidationDelay_RejectsZero() public {
        bytes32 fid = bytes32("le.liquidation_delay");
        bytes memory v = abi.encode(uint256(0));

        vm.prank(OWNER);
        engine.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(LiquidationEngine.LiquidationDelayZero.selector);
        engine.executeConfigChange(fid);
    }

    /// @notice PROPOSAL D14 — the timelocked delay path gains the same
    ///         `uint64` ceiling as the constructor.
    function test_ConfigChange_LiquidationDelay_RejectsAboveUint64Cap() public {
        bytes32 fid = bytes32("le.liquidation_delay");
        uint256 over = uint256(type(uint64).max) + 1;
        bytes memory v = abi.encode(over);

        vm.prank(OWNER);
        engine.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(
            abi.encodeWithSelector(LiquidationEngine.ConfigValueAboveCap.selector, over, uint256(type(uint64).max))
        );
        engine.executeConfigChange(fid);
    }

    /// @notice PROPOSAL D14 — boundary value accepted and read back exactly.
    function test_ConfigChange_LiquidationDelay_AcceptsUint64Cap() public {
        bytes32 fid = bytes32("le.liquidation_delay");
        bytes memory v = abi.encode(uint256(type(uint64).max));

        vm.prank(OWNER);
        engine.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        engine.executeConfigChange(fid);
        assertEq(engine.liquidationDelay(), uint256(type(uint64).max));
    }

    /// @notice PROPOSAL D14 — `setLiqDebtMinimum` gains a `uint96` ceiling it
    ///         never had (it was `onlyOwner` with no bound at all).
    function test_SetLiqDebtMinimum_RejectsAboveUint96Cap() public {
        uint256 over = uint256(type(uint96).max) + 1;
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(LiquidationEngine.ConfigValueAboveCap.selector, over, uint256(type(uint96).max))
        );
        engine.setLiqDebtMinimum(over);
    }

    function test_SetLiqDebtMinimum_AcceptsUint96Cap() public {
        vm.prank(OWNER);
        engine.setLiqDebtMinimum(uint256(type(uint96).max));
        assertEq(engine.liqDebtMinimum(), uint256(type(uint96).max));
    }

    /// @notice PROPOSAL D14 — same new ceiling on `setResidualDustValue`.
    function test_SetResidualDustValue_RejectsAboveUint96Cap() public {
        uint256 over = uint256(type(uint96).max) + 1;
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(LiquidationEngine.ConfigValueAboveCap.selector, over, uint256(type(uint96).max))
        );
        engine.setResidualDustValue(over);
    }

    function test_SetResidualDustValue_AcceptsUint96Cap() public {
        vm.prank(OWNER);
        engine.setResidualDustValue(uint256(type(uint96).max));
        assertEq(engine.residualDustValue(), uint256(type(uint96).max));
    }

    function test_ConfigChange_CreditDenom() public {
        bytes32 fid = bytes32("le.credit_denom");
        bytes memory v = abi.encode(bytes32("usdc"));

        vm.prank(OWNER);
        engine.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        engine.executeConfigChange(fid);
        assertEq(engine.creditDenom(), bytes32("usdc"));
    }

    function test_ConfigChange_RejectsUnknownField() public {
        bytes32 fid = bytes32("le.unknown");
        bytes memory v = abi.encode(uint256(0));

        vm.prank(OWNER);
        engine.requestConfigChange(fid, v);
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        vm.expectRevert(abi.encodeWithSelector(LiquidationEngine.UnknownConfigField.selector, fid));
        engine.executeConfigChange(fid);
    }

    // -----------------------------------------------------------------
    // Pure helpers
    // -----------------------------------------------------------------

    function test_ImmediateThreshold_Computes() public view {
        // avgMaxLtv = 0.5, threshold-to-delay = 0.1 → threshold = 0.5 + 0.5*0.1 = 0.55
        uint256 t = engine.immediateThreshold(5e17, 1e17);
        assertEq(t, 5e17 + 5e16);
    }

    function test_ImmediateThreshold_Zero() public view {
        assertEq(engine.immediateThreshold(0, 0), 0);
    }

    function test_ApplyFeeCap_Uncapped() public view {
        // Total est = (5% + 5%) * 100 = 10. Collateral=1000. Uncapped path.
        (uint256 c, uint256 p) = engine.applyFeeCap(FIVE_PCT, FIVE_PCT, 100, 1000);
        assertEq(c, FIVE_PCT);
        assertEq(p, FIVE_PCT);
    }

    function test_ApplyFeeCap_RepayZero_Uncapped() public view {
        // repayValue = 0 short-circuits the cap branch.
        (uint256 c, uint256 p) = engine.applyFeeCap(FIVE_PCT, FIVE_PCT, 0, 0);
        assertEq(c, FIVE_PCT);
        assertEq(p, FIVE_PCT);
    }

    function test_ApplyFeeCap_CapHit_FallsToOnePct() public view {
        // (5% + 5%) * 1000 = 100. Collateral = 50 → capped path.
        // maxRate = 50e18 / 1000 = 5e16 (5%); 1% ≤ 5% → returns (1%, 0).
        (uint256 c, uint256 p) = engine.applyFeeCap(FIVE_PCT, FIVE_PCT, 1000, 50);
        assertEq(c, 1e16);
        assertEq(p, 0);
    }

    function test_ApplyFeeCap_CapHit_FallsToMaxRate() public view {
        // (5% + 5%) * 1000 = 100. Collateral = 5 → maxRate = 5e15 (0.5%); 1% > 0.5% → returns (0.5%, 0).
        (uint256 c, uint256 p) = engine.applyFeeCap(FIVE_PCT, FIVE_PCT, 1000, 5);
        assertEq(c, 5e15);
        assertEq(p, 0);
    }

    // -----------------------------------------------------------------
    // liquidate — `owner == 0` revert
    // -----------------------------------------------------------------

    function test_Liquidate_RejectsZeroOwner() public {
        // N12: LiquidationEngine.liquidate is Cdp-only; every 2-arg call in
        // this file is rewritten to the 3-arg form pranked as the wired
        // positionView (`view_`, or that instance's own view — see each
        // test), forwarding the original caller as the keeper-fee recipient.
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        vm.prank(address(view_));
        engine.liquidate(1, address(0), address(this));
    }

    // -----------------------------------------------------------------
    // liquidate — full happy path: timer-only branch
    // -----------------------------------------------------------------

    function test_Liquidate_TimerStarted_ShortCircuit() public {
        // currentLtv ≤ threshold ⇒ TimerStarted.
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(50e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 4e17, false);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(7, POS_OWNER, LIQUIDATOR);

        assertTrue(engine.isTimerActive(7, POS_OWNER));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(StatsAppendedProbe.count(logs, address(engine)), 1);
        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(logs, address(engine), 0);
        assertEq(e.outcome, uint256(LiquidationEngine.LiquidationOutcome.TimerStarted));
        assertEq(e.debtRepaid, 0);
        // No bad-debt routing on the short-circuit path.
        assertEq(sink.callCount(), 0);
        assertEq(da.callCount(), 0);
    }

    // -----------------------------------------------------------------
    // liquidate — Immediate path (no prior timer, above threshold)
    // -----------------------------------------------------------------

    function test_Liquidate_ImmediatePath_FullyCovered() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(60e18, 1e18, 0);
        // currentLtv=0.7 > threshold = 0.5 + 0.5*0.1 = 0.55 → above.
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 7e17, false);

        // LiqQueue covers the entire debt.
        lq.setReturn(ATOM, 60e18, 60e18);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(StatsAppendedProbe.count(logs, address(engine)), 1);
        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(logs, address(engine), 0);
        assertEq(e.outcome, uint256(LiquidationEngine.LiquidationOutcome.Immediate));
        assertEq(e.debtRepaid, 60e18);
        assertEq(sink.callCount(), 0);
        assertEq(da.callCount(), 0);
    }

    // -----------------------------------------------------------------
    // liquidate — partial LqQueue + sell wall covers
    // -----------------------------------------------------------------

    function test_Liquidate_PartialLq_ThenSellWall_Covers() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 15e17, false);

        lq.setReturn(ATOM, 60e18, 60e18);
        view_.setSellWall(40e18);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(2, POS_OWNER, LIQUIDATOR);

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 0);
        assertEq(e.outcome, uint256(LiquidationEngine.LiquidationOutcome.Immediate));
        assertEq(e.debtRepaid, 100e18);
        assertEq(sink.callCount(), 0);
    }

    // -----------------------------------------------------------------
    // liquidate — bad debt residual routes to CDP sink + auction
    // -----------------------------------------------------------------

    function test_Liquidate_BadDebt_RoutesToSinkAndAuction() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 15e17, false);

        // LiqQueue + sell wall together cover only 70.
        lq.setReturn(ATOM, 1000e18, 50e18);
        view_.setSellWall(20e18);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(3, POS_OWNER, LIQUIDATOR);

        // M2: with the primary sink wired, the shortfall routes ONLY to the
        // sink; the last-resort debt auction must NOT also fire (no double-book).
        assertEq(sink.callCount(), 1);
        // LE-D-16 (BadDebtDenomMiskey): the sink is keyed by the position's
        // COLLATERAL denom, not the credit denom. This assertion previously
        // read `CDT` — it was asserting the defect. Every per-asset step of
        // `Cdp._absorbBadDebt` looks up state that only ever holds registered
        // collateral denoms (IPhaseD.sol:134-136), so a `cdt`-keyed cascade
        // absorbed nothing. See test/regression/BadDebtDenomMiskey.t.sol.
        assertEq(sink.lastAsset(), ATOM);
        assertEq(sink.lastAmount(), 30e18);

        assertEq(da.callCount(), 0, "M2: auction skipped when primary sink handles bad debt");

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 0);
        // Outcome remained Immediate because totalRepaid < totalDebt and
        // the prior outcome was Immediate (set in step 2). Per spec qnt:381
        // finalize_outcome only upgrades to Immediate when fully covered.
        assertEq(e.outcome, uint256(LiquidationEngine.LiquidationOutcome.Immediate));
        assertEq(e.debtRepaid, 70e18);
    }

    /// @notice LE-D-16 — a MULTI-collateral position splits its shortfall
    ///         across its own denoms, weighted by `cAssetRatios` (the same
    ///         weight `_step5_sellWall` uses for per-asset provenance), and the
    ///         split must sum to EXACTLY the shortfall — no wei created or lost.
    function test_Liquidate_BadDebt_SplitsAcrossCollateralDenomsProRata() public {
        bytes32[] memory a = new bytes32[](2);
        a[0] = ATOM;
        a[1] = OSMO;
        uint256[] memory n = new uint256[](2);
        n[0] = 60e18;
        n[1] = 40e18;
        uint256[] memory r = new uint256[](2); // 60% / 40% of position value
        r[0] = 6e17;
        r[1] = 4e17;
        // Prices at 1 wei => total collateral value ~100 wei, far under
        // `residualDustValue`, so the position is exhausted and the WHOLE debt
        // becomes bad debt (LiquidationEngine.sol:1767-1770). No queue or
        // sell-wall recovery, so the shortfall is exactly `totalDebt`.
        uint256[] memory pr = new uint256[](2);
        pr[0] = 1;
        pr[1] = 1;

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 15e17, false);

        vm.prank(address(view_));
        engine.liquidate(3, POS_OWNER, LIQUIDATOR);

        // 100e18 shortfall, split 60/40 — and NEVER under the credit denom.
        assertEq(sink.seenCount(), 2, "one sink call per collateral denom");
        assertEq(sink.seenAssets(0), ATOM);
        assertEq(sink.seenAmounts(0), 60e18);
        assertEq(sink.seenAssets(1), OSMO);
        assertEq(sink.seenAmounts(1), 40e18);
        assertEq(sink.totalSeen(), 100e18, "split must be value-conserving");
    }

    /// @notice LE-D-16 — degraded/partial graph: when the position view returns
    ///         no collateral snapshot there is no collateral denom to attribute
    ///         to, so the credit-denom fallback still applies and `liquidate`
    ///         must not brick.
    function test_Liquidate_BadDebt_FallsBackToCreditDenomWhenNoCollateralSnapshot() public {
        bytes32[] memory a = new bytes32[](0);
        uint256[] memory n = new uint256[](0);
        uint256[] memory r = new uint256[](0);
        uint256[] memory pr = new uint256[](0);

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 15e17, false);

        vm.prank(address(view_));
        engine.liquidate(3, POS_OWNER, LIQUIDATOR);

        assertEq(sink.seenCount(), 1, "single fallback leg");
        assertEq(sink.lastAsset(), CDT, "no collateral snapshot -> credit denom fallback");
        assertEq(sink.lastAmount(), 100e18);
    }

    // -----------------------------------------------------------------
    // liquidate — TransmuterAssign also fires when set
    // -----------------------------------------------------------------

    /// @notice M2: the legacy `transmuterAssign` hook is the FALLBACK sink used
    ///         only when no primary `badDebtSink` is wired. (Previously it fired
    ///         in ADDITION to the sink, double-booking the same shortfall.)
    function test_Liquidate_BadDebt_AlsoCallsTransmuterAssign() public {
        // Wire transmuterAssign but NO primary sink → tm is the sink.
        LiquidationEngine engineWithTm = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        engineWithTm.initialize(
            address(0), address(da), address(0), address(lq), address(view_), address(0), address(tm)
        );
        engine = engineWithTm;

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 15e17, false);
        lq.setReturn(ATOM, 1000e18, 50e18);

        vm.prank(address(view_));
        engine.liquidate(4, POS_OWNER, LIQUIDATOR);

        // transmuterAssign handles the bad debt; the auction does NOT also fire.
        assertEq(tm.callCount(), 1);
        assertEq(tm.lastAmount(), 50e18);
        assertEq(da.callCount(), 0, "M2: auction skipped when transmuterAssign is the sink");
    }

    // -----------------------------------------------------------------
    // liquidate — debtAuction unset → no MBRN sale
    // -----------------------------------------------------------------

    function test_Liquidate_NoDebtAuction_BadDebtSinkOnly() public {
        // Phase O Stream 3.A — build a fresh engine with no debt-auction.
        LiquidationEngine engineNoDA = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        engineNoDA.initialize(
            address(sink), address(0), address(0), address(lq), address(view_), address(0), address(0)
        );
        engine = engineNoDA;

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 15e17, false);
        lq.setReturn(ATOM, 1000e18, 30e18);

        vm.prank(address(view_));
        engine.liquidate(5, POS_OWNER, LIQUIDATOR);

        assertEq(sink.callCount(), 1);
        assertEq(da.callCount(), 0);
    }

    // -----------------------------------------------------------------
    // liquidate — frozen asset reverts
    // -----------------------------------------------------------------

    function test_Liquidate_FrozenAssetReverts() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 7e17, /*frozen=*/ true);

        vm.expectRevert(LiquidationEngine.AssetFrozen.selector);
        vm.prank(address(view_));
        engine.liquidate(6, POS_OWNER, address(this));
    }

    // -----------------------------------------------------------------
    // liquidate — timer-active blocks reentry below threshold
    // -----------------------------------------------------------------

    function test_Liquidate_TimerActive_BlocksReentry() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(50e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 4e17, false);

        // Start the timer.
        vm.prank(address(view_));
        engine.liquidate(8, POS_OWNER, address(this));
        assertTrue(engine.isTimerActive(8, POS_OWNER));

        // PHASE-G: bump currentLtv into (avgMaxLtv, threshold] so the
        // re-entry skips both the SavedByDelay branch (LE-D-05, fires when
        // `currentLtv <= avgMaxLtv`) AND the BrokeWindow branch
        // (`aboveThreshold` requires `currentLtv > threshold`). With
        // threshold = 5.5e17, currentLtv = 5.5e17 lands inside the timer
        // window with neither short-circuit, so STEP-4's TimerActive guard
        // fires. Prior to the LE-D-05 SavedByDelay addition, ltv=4e17
        // reached this revert directly.
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 55e16, false);

        // Inside the window — still at-or-below threshold → revert.
        vm.warp(block.timestamp + 100);
        vm.expectRevert(LiquidationEngine.TimerActive.selector);
        vm.prank(address(view_));
        engine.liquidate(8, POS_OWNER, address(this));
    }

    // -----------------------------------------------------------------
    // liquidate — broke window: above threshold while timer active
    // -----------------------------------------------------------------

    function test_Liquidate_BrokeWindow_Outcome() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(50e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 4e17, false);
        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(9, POS_OWNER, address(this));

        // LTV jumps above threshold; same window.
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 8e17, false);
        lq.setReturn(ATOM, 50e18, 50e18);
        vm.prank(address(view_));
        engine.liquidate(9, POS_OWNER, address(this));

        // After re-entry, timer is cleared, the stat is finalized.
        assertFalse(engine.isTimerActive(9, POS_OWNER));
        // Two stats: one TimerStarted, one BrokeWindow.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(StatsAppendedProbe.count(logs, address(engine)), 2);
        StatsAppendedProbe.Stat memory e2 = StatsAppendedProbe.at(logs, address(engine), 1);
        // PHASE-G: LE-D-07 remediation preserves the Step-2 classification
        // (BrokeWindow) through `_step6_debtUpdate` so off-chain analytics
        // can distinguish "broke the delay window" from "above threshold
        // from the start" (Immediate). See LiquidationEngine.sol L1091-1098.
        assertEq(e2.outcome, uint256(LiquidationEngine.LiquidationOutcome.BrokeWindow));
    }

    // -----------------------------------------------------------------
    // liquidate — delay expired path
    // -----------------------------------------------------------------

    function test_Liquidate_DelayExpired_Path() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(50e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 4e17, false);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(10, POS_OWNER, address(this));
        assertTrue(engine.isTimerActive(10, POS_OWNER));

        // PHASE-G: bump currentLtv into the "above avgMaxLtv but at-or-below
        // the immediate threshold" band so the post-delay re-entry classifies
        // as `DelayExpired`. With avgMaxLtv=5e17 and avgMaxThresholdToDelay=1e17,
        // threshold = 5e17 + 1e17*5e17/1e18 = 5.5e17. Pick currentLtv=5.5e17
        // so `aboveThreshold` is false (currentLtv == threshold) while
        // `currentLtv > avgMaxLtv` rules out the SavedByDelay branch
        // (LE-D-05). The pre-update test relied on the legacy code path that
        // overwrote outcome to Immediate; the LE-D-07 remediation
        // preserves Step-2's `DelayExpired` classification.
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 55e16, false);

        // Advance past the delay.
        vm.warp(block.timestamp + DELAY + 1);
        lq.setReturn(ATOM, 50e18, 50e18);
        vm.prank(address(view_));
        engine.liquidate(10, POS_OWNER, address(this));

        assertFalse(engine.isTimerActive(10, POS_OWNER));
        // PHASE-G: LE-D-07 remediation preserves the Step-2 classification
        // (DelayExpired) through `_step6_debtUpdate`. See LiquidationEngine.sol
        // L1091-1098.
        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 1);
        assertEq(e.outcome, uint256(LiquidationEngine.LiquidationOutcome.DelayExpired));
    }

    // -----------------------------------------------------------------
    // liquidate — caller gate (change-control N12, owner ruling 2026-09-17)
    // -----------------------------------------------------------------

    /// @notice Unset positionView ⇒ the entry FAILS CLOSED. Before N12 this
    ///         test (`..._RunsNoop`) asserted the opposite: an unwired engine
    ///         armed a timer for any caller. `msg.sender` is never
    ///         `address(0)`, so an unwired engine accepts nobody.
    function test_Liquidate_UnsetPositionView_FailsClosed() public {
        LiquidationEngine engineNoView = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        engineNoView.initialize(
            address(sink), address(da), address(0), address(lq), address(0), address(0), address(0)
        );

        vm.expectRevert(LiquidationEngine.NotCdp.selector);
        engineNoView.liquidate(11, POS_OWNER, address(this));
        vm.prank(OWNER);
        vm.expectRevert(LiquidationEngine.NotCdp.selector);
        engineNoView.liquidate(11, POS_OWNER, OWNER);
        assertFalse(engineNoView.isTimerActive(11, POS_OWNER), "nothing armed");
    }

    /// @notice Only the wired positionView (the Cdp) may drive the engine.
    ///         A keeper, the position owner, the engine owner and governance
    ///         all revert `NotCdp` and arm nothing; the wired view succeeds.
    ///         N10 direction: the attacker wants the timer ARMED (on a healthy
    ///         position) — so the reverting callers must leave it unarmed, and
    ///         the authorized caller must still be able to arm it.
    function test_Liquidate_OnlyWiredPositionView() public {
        address[4] memory callers = [LIQUIDATOR, POS_OWNER, OWNER, GOV];
        for (uint256 i = 0; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(LiquidationEngine.NotCdp.selector);
            engine.liquidate(12, POS_OWNER, callers[i]);
        }
        assertFalse(engine.isTimerActive(12, POS_OWNER), "unauthorized callers armed nothing");

        // Stage a DELAYED position (4% window, in-band LTV) so the authorized
        // call arms a timer. The mock's default shape has a ZERO window, which
        // since the LTV-cap model is the instant lane: a solvent-side call
        // there reverts `InstantModeNotLiquidatable` instead of arming.
        view_.setDebt(50e18, 1e18, 0);
        view_.setCollateral(_arrB(ATOM), _arrU(100e18), _arrU(1e18), _arrU(1e18), 5e17, 5e17, 1e17, 4e17, false);
        vm.prank(address(view_));
        engine.liquidate(12, POS_OWNER, LIQUIDATOR);
        assertTrue(engine.isTimerActive(12, POS_OWNER), "the wired view (Cdp stand-in) still drives the chain");
    }

    // -----------------------------------------------------------------
    // liquidate — unset bad-debt sink ⇒ residual silently dropped
    // -----------------------------------------------------------------

    function test_Liquidate_UnsetBadDebtSink_NoCallButAuctionFires() public {
        // Phase O Stream 3.A — fresh engine with no bad-debt sink.
        LiquidationEngine engineNoSink = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        engineNoSink.initialize(
            address(0), address(da), address(0), address(lq), address(view_), address(0), address(0)
        );
        engine = engineNoSink;

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 15e17, false);
        lq.setReturn(ATOM, 1000e18, 30e18);

        vm.prank(address(view_));
        engine.liquidate(12, POS_OWNER, address(this));

        // Bad debt = 70e18, auction still fires.
        assertEq(da.callCount(), 1);
        assertEq(da.lastAmount(), 70e18);
    }

    // -----------------------------------------------------------------
    // liquidate — multi-asset liq queue walk
    // -----------------------------------------------------------------

    function test_Liquidate_MultiAsset_Walk() public {
        bytes32[] memory a = new bytes32[](2);
        a[0] = ATOM;
        a[1] = OSMO;
        uint256[] memory n = new uint256[](2);
        n[0] = 50e18;
        n[1] = 50e18;
        uint256[] memory r = new uint256[](2);
        r[0] = 5e17;
        r[1] = 5e17;
        uint256[] memory pr = new uint256[](2);
        pr[0] = 1e18;
        pr[1] = 1e18;

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 15e17, false);

        lq.setReturn(ATOM, 30e18, 30e18);
        lq.setReturn(OSMO, 70e18, 70e18);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(13, POS_OWNER, address(this));

        // LqQueue called twice (one per asset, until totalRepaid >= totalDebt).
        // After ATOM → 30/100. Still need to walk OSMO → 100/100.
        assertEq(lq.callCount(), 2);
        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.at(vm.getRecordedLogs(), address(engine), 0);
        assertEq(e.debtRepaid, 100e18);
    }

    // -----------------------------------------------------------------
    // liquidate — early-stop when running total covers debt
    // -----------------------------------------------------------------

    function test_Liquidate_MultiAsset_EarlyStop() public {
        bytes32[] memory a = new bytes32[](2);
        a[0] = ATOM;
        a[1] = OSMO;
        uint256[] memory n = new uint256[](2);
        n[0] = 100e18;
        n[1] = 50e18;
        uint256[] memory r = new uint256[](2);
        r[0] = 5e17;
        r[1] = 5e17;
        uint256[] memory pr = new uint256[](2);
        pr[0] = 1e18;
        pr[1] = 1e18;

        view_.setDebt(50e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 7e17, false);

        lq.setReturn(ATOM, 100e18, 100e18); // covers all 50 debt by itself

        vm.prank(address(view_));
        engine.liquidate(14, POS_OWNER, address(this));

        assertEq(lq.callCount(), 1);
    }

    // -----------------------------------------------------------------
    // liquidate — zero-amount asset gets skipped in walk
    // -----------------------------------------------------------------

    function test_Liquidate_MultiAsset_ZeroAmountSkipped() public {
        bytes32[] memory a = new bytes32[](2);
        a[0] = ATOM;
        a[1] = OSMO;
        uint256[] memory n = new uint256[](2);
        n[0] = 0; // zero amount
        n[1] = 100e18;
        uint256[] memory r = new uint256[](2);
        r[0] = 0;
        r[1] = 1e18;
        uint256[] memory pr = new uint256[](2);
        pr[0] = 1e18;
        pr[1] = 1e18;

        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 7e17, false);

        lq.setReturn(OSMO, 100e18, 100e18);

        vm.prank(address(view_));
        engine.liquidate(15, POS_OWNER, address(this));
        assertEq(lq.callCount(), 1);
    }

    // -----------------------------------------------------------------
    // Stats history — PROPOSAL D1: log stream, no ring buffer
    // -----------------------------------------------------------------

    /// @notice PROPOSAL D1 replacement for `test_StatsRingBuffer_WrapsAtCap`
    ///         (and for `test_StatAt_OutOfBoundsReverts`, whose only subject
    ///         was the deleted `statAt` view). With `_stats` gone there is no
    ///         cap and no wrap: every liquidation emits exactly one
    ///         `StatsAppended`, past the old 500 boundary, and the record at
    ///         logical index 0 is the FIRST one — it is never overwritten.
    function test_StatsAppended_OncePerLiquidation_NoCapNoWrap() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(50e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 4e17, false);

        // 502 distinct timer-only liquidations — the count that used to force
        // two overwrites of the 500-entry ring.
        vm.recordLogs();
        for (uint256 i = 0; i < 502; i++) {
            address pOwner = address(uint160(0x1000 + i));
            vm.prank(address(view_));
            engine.liquidate(i, pOwner, address(this));
        }

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(StatsAppendedProbe.count(logs, address(engine)), 502, "one stat per liquidation, no cap");
        // Logical index 0 is still the FIRST liquidation (pre-D1 the ring had
        // wrapped and reported the 3rd).
        assertEq(StatsAppendedProbe.at(logs, address(engine), 0).positionOwner, address(uint160(0x1000 + 0)));
        assertEq(StatsAppendedProbe.at(logs, address(engine), 501).positionOwner, address(uint160(0x1000 + 501)));
    }

    // =================================================================
    // CL-3 regression suite — closes `NO REGRESSION TEST` markers in
    // specs/verbose/01-credit-core.md §5 (LiquidationEngine.sol table).
    //
    // Cascade coverage:
    //   Step 1  (DebtAccrue):       LE-D-04, LE-D-10
    //   Step 2  (CollateralAssess): LE-D-05 (SavedByDelay branch)
    //   Step 3  (LqQueueTransfer):  LE-D-03 / M1-LE-1 / M1-LE-2 prefund
    //   Step 4  (LqQueue):          LE-D-02 (CDT-equivalent maxAmount)
    //   Step 9  (FeeTransfer):      LE-D-01, LE-D-08 (collateral-unit math)
    // =================================================================

    // -----------------------------------------------------------------
    // Step 1 — DebtAccrue
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (LE-D-04 / Finding #4): Step 1 must invoke the
    ///         MUTATING `accrueAndReadDebt` (NOT the `view` shim
    ///         `positionDebt`). This test asserts the mock's call counter
    ///         increments exactly once per `liquidate` and that a
    ///         side-effect flag set inside the non-view body persists.
    function test_LE_DebtAccrue_MutatesAccrual() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        // Drive an Immediate-path liquidation (avoids the early-exit
        // SavedByDelay / TimerStarted lanes which still call Step 1 anyway).
        view_.setDebt(60e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 7e17, false);
        lq.setReturn(ATOM, 60e18, 60e18);

        // Pre-conditions.
        assertEq(view_.accrueCallCount(), 0, "pre: no accrue calls");
        assertFalse(view_.mutated(), "pre: mutated flag clear");

        vm.prank(address(view_));
        engine.liquidate(101, POS_OWNER, LIQUIDATOR);

        // Post-conditions: exactly one non-view accrual fired, side-effect
        // observed. If the engine ever regresses to calling the `view`
        // shim `positionDebt`, both assertions fail.
        assertEq(view_.accrueCallCount(), 1, "Step 1 invoked accrueAndReadDebt exactly once");
        assertTrue(view_.mutated(), "Step 1 mutating body executed");
    }

    /// @notice REMEDIATION (LE-D-10 / Finding #8): Step 1 must revert
    ///         `CreditPriceZero()` when `totalDebt > 0` AND `creditPrice
    ///         == 0`. Without this guard, the cascade silently routes
    ///         through dead-code branches.
    function test_LE_DebtAccrue_RevertsOnZeroCreditPrice() public {
        // totalDebt > 0, creditPrice == 0 → must revert at Step 1.
        view_.setDebt(60e18, 0, 0);

        vm.prank(address(view_));
        vm.expectRevert(LiquidationEngine.CreditPriceZero.selector);
        engine.liquidate(102, POS_OWNER, LIQUIDATOR);
    }

    // -----------------------------------------------------------------
    // Step 2 — SavedByDelay branch
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (LE-D-05): when a previously-armed timer's
    ///         position has fallen back to solvency (currentLtv ≤
    ///         avgMaxLtv), Step 2 emits `LiquidationSavedByDelay`, clears
    ///         the timer, and short-circuits BEFORE Step 9 / 3 / 4. No
    ///         `LiqQueueWalk` or `SellWallAbsorbed` event fires.
    function test_LE_SavedByDelay_EmittedOnRecovery() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setDebt(50e18, 1e18, 0);
        // Pass 1: drive the position above-LTV → arm the timer.
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 4e17, false);
        vm.prank(address(view_));
        engine.liquidate(103, POS_OWNER, address(this));
        assertTrue(engine.isTimerActive(103, POS_OWNER), "timer armed");

        uint256 lqCallsBefore = lq.callCount();
        // PROPOSAL D1: no `statsLength()` to snapshot — record from here and
        // count the stats this pass emits.
        vm.recordLogs();

        // Pass 2: same position, but currentLtv has recovered ≤ avgMaxLtv.
        // Per LE-D-05, Step 2 emits `LiquidationSavedByDelay` + clears
        // the timer and the cascade short-circuits before Step 3 / 4 / 9.
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 4e17, false);
        vm.expectEmit(true, true, false, false, address(engine));
        emit LiquidationEngine.LiquidationSavedByDelay(103, POS_OWNER);
        vm.prank(address(view_));
        engine.liquidate(103, POS_OWNER, address(this));

        // Timer must be cleared.
        assertFalse(engine.isTimerActive(103, POS_OWNER), "timer cleared by SavedByDelay");

        // The cascade short-circuited. LqQueue must NOT have been called
        // a second time on this pass (Step 4 is past the short-circuit).
        assertEq(lq.callCount(), lqCallsBefore, "Step 4 not reached on SavedByDelay");

        // A single stat was appended with the SavedByDelay outcome.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(StatsAppendedProbe.count(logs, address(engine)), 1, "exactly one stat appended");
        StatsAppendedProbe.Stat memory ev = StatsAppendedProbe.last(logs, address(engine));
        assertEq(ev.outcome, uint256(LiquidationEngine.LiquidationOutcome.SavedByDelay));
        assertEq(ev.debtRepaid, 0, "SavedByDelay carries zero debtRepaid");
    }

    // -----------------------------------------------------------------
    // POC Q26-R43 / safeguard spec item 8 (owner decision pending —
    // docs/OWNER-DECISIONS-2026-10-29.md §2). These assert the CURRENT
    // behaviour and WILL FLIP when the paid timer-start / timer-clear keeper
    // lands. Rewrite them as regressions then.
    // -----------------------------------------------------------------

    function _engineWithFees() internal returns (LiquidationEngine e, MockFeeExtractor ext) {
        ext = new MockFeeExtractor();
        e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        e.initialize(address(sink), address(da), address(ext), address(lq), address(view_), address(0x9999), address(0));
    }

    /// @notice Item 8: arming the timer pays the keeper nothing — the
    ///         TimerStarted lane returns before Step 9 (fee transfer).
    ///         Attacker/neglect direction: no keeper is paid to start the
    ///         clock, so in a fast fall the first paid call is the band hit.
    function test_POC_R43_TimerStartPaysKeeperNothing() public {
        (LiquidationEngine e, MockFeeExtractor ext) = _engineWithFees();
        view_.setDebt(50e18, 1e18, 0);
        // line 5e17, band 5.5e17; position at 5.2e17 ⇒ TimerStarted.
        view_.setCollateral(_arrB(ATOM), _arrU(100e18), _arrU(1e18), _arrU(1e18), 5e17, 5e17, 1e17, 52e16, false);
        vm.prank(address(view_));
        e.liquidate(201, POS_OWNER, LIQUIDATOR);
        assertTrue(e.isTimerActive(201, POS_OWNER), "timer armed");
        assertEq(ext.callsLength(), 0, "CURRENT: no fee leg on timer start");
    }

    /// @notice Item 8: `clearRecoveredTimer` is permissionless, unpaid, and has
    ///         no minimum timer age — anyone can clear a timer the moment the
    ///         position dips back under the line (owner design: min 4 h default,
    ///         user-adjustable, paid keeper).
    function test_POC_R43_ClearRecoveredTimerUnpaidNoMinAge() public {
        (LiquidationEngine e, MockFeeExtractor ext) = _engineWithFees();
        view_.setDebt(50e18, 1e18, 0);
        view_.setCollateral(_arrB(ATOM), _arrU(100e18), _arrU(1e18), _arrU(1e18), 5e17, 5e17, 1e17, 52e16, false);
        vm.prank(address(view_));
        e.liquidate(202, POS_OWNER, LIQUIDATOR);

        // 1 second later the position is back under the line.
        vm.warp(block.timestamp + 1);
        view_.setCollateral(_arrB(ATOM), _arrU(100e18), _arrU(1e18), _arrU(1e18), 5e17, 5e17, 1e17, 49e16, false);
        vm.prank(address(0xBEEF)); // arbitrary address
        e.clearRecoveredTimer(202, POS_OWNER);
        assertFalse(e.isTimerActive(202, POS_OWNER), "CURRENT: cleared at age 1 s by anyone");
        assertEq(ext.callsLength(), 0, "CURRENT: clearer is paid nothing");
    }

    /// @notice Item 8 harm (R36/R43): with nobody paid to clear, a recovered
    ///         position keeps its stale timer; a re-dip to just over the line
    ///         in hours 8–16 is liquidated AT ONCE (DelayExpired) instead of
    ///         getting a fresh 8 h window. Control position B was cleared and
    ///         gets the fresh window.
    function test_POC_R43_StaleTimerRedipLiquidatesAtOnce() public {
        view_.setDebt(50e18, 1e18, 0);
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 52e16, false);
        vm.prank(address(view_));
        engine.liquidate(301, POS_OWNER, LIQUIDATOR); // A: arm
        vm.prank(address(view_));
        engine.liquidate(302, POS_OWNER, LIQUIDATOR); // B: arm

        // Both recover under the line within the hour. Only B is cleared.
        vm.warp(block.timestamp + 1 hours);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 45e16, false);
        engine.clearRecoveredTimer(302, POS_OWNER);

        // Hour 9: the same shallow re-dip (5.2e17, below the 5.5e17 band).
        vm.warp(block.timestamp + 8 hours);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 52e16, false);
        lq.setReturn(ATOM, 50e18, 50e18);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(302, POS_OWNER, LIQUIDATOR);
        StatsAppendedProbe.Stat memory sb = StatsAppendedProbe.last(vm.getRecordedLogs(), address(engine));
        assertEq(sb.outcome, uint256(LiquidationEngine.LiquidationOutcome.TimerStarted), "B: fresh 8 h window");

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(301, POS_OWNER, LIQUIDATOR);
        StatsAppendedProbe.Stat memory sa = StatsAppendedProbe.last(vm.getRecordedLogs(), address(engine));
        assertEq(
            sa.outcome,
            uint256(LiquidationEngine.LiquidationOutcome.DelayExpired),
            "CURRENT: A (uncleared) is liquidated at once on a shallow re-dip"
        );
    }

    // -----------------------------------------------------------------
    // Step 9 — FeeTransfer (LE-D-01)
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (LE-D-01 / Finding #1): Step 9 calls
    ///         `ICollateralFeeExtractor.pullFee` for every caller-fee
    ///         leg (recipient = caller) and protocol-fee leg
    ///         (recipient = protocolFeeRecipient). Asserts both legs are
    ///         delivered to the right recipients with non-zero amounts.
    /// @notice Min-2 fix: the 3-arg `liquidate(id, owner, caller)` routes the
    ///         CALLER fee to the passed `caller` (the real liquidator the CDP
    ///         forwards), NOT to `msg.sender`. N12: `msg.sender` must now be
    ///         the wired positionView (the Cdp stand-in) — pranked here as
    ///         `view_` — and the keeper fee must still land on the forwarded
    ///         KEEPER, not on that Cdp-stand-in caller.
    function test_LE_Min2_CallerFeeRoutesToPassedCaller() public {
        MockFeeExtractor ext = new MockFeeExtractor();
        LiquidationEngine e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        e.initialize(
            address(sink), address(da), address(ext), address(lq), address(view_), address(0x9999), address(0)
        );

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);
        view_.setDebt(60e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 8e17, 8e17, 1e17, 1e18, false);
        lq.setReturn(ATOM, 60e18, 60e18);

        address KEEPER = address(0x7777);

        // CallerFeePaid must name KEEPER, even though the Cdp stand-in
        // (view_) is msg.sender. (amount not checked — checkData=false.)
        vm.expectEmit(true, true, true, false, address(e));
        emit LiquidationEngine.CallerFeePaid(201, KEEPER, ATOM, 0);

        // N12: engine entry is Cdp-only; prank as the wired positionView.
        vm.prank(address(view_));
        e.liquidate(201, POS_OWNER, KEEPER);

        // First pullFee leg is the caller fee → recipient must be KEEPER.
        (,,,, address callerFeeRecipient) = ext.calls(0);
        assertEq(callerFeeRecipient, KEEPER, "caller fee routed to passed keeper, not msg.sender");
    }

    function test_LE_FeeTransfer_DeliversToRecipients() public {
        // Build a fresh engine wired with fee-extractor + protocol-fee
        // recipient. We re-use `view_`, `lq`, `sink`, `da`.
        MockFeeExtractor ext = new MockFeeExtractor();
        address protoRecipient = address(0x9999);

        LiquidationEngine e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        e.initialize(
            address(sink),
            address(da),
            address(ext),
            address(lq),
            address(view_),
            protoRecipient,
            address(0)
        );

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        // Immediate-path liquidation with currentLtv > avgMaxLtv so
        // callerRate = currentLtv - avgMaxLtv > 0 AND protocolRate = liqFee > 0.
        view_.setDebt(60e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 8e17, 8e17, 1e17, 1e18, false);
        lq.setReturn(ATOM, 60e18, 60e18);

        // Expected fee amounts under the PORT-ONLY rebased ramp (owner-ruled
        // 2026-08-12/14; supersedes LE-D-06's `currentLtv - avgMaxLtv`):
        //   refLtv        = avgMaxLtv * (1 + thresholdToDelay)
        //                 = 8e17 * 1.1 = 88e16
        //   callerRate    = (currentLtv - refLtv) / currentLtv
        //                 = (1e18 - 88e16) / 1e18 = 12e16   (< FEE_RAMP_CAP)
        //   (gas stipend = 0: forge default block.basefee == 0)
        //   protocolRate  = liqFee = 5e16
        //   repayValue    = creditPrice * repayTarget / 1e18 = 60e18
        //   callerFeeColl = (12e16 * 60e18 / 1e18) * 1e18 / 1e18 = 7.2e18
        //   protoFeeColl  = (5e16  * 60e18 / 1e18) * 1e18 / 1e18 =   3e18
        uint256 expCaller = 7.2e18;
        uint256 expProto = 3e18;

        // Listen for the two fee events. `CallerFeePaid` topics:
        // (positionId, caller, asset). `ProtocolFeePaid` topics:
        // (positionId, recipient, asset).
        vm.expectEmit(true, true, true, true, address(e));
        emit LiquidationEngine.CallerFeePaid(104, LIQUIDATOR, ATOM, expCaller);
        vm.expectEmit(true, true, true, true, address(e));
        emit LiquidationEngine.ProtocolFeePaid(104, protoRecipient, ATOM, expProto);

        vm.prank(address(view_));
        e.liquidate(104, POS_OWNER, LIQUIDATOR);

        // Step 9 makes 2 pullFee calls (caller + proto), Step 4 makes 1
        // more (seize the CDT-budget-worth of collateral into the queue).
        // Total: 3.
        uint256 nCalls = ext.callsLength();
        assertEq(nCalls, 3, "two fee legs + one bounded seizure");

        // Caller fee → recipient == LIQUIDATOR.
        (uint256 pid0,, bytes32 a0, uint256 amt0, address r0) = ext.calls(0);
        assertEq(pid0, 104);
        assertEq(a0, ATOM);
        assertEq(amt0, expCaller);
        assertEq(r0, LIQUIDATOR);

        // Protocol fee → recipient == protoRecipient.
        (uint256 pid1,, bytes32 a1, uint256 amt1, address r1) = ext.calls(1);
        assertEq(pid1, 104);
        assertEq(a1, ATOM);
        assertEq(amt1, expProto);
        assertEq(r1, protoRecipient);

        // Step 4 seizure → recipient == address(liqQueue).
        (,, , uint256 amt2, address r2) = ext.calls(2);
        assertEq(r2, address(lq));
        // REGRESSION (C3): the seizure is bounded to the collateral worth the
        // CDT budget (repayTarget = 60e18 @ price 1:1 = 60e18), NOT the full
        // post-fee collateral (85e18). The PRE-FIX code seized 85e18 and let
        // the queue give it all away for 60e18 of CDT.
        uint256 postFeeColl = 100e18 - expCaller - expProto; // 85e18
        assertEq(amt2, 60e18, "C3: seizure == CDT-budget-worth of collateral");
        assertLt(amt2, postFeeColl, "C3: seizure strictly below full post-fee collateral");
    }

    /// @notice REMEDIATION (LE-D-08 / Finding #6): `_feeAmountForAsset`
    ///         computes the fee in DECIMAL VALUE space, then converts to
    ///         COLLATERAL UNITS via the per-asset price. With price=2e18
    ///         a $12 fee value lands as 6 units of collateral (NOT 12);
    ///         the previous bug ignored the divide-by-price step.
    function test_LE_FeeAmount_ConvertsToCollateral() public {
        MockFeeExtractor ext = new MockFeeExtractor();

        LiquidationEngine e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        e.initialize(
            address(sink), address(da), address(ext), address(lq), address(view_), address(0), address(0)
        );

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        // Non-trivial collateral price: 2e18 (each unit of collateral is
        // worth two units of "value-numeraire"). Credit price stays 1e18.
        uint256[] memory pr = _arrU(2e18);

        view_.setDebt(60e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 8e17, 8e17, 1e17, 1e18, false);
        // Pre-compute the LiqQueue return so the cascade can complete.
        // Step 4 sees `maxAmount = collAmount * 2 / 1 = 170e18` after Step 9
        // debits 15e18 of fees → collAmount becomes 85e18 → maxAmount = 170e18.
        lq.setReturn(ATOM, 60e18, 60e18);

        vm.prank(address(view_));
        e.liquidate(105, POS_OWNER, LIQUIDATOR);

        // Math walk-through with price=2e18 (rebased ramp, see previous test):
        //   callerRate    = (1e18 - 88e16) / 1e18 = 12e16
        //   protocolRate  = 5e16
        //   repayValue    = 1e18 * 60e18 / 1e18 = 60e18
        //   assetValue    = ratio * repayValue / 1e18 = 1e18 * 60e18 / 1e18 = 60e18
        //   callerFeeVal  = 12e16 * 60e18 / 1e18 = 7.2e18
        //   callerFeeColl = 7.2e18 * 1e18 / 2e18 = 3.6e18   ← KEY assertion
        //   protoFeeVal   = 5e16 * 60e18 / 1e18 = 3e18
        //   protoFeeColl  = 3e18  * 1e18 / 2e18 = 1.5e18 = 15e17
        //
        // The buggy port (LE-D-08) would have passed 7.2e18 / 3e18 unchanged
        // (the value-space amounts), NOT 3.6e18 / 1.5e18.
        uint256 expCallerColl = 3.6e18;
        uint256 expProtoColl = 15e17;

        // First pullFee call is the caller leg.
        (,, , uint256 amt0,) = ext.calls(0);
        assertEq(amt0, expCallerColl, "caller fee converted to collateral units (value / price)");

        // Second pullFee call is the protocol leg.
        (,, , uint256 amt1,) = ext.calls(1);
        assertEq(amt1, expProtoColl, "protocol fee converted to collateral units");
    }

    // -----------------------------------------------------------------
    // Step 3 — LqQueueTransfer (prefund regression)
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (LE-D-03 / M1-LE-1 / M1-LE-2): Step 3
    ///         pre-funds the LiqQueue with collateral via
    ///         `ICollateralFeeExtractor.pullFee(..., recipient=address(queue))`
    ///         BEFORE Step 4's `q.liquidate(...)`. Per M1-LE-1 the queue
    ///         does NOT pull; per M1-LE-2 the amount is post-fee.
    ///         Asserts an actual balance delta on the queue address.
    function test_LE_LqQueueTransfer_PrefundsQueue() public {
        // Stand up a real ERC20 + a fee-extractor that ACTUALLY moves
        // tokens. The `lockbox` simulates the position's collateral vault.
        MintableERC20 atomToken = new MintableERC20();
        MockFeeExtractor ext = new MockFeeExtractor();
        address lockbox = address(0xBEEF);

        ext.setAssetToken(ATOM, IERC20(address(atomToken)));
        ext.setLockbox(lockbox);

        // Lockbox holds the position's collateral and approves the extractor.
        atomToken.mint(lockbox, 1_000e18);
        vm.prank(lockbox);
        atomToken.approve(address(ext), type(uint256).max);

        LiquidationEngine e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        e.initialize(
            address(sink), address(da), address(ext), address(lq), address(view_), address(0), address(0)
        );

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);

        // currentLtv = 1e18 (100%) ⇒ _getRepayQuantities repays against ALL
        // collateral value, clamped to totalDebt ⇒ repayTarget = 60e18.
        view_.setDebt(60e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 8e17, 8e17, 1e17, 1e18, false);
        lq.setReturn(ATOM, 60e18, 60e18);

        // Fee debits at price=1e18: caller = 12e18, proto = 3e18; total = 15e18.
        // Post-fee collateral in the lockbox = 100 - 15 = 85e18 (worth 85e18).
        //
        // REGRESSION (C3): the engine must seize ONLY the collateral worth the
        // CDT it will actually repay — min(maxAmount, supply). Here the CDT
        // budget binds at repayTarget = 60e18, and price is 1:1, so the queue
        // must receive 60e18 of collateral, NOT the full 85e18 post-fee amount.
        // The PRE-FIX code pre-sent the full 85e18 and let the queue distribute
        // all of it for only 60e18 of CDT (25e18 collateral windfall to bidders
        // + fictitious bad debt). That old behavior asserted `== 85e18` here.
        uint256 repayTarget = 60e18;
        uint256 postFeeColl = 100e18 - (12e18 + 3e18); // 85e18
        uint256 expSeize = 60e18; // = repayTarget worth of collateral @ price 1:1
        assertLt(expSeize, postFeeColl, "C3: seizure strictly below full post-fee collateral");

        uint256 preQueue = atomToken.balanceOf(address(lq));

        // Step 4's pullFee must carry recipient = queue AND the BOUNDED amount.
        vm.expectCall(
            address(ext),
            abi.encodeWithSelector(
                ICollateralFeeExtractor.pullFee.selector,
                uint256(106),
                POS_OWNER,
                ATOM,
                expSeize,
                address(lq)
            )
        );

        vm.prank(address(view_));
        e.liquidate(106, POS_OWNER, LIQUIDATOR);

        uint256 postQueue = atomToken.balanceOf(address(lq));
        // The queue receives exactly the CDT-budget-worth of collateral, funded
        // BEFORE `q.liquidate(...)` (LiqQueue does not pull from msg.sender).
        assertEq(
            postQueue - preQueue,
            expSeize,
            "queue balance delta == CDT-budget-worth of collateral (bounded)"
        );
        // THE C3 invariant: collateral delivered, valued in CDT, never exceeds
        // the CDT the queue repays. price==creditPrice==1e18 here.
        assertLe((postQueue - preQueue) * 1e18 / 1e18, repayTarget, "C3: offered collateral value <= CDT repaid");
    }

    // -----------------------------------------------------------------
    // Step 4 — LqQueue (CDT-equivalent maxAmount)
    // -----------------------------------------------------------------

    /// @notice REMEDIATION (LE-D-02 / Finding #2): Step 4 must pass
    ///         `maxAmount = collAmount × cAssetPrices[i] / creditPrice`
    ///         (the CDT-equivalent of the offered collateral), NOT the
    ///         raw `collAmount`. With collateralPrice = 2e18 and
    ///         creditPrice = 1e18 the queue must see maxAmount = 2 × sentAmount.
    function test_LE_LqQueue_UsesCdtEquivalent() public {
        MockLiqQueueWithArgs lqTracker = new MockLiqQueueWithArgs();

        // Build the engine with the tracker queue + no fee extractor.
        // NOTE: Step 9 still debits `p.collateralAmounts[i]` by the fee
        // amounts in-memory (M1-LE-2) even without an extractor wired,
        // so the post-fee value flows into Step 4. We replicate that
        // math below — the LE-D-02 property is about the SCALING by
        // (cAssetPrices[i] / creditPrice), not the raw posAmount.
        LiquidationEngine e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        e.initialize(
            address(sink), address(da), address(0), address(lqTracker), address(view_), address(0), address(0)
        );

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        // Collateral price 2e18 (each unit of ATOM = 2 units of credit).
        uint256[] memory pr = _arrU(2e18);

        // Credit price = 1e18. totalDebt = 200 so the F1 partial-target cap
        // (repayTarget) does NOT bind and we observe the pure CDT-equivalent
        // scaling this test is about.
        view_.setDebt(200e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 8e17, 8e17, 1e17, 1e18, false);
        lqTracker.setReturn(ATOM, 60e18, 60e18);

        vm.prank(address(view_));
        e.liquidate(107, POS_OWNER, LIQUIDATOR);

        // Math walk-through with price=2e18, creditPrice=1e18. The caller fee
        // now uses the rebased ramp callerRate = min((L−refLtv)/L, 2e17) with
        // refLtv = avgMaxLtv×(1+thresholdToDelay) = 8e17×1.1 = 88e16; here
        // currentLtv = 1e18 so callerRate = (1e18−88e16)/1e18 = 12e16 (< cap):
        //   repayValue    = creditPrice * repayTarget = 200e18 (seize-all,
        //                   collateral value 200 == debt 200)
        //   callerFeeColl = (12e16 * 200) / price 2 = 12e18
        //   protoFeeColl  = (5e16  * 200) / price 2 =  5e18
        //   sentAmount    = posAmount - totalFee = 100e18 - 17e18 = 83e18
        //   maxAmount     = sentAmount * cAssetPrices[i] / creditPrice
        //                 = 83e18 * 2e18 / 1e18 = 166e18  (< repayTarget 200, so uncapped)
        // The pre-fix bug (LE-D-02) passed maxAmount = sentAmount = 83e18.
        // The fixed code passes maxAmount = 2 × sentAmount (CDT-equivalent).
        uint256 expSent = 83e18;
        uint256 expMax = 166e18; // 2 × 83e18

        assertEq(lqTracker.liqArgsLength(), 1, "exactly one queue.liquidate call");
        (bytes32 asset, uint256 maxAmount, uint256 sentAmount,) = lqTracker.liqArgs(0);
        assertEq(asset, ATOM);
        assertEq(sentAmount, expSent, "sentAmount == post-fee collateral units");
        assertEq(maxAmount, expMax, "maxAmount == CDT-equivalent (sent * cPrice / creditPrice)");
        // Sanity (LE-D-02 guard): maxAmount must equal 2 × sentAmount given
        // the chosen price ratio. The bug would have maxAmount == sentAmount.
        assertEq(maxAmount, sentAmount * 2, "LE-D-02 scaling (cAssetPrice / creditPrice = 2)");
        assertTrue(maxAmount != sentAmount, "scale mismatch guard");
    }

    /// @notice REGRESSION (C3): with a real extractor wired and a PARTIAL-LTV
    ///         repay target, the collateral seized into the queue must equal
    ///         the collateral worth the CDT budget (`maxAmount * creditPrice /
    ///         price`), never the full holding. Exercises the price!=credit
    ///         sizing conversion the 1:1 prefund tests don't. Pre-fix, the
    ///         queue received the FULL collateral (sentAmount == collAmount),
    ///         so `sentAmount * price / creditPrice` (200e18) hugely exceeded
    ///         the CDT budget (~15.8e18) — the assertion below would FAIL.
    function test_LE_C3_QueueSeizureBoundedToBudget() public {
        MockLiqQueueWithArgs lqTracker = new MockLiqQueueWithArgs();
        MockFeeExtractor ext = new MockFeeExtractor(); // records pullFee; no ERC20 move

        // liqFee = 0 ⇒ no protocol fee; caller fee (currentLtv-maxLtv) is small.
        LiquidationEngine e = new LiquidationEngine(OWNER, GOV, 0, DELAY, CDT);
        vm.prank(OWNER);
        e.initialize(
            address(sink), address(da), address(ext), address(lqTracker), address(view_), address(0), address(0)
        );

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18); // 100 ATOM
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(2e18); // ATOM = 2 CDT ⇒ collateral value 200e18

        // Small debt (20e18) vs large collateral value (200e18): the repay
        // target clamps to the debt, so the CDT budget (20e18) is far below the
        // collateral's worth. currentLtv 1e18 > maxLtv 0.8 ⇒ Immediate.
        //   repayTarget = min(collateralValue, debt) = 20e18
        view_.setDebt(20e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 0.8e18, 0.8e18, 0, 1e18, false);

        lqTracker.setSupply(ATOM, 1_000_000e18); // ample ⇒ budget binds, not supply
        lqTracker.setReturn(ATOM, 8e18, 21e18); // received >= target ⇒ sell-wall skipped

        vm.prank(address(view_));
        e.liquidate(207, POS_OWNER, LIQUIDATOR);

        assertEq(lqTracker.liqArgsLength(), 1, "one queue.liquidate call");
        (, uint256 maxAmount, uint256 sentAmount,) = lqTracker.liqArgs(0);

        // THE C3 invariant: collateral offered, valued in CDT, must not exceed
        // the CDT budget. Pre-fix sentAmount == 100e18 ⇒ 200e18 > 20e18 ⇒ FAIL.
        // With the fix, sentAmount == 20e18 worth of collateral @ price 2 = 10e18.
        assertLe(sentAmount * 2e18 / 1e18, maxAmount, "C3: offered collateral value <= CDT budget");
        assertLt(sentAmount, 100e18, "C3: partial seizure, not full collateral");
        assertLe(maxAmount, 20e18, "budget ~= partial repay target (clamped to debt)");
        assertGt(sentAmount, 0, "seized something");

        // The physical Step-4 seizure (pullFee → queue) equals sentAmount: no
        // full-collateral pre-send remains.
        uint256 queueSeized;
        uint256 nCalls = ext.callsLength();
        for (uint256 i = 0; i < nCalls; i++) {
            (,, bytes32 asset_, uint256 amt_, address rcpt_) = ext.calls(i);
            if (rcpt_ == address(lqTracker) && asset_ == ATOM) queueSeized += amt_;
        }
        assertEq(queueSeized, sentAmount, "seized collateral == sentAmount");
        assertLt(queueSeized, 100e18, "C3: queue received a bounded slice, not all collateral");
    }

    // =================================================================
    // N1 — liquidation-rework regression suite (2026-08-14)
    //   Fee ramp cap + instant-mode fee reference + gas stipend + chunk
    //   floor + D2 restore factor. Every literal is hand-computed; the
    //   math walk-through sits on each test.
    // =================================================================

    uint256 internal constant FEE_RAMP_CAP = 2e17; // mirrors LiquidationEngine.FEE_RAMP_CAP

    /// @dev floor mul-div, mirrors MembraneMath.mulRatio.
    function _mr(uint256 a, uint256 b, uint256 c) internal pure returns (uint256) {
        return (a * b) / c;
    }

    /// @dev Fresh engine wired with a recording fee-extractor so the caller /
    ///      protocol fee legs surface as pullFee(recipient, amount) tuples.
    ///      protocolFeeRecipient stays unset (fees pool on the engine).
    function _engineWithExtractor() internal returns (LiquidationEngine e, MockFeeExtractor ext) {
        ext = new MockFeeExtractor();
        e = new LiquidationEngine(OWNER, GOV, FIVE_PCT, DELAY, CDT);
        vm.prank(OWNER);
        e.initialize(address(sink), address(da), address(ext), address(lq), address(view_), address(0), address(0));
    }

    /// @dev Sum every caller-fee pullFee leg (recipient == `caller_`) recorded
    ///      on `ext`. Step 9 routes caller fees to `p.caller`; the protocol leg
    ///      and the Step-4 seizure carry other recipients, so this isolates the
    ///      caller fee.
    function _sumCallerFee(MockFeeExtractor ext, address caller_) internal view returns (uint256 total) {
        uint256 n = ext.callsLength();
        for (uint256 i = 0; i < n; i++) {
            (,,, uint256 amt, address rcpt) = ext.calls(i);
            if (rcpt == caller_) total += amt;
        }
    }

    /// @notice N1.1 — the caller-fee ramp is hard-capped at FEE_RAMP_CAP (2e17).
    ///         refLtv = immediate threshold = avgMaxLtv + thrToDelay×avgMaxLtv
    ///         = 5e17 + 1e17×5e17/1e18 = 5.5e17. currentLtv = 9e17 ⇒ raw ramp =
    ///         (0.9−0.55)/0.9 = 0.3889 > 0.2 ⇒ binds. loan 60 < dMin 100 so the
    ///         repay target floors to full debt ⇒ repayValue = 60e18, and the
    ///         caller-fee VALUE == 2e17 × 60e18 / 1e18 = 12e18 (price 1 ⇒
    ///         value == collateral units).
    function test_LE_FeeRampCap_Binds() public {
        (LiquidationEngine e, MockFeeExtractor ext) = _engineWithExtractor();

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(1000e18); // large ⇒ no fee cap, feeColl < posAmount
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);
        view_.setDebt(60e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 9e17, false);
        lq.setReturn(ATOM, 60e18, 60e18);

        vm.prank(address(view_));
        e.liquidate(301, POS_OWNER, LIQUIDATOR);

        uint256 repayValue = 60e18; // creditPrice 1 × repayTarget 60 (repay-all floor)
        uint256 expected = _mr(FEE_RAMP_CAP, repayValue, ONE);
        assertEq(expected, 12e18, "sanity: 2e17 * 60e18 == 12e18");
        assertEq(_sumCallerFee(ext, LIQUIDATOR), expected, "caller fee pinned at ramp cap * repayValue");
    }

    /// @notice N1.2 — instant mode references avgMaxLtv, delayed references the
    ///         immediate threshold, so at the SAME LTV the instant caller fee
    ///         ramps harder. avgMaxLtv=5e17, thrToDelay=1e17 ⇒ delayed refLtv
    ///         = 5.5e17, instant refLtv = 5e17. currentLtv = 6e17 (both ramps
    ///         below the 2e17 cap):
    ///           delayed rate = (0.6−0.55)/0.6 = 0.08333 ⇒ fee 4.999…e18
    ///           instant rate = (0.6−0.50)/0.6 = 0.16666 ⇒ fee 9.999…e18
    function test_LE_InstantMode_FeeReferencesMaxLtv() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(1000e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);
        view_.setDebt(60e18, 1e18, 0);

        (LiquidationEngine eDelayed, MockFeeExtractor extD) = _engineWithExtractor();
        (LiquidationEngine eInstant, MockFeeExtractor extI) = _engineWithExtractor();

        // Flag the instant engine's position while solvent (currentLtv ≤ avgMaxLtv).
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 4e17, false);
        vm.prank(POS_OWNER);
        eInstant.setInstantLiquidationMode(302, true);
        assertTrue(eInstant.instantLiquidationMode(POS_OWNER, 302), "instant flag set");

        // Now drive both into liquidation at the SAME insolvent LTV.
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 6e17, false);
        lq.setReturn(ATOM, 60e18, 60e18);

        vm.prank(address(view_));
        eDelayed.liquidate(302, POS_OWNER, LIQUIDATOR);
        vm.prank(address(view_));
        eInstant.liquidate(302, POS_OWNER, LIQUIDATOR);

        uint256 repayValue = 60e18;
        uint256 delayedRate = _mr(6e17 - 55e16, ONE, 6e17); // (L − immediate threshold)/L
        uint256 instantRate = _mr(6e17 - 5e17, ONE, 6e17); // (L − avgMaxLtv)/L
        uint256 expDelayed = _mr(delayedRate, repayValue, ONE);
        uint256 expInstant = _mr(instantRate, repayValue, ONE);

        uint256 feeDelayed = _sumCallerFee(extD, LIQUIDATOR);
        uint256 feeInstant = _sumCallerFee(extI, LIQUIDATOR);
        assertEq(feeDelayed, expDelayed, "delayed fee references the immediate threshold");
        assertEq(feeInstant, expInstant, "instant fee references avgMaxLtv");
        assertGt(feeInstant, feeDelayed, "instant ramps harder at the same LTV");
        assertEq(feeDelayed, 4999999999999999980, "delayed fee literal");
        assertEq(feeInstant, 9999999999999999960, "instant fee literal");
    }

    /// @notice N1.3 — an instant-mode position on the solvent side of avgMaxLtv
    ///         has no timer lane: liquidate() reverts InstantModeNotLiquidatable,
    ///         whereas the identical fixture in delayed mode arms a timer.
    function test_LE_InstantMode_NeverArmsTimer() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);
        view_.setDebt(50e18, 1e18, 0);
        // currentLtv (4e17) < avgMaxLtv (5e17): solvent side, no liquidation.
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 4e17, false);

        // Delayed control: arms a timer, emits LiquidationTimerStarted.
        (LiquidationEngine eDelayed,) = _engineWithExtractor();
        vm.expectEmit(true, true, false, false, address(eDelayed));
        emit LiquidationEngine.LiquidationTimerStarted(303, POS_OWNER, 0);
        vm.prank(address(view_));
        eDelayed.liquidate(303, POS_OWNER, LIQUIDATOR);
        assertTrue(eDelayed.isTimerActive(303, POS_OWNER), "delayed arms a timer");

        // Instant: flag while solvent, then a solvent-side liquidate() has no
        // timer lane to arm → revert.
        (LiquidationEngine eInstant,) = _engineWithExtractor();
        vm.prank(POS_OWNER);
        eInstant.setInstantLiquidationMode(303, true);
        vm.prank(address(view_));
        vm.expectRevert(LiquidationEngine.InstantModeNotLiquidatable.selector);
        eInstant.liquidate(303, POS_OWNER, LIQUIDATOR);
        assertFalse(eInstant.isTimerActive(303, POS_OWNER), "instant armed no timer");
    }

    /// @notice N1.4 — setInstantLiquidationMode guards: (a) refused while
    ///         currentLtv > avgMaxLtv, (b) refused while a timer is armed,
    ///         (c) succeeds + emits when solvent with no timer.
    function test_LE_SetInstantMode_Guards() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);
        view_.setDebt(50e18, 1e18, 0);

        // (a) currentLtv > avgMaxLtv ⇒ ModeChangeWhileAtRisk.
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 6e17, false);
        vm.prank(POS_OWNER);
        vm.expectRevert(LiquidationEngine.ModeChangeWhileAtRisk.selector);
        engine.setInstantLiquidationMode(401, true);

        // (b) armed timer ⇒ ModeChangeWhileAtRisk. Arm one via a TimerStarted
        //     liquidate (currentLtv ≤ threshold), then attempt the mode change.
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 4e17, false);
        vm.prank(address(view_));
        engine.liquidate(401, POS_OWNER, address(this));
        assertTrue(engine.isTimerActive(401, POS_OWNER), "timer armed");
        vm.prank(POS_OWNER);
        vm.expectRevert(LiquidationEngine.ModeChangeWhileAtRisk.selector);
        engine.setInstantLiquidationMode(401, true);

        // (c) solvent (currentLtv ≤ avgMaxLtv), no timer ⇒ succeeds + emits.
        vm.expectEmit(true, true, false, true, address(engine));
        emit LiquidationEngine.InstantLiquidationModeSet(402, POS_OWNER, true);
        vm.prank(POS_OWNER);
        engine.setInstantLiquidationMode(402, true);
        assertTrue(engine.instantLiquidationMode(POS_OWNER, 402), "flag set");
    }

    /// @notice N1.5a — the gas stipend rides on the caller fee as an equivalent
    ///         rate: at basefee 10 gwei stipend = 20e18 × 10gwei/5gwei = 40e18,
    ///         adding exactly 40e18 of fee VALUE on top of the ramp. Proven as
    ///         the delta between an identical liquidation at basefee 0 vs 10
    ///         gwei (repayValue = 100e18 in both — repay-all floor).
    function test_LE_GasStipend_AddsFortyToFeeValue() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(10000e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);
        view_.setDebt(100e18, 1e18, 0);
        view_.setCollateral(a, n, r, pr, 5e17, 5e17, 1e17, 6e17, false);
        lq.setReturn(ATOM, 100e18, 100e18);

        (LiquidationEngine e0, MockFeeExtractor ext0) = _engineWithExtractor();
        (LiquidationEngine e1, MockFeeExtractor ext1) = _engineWithExtractor();

        vm.fee(0);
        vm.prank(address(view_));
        e0.liquidate(501, POS_OWNER, LIQUIDATOR);
        uint256 fee0 = _sumCallerFee(ext0, LIQUIDATOR);

        vm.fee(10 gwei);
        vm.prank(address(view_));
        e1.liquidate(501, POS_OWNER, LIQUIDATOR);
        uint256 fee1 = _sumCallerFee(ext1, LIQUIDATOR);

        assertEq(fee1 - fee0, 40e18, "stipend adds 40e18 (=20e18 * 10gwei/5gwei) of fee value");
    }

    /// @notice N1.5b — the chunk-to-gas floor: at basefee 10 gwei the effective
    ///         debt minimum is max(liqDebtMinimum 100e18, CHUNK_GAS_MULT 50 ×
    ///         stipend 40e18) = 2000e18. A fixture whose un-floored partial
    ///         (≈192.3e18) is below that floor, with a loan (10000e18) large
    ///         enough that leaving the minimum behind is feasible (loan − 2000
    ///         ≥ 2000), lifts the repay target to exactly 2000e18. Observed as
    ///         debtRepaid through the cascade.
    function test_LE_ChunkGasFloor_LiftsRepayTarget() public {
        assertEq(engine.liqDebtMinimum(), 100e18, "precondition: dMin == 100e18");

        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100000e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);
        view_.setDebt(10000e18, 1e18, 0);
        // avgMaxLtv 51e16 (thr 0) < currentLtv 52e16 ⇒ Immediate; borrow 51e16 so
        // the un-floored partial (≈192.3e18) is a thin sliver, well below 2000e18.
        view_.setCollateral(a, n, r, pr, 51e16, 51e16, 0, 52e16, false);
        lq.setReturn(ATOM, 2000e18, 2000e18);

        vm.fee(10 gwei);
        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(502, POS_OWNER, LIQUIDATOR);

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.last(vm.getRecordedLogs(), address(engine));
        assertEq(e.debtRepaid, 2000e18, "repay target floored to 50 * 40e18 stipend = 2000e18");
    }

    /// @notice N1.6 — D2 restore factor: the partial repay target is
    ///         loan × (L−B) / (L × (1−B)), NOT the old (L−B)/L form. B=0.77,
    ///         L=0.85, loan=1000e18:
    ///           OLD (L−B)/L          = (0.08/0.85)×1000        ≈  94.117e18
    ///           NEW (L−B)/(L×(1−B))  = (0.08/(0.85×0.23))×1000 ≈ 409.207e18
    ///         Observed as debtRepaid; the queue is set to cover the full target.
    function test_LE_D2RestoreFactor_PartialTarget() public {
        bytes32[] memory a = _arrB(ATOM);
        uint256[] memory n = _arrU(100000e18);
        uint256[] memory r = _arrU(1e18);
        uint256[] memory pr = _arrU(1e18);
        view_.setDebt(1000e18, 1e18, 0);
        // avgMaxLtv 8e17 (thr 0) < currentLtv 85e16 ⇒ Immediate; borrow 77e16.
        view_.setCollateral(a, n, r, pr, 8e17, 77e16, 0, 85e16, false);

        uint256 expectedNew = 409207161125319691000; // loan×(L−B)/(L×(1−B))
        uint256 expectedOld = 94117647058823529000; //  loan×(L−B)/L (must NOT match)
        lq.setReturn(ATOM, expectedNew, expectedNew);

        vm.recordLogs();
        vm.prank(address(view_));
        engine.liquidate(601, POS_OWNER, LIQUIDATOR);

        StatsAppendedProbe.Stat memory e = StatsAppendedProbe.last(vm.getRecordedLogs(), address(engine));
        assertEq(e.debtRepaid, expectedNew, "repay target uses the D2 restore factor");
        assertTrue(e.debtRepaid != expectedOld, "NOT the old (L-B)/L form");
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

    function _arrB(bytes32 x) internal pure returns (bytes32[] memory a) {
        a = new bytes32[](1);
        a[0] = x;
    }

    function _arrU(uint256 x) internal pure returns (uint256[] memory a) {
        a = new uint256[](1);
        a[0] = x;
    }
}
