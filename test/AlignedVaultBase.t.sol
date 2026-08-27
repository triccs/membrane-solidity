// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {AlignedVaultBase} from "../contracts/vaults/AlignedVaultBase.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";

// =====================================================================
// Minimal mocks — the base only touches registry.{pointsSystem, bondOf,
// slashOnLoss} and the IPointsAwardable award/loss/sacrifice surface.
// =====================================================================

contract MockToken is ERC20 {
    constructor() ERC20("Mock", "MCK") {}

    function mint(address to, uint256 amt) external {
        _mint(to, amt);
    }
}

contract MockPoints {
    struct Award {
        address who;
        uint256 dollarValue;
        uint256 skinRatioWad;
        uint256 gainRatioWad;
    }

    Award public lastCuratorAward;
    uint256 public curatorAwardCount;
    address public lastAffiliate;
    uint256 public lastAffiliateValue;
    uint256 public affiliateAwardCount;
    address public lastLossCurator;
    uint256 public lastLossRatioWad;
    uint256 public lossReportCount;

    mapping(address => mapping(PointsSystem.Class => uint256)) public sacrificeRatioWad;

    function setSacrifice(address user, PointsSystem.Class c, uint256 wad) external {
        sacrificeRatioWad[user][c] = wad;
    }

    function awardCuratorFee(
        address curator,
        uint256 dollarValue,
        uint256 skinRatioWad,
        uint256 gainRatioWad
    ) external {
        lastCuratorAward = Award(curator, dollarValue, skinRatioWad, gainRatioWad);
        curatorAwardCount++;
    }

    function awardAffiliateFee(address affiliate, uint256 dollarValue, PointsSystem.Class) external {
        lastAffiliate = affiliate;
        lastAffiliateValue = dollarValue;
        affiliateAwardCount++;
    }

    function reportCuratorLoss(address curator, uint256 lossRatioWad) external {
        lastLossCurator = curator;
        lastLossRatioWad = lossRatioWad;
        lossReportCount++;
    }
}

contract MockRegistry {
    address public pointsSystem;
    mapping(address => uint256) public bondOf;
    uint256 public slashCount;
    uint256 public lastSlashRatioWad;

    function setPointsSystem(address ps) external {
        pointsSystem = ps;
    }

    function setBond(address vault, uint256 amt) external {
        bondOf[vault] = amt;
    }

    function slashOnLoss(address, uint256 lossRatioWad) external returns (uint256) {
        slashCount++;
        lastSlashRatioWad = lossRatioWad;
        return 0;
    }
}

// =====================================================================
// MockAlignedVault — the thinnest concrete template over AlignedVaultBase:
// a single `backing` ledger, no venues. `mockEarn`/`mockLose` move the
// underlying to drive gain/loss; `settle` runs a protocol-leg-free settle.
// =====================================================================

contract MockAlignedVault is AlignedVaultBase {
    using SafeERC20 for IERC20;

    uint256 public backing; // the "idle" backing ledger

    error SharesNotTransferable();
    error CuratorFeeTooHigh();
    error NotOwner();
    error NotCurator();

    constructor(address owner_, IERC20 asset_, address registry_)
        AlignedVaultBase(owner_, asset_, "MockAligned", "mALGN", registry_)
    {}

    // ---- base seams ----
    modifier onlyOwner() override {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyCurator() override {
        if (msg.sender != curator && msg.sender != owner) revert NotCurator();
        _;
    }

    function _guardTransfer(address from, address to) internal pure override {
        if (from != address(0) && to != address(0)) revert SharesNotTransferable();
    }

    function approve(address, uint256) public pure override(ERC20, IERC20) returns (bool) {
        revert SharesNotTransferable();
    }

    function transferFrom(address, address, uint256)
        public
        pure
        override(ERC20, IERC20)
        returns (bool)
    {
        revert SharesNotTransferable();
    }

    function _requireFeeWithinCap(uint256 wad) internal pure override {
        if (wad > 1e18) revert CuratorFeeTooHigh();
    }

    function _managedTVL() internal view override returns (uint256) {
        return totalAssets();
    }

    function _creditBacking(uint256 amount) internal override {
        backing += amount;
    }

    function _debitBacking(uint256 amount) internal override {
        backing -= amount;
    }

    function _checkBacking() internal view override {
        require(IERC20(asset()).balanceOf(address(this)) >= backing, "backing");
    }

    function totalAssets() public view override returns (uint256) {
        return backing;
    }

    // ---- ERC4626 plumbing over the backing ledger ----
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal
        override
    {
        super._deposit(caller, receiver, assets, shares);
        backing += assets;
        _baselineAdd(assets);
    }

    function _withdraw(
        address caller,
        address receiver,
        address owner_,
        uint256 assets,
        uint256 shares
    ) internal override {
        backing -= assets;
        _baselineSub(assets);
        super._withdraw(caller, receiver, owner_, assets, shares);
    }

    // ---- test drivers ----
    /// @dev Realized gain: fresh underlying arrives and is booked into backing.
    function mockEarn(uint256 amt) external {
        MockToken(asset()).mint(address(this), amt);
        backing += amt;
    }

    /// @dev Realized loss: underlying leaves and backing drops.
    function mockLose(uint256 amt) external {
        IERC20(asset()).safeTransfer(address(0xdead), amt);
        backing -= amt;
    }

    /// @dev Protocol-leg-free settle: only the family-generic curator leg /
    ///      loss bridge run, exercising the base in isolation.
    function settle() external {
        _applyPendingCuratorFee();
        uint256 ta = _managedTVL();
        if (ta < lastSettledAssets) {
            uint256 floor_ = lossFloorAssets;
            uint256 refAssets =
                floor_ != 0 && floor_ < lastSettledAssets ? floor_ : lastSettledAssets;
            if (ta < refAssets) _handleRealizedLoss(ta, refAssets);
            return;
        }
        uint256 gain = ta - lastSettledAssets;
        if (gain == 0) return;
        uint256 curatorActual = curator == address(0) ? 0 : gain * curatorFeeWad / 1e18;
        if (curatorActual > 0) _settleCuratorLeg(curatorActual, ta, gain);
        lastSettledAssets = _managedTVL();
        delete lossFloorAssets;
    }

    function pokeSkinRatio() external returns (uint256) {
        return _curatorSkinRatioWad(_managedTVL());
    }
}

contract AlignedVaultBaseTest is Test {
    MockToken asset;
    MockRegistry registry;
    MockPoints points;
    MockAlignedVault vault;

    address OWNER = address(0xA11CE);
    address CURATOR = address(0xC0FFEE);
    address AFFILIATE = address(0xAFF11);
    address LP = address(0x1111);

    uint256 constant EPOCH = 30 days;
    uint256 constant VESTING = 3;

    function setUp() public {
        asset = new MockToken();
        registry = new MockRegistry();
        points = new MockPoints();
        registry.setPointsSystem(address(points));

        vault = new MockAlignedVault(OWNER, IERC20(address(asset)), address(registry));

        vm.prank(OWNER);
        vault.setCurator(CURATOR);

        // Fund LP + curator and seed a deposit so totalAssets > 0.
        asset.mint(LP, 1_000_000e18);
        asset.mint(CURATOR, 1_000_000e18);
        vm.startPrank(LP);
        asset.approve(address(vault), type(uint256).max);
        vault.deposit(1000e18, LP);
        vm.stopPrank();
    }

    // 1 — non-transferable shares (guard + approve/transferFrom)
    function test_NonTransferable() public {
        vm.startPrank(LP);
        vm.expectRevert(MockAlignedVault.SharesNotTransferable.selector);
        vault.transfer(CURATOR, 1);
        vm.expectRevert(MockAlignedVault.SharesNotTransferable.selector);
        vault.approve(CURATOR, 1);
        vm.stopPrank();
    }

    // 2 — role auth via the virtual modifiers
    function test_RoleAuth() public {
        vm.expectRevert(MockAlignedVault.NotOwner.selector);
        vm.prank(LP);
        vault.setCurator(LP);

        vm.expectRevert(MockAlignedVault.NotCurator.selector);
        vm.prank(LP);
        vault.declareCuratorFee(1e17);
    }

    // 3 — fee-cap guard routed through the base seam
    function test_FeeCapGuard() public {
        vm.prank(CURATOR);
        vm.expectRevert(MockAlignedVault.CuratorFeeTooHigh.selector);
        vault.declareCuratorFee(1e18 + 1);

        vm.prank(CURATOR);
        vm.expectRevert(MockAlignedVault.CuratorFeeTooHigh.selector);
        vault.setCuratorAffiliate(AFFILIATE, 1e18 + 1);
    }

    // 4 — curator fee: decrease immediate, increase gated
    function test_CuratorFee_GatedIncrease_ImmediateDecrease() public {
        vm.prank(CURATOR);
        vault.declareCuratorFee(2e17); // from 0 → increase → pending
        assertEq(vault.curatorFeeWad(), 0);

        vault.applyCuratorFee(); // not matured
        assertEq(vault.curatorFeeWad(), 0);

        vm.warp(block.timestamp + 7 days);
        vault.applyCuratorFee();
        assertEq(vault.curatorFeeWad(), 2e17);

        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17); // decrease → immediate
        assertEq(vault.curatorFeeWad(), 1e17);
    }

    // 5 — wash-skin: a just-arrived own-share deposit counts for ~nothing;
    //     a full-window-aged balance counts fully.
    function test_Skin_WashVsAged() public {
        vm.startPrank(CURATOR);
        asset.approve(address(vault), type(uint256).max);
        vault.deposit(1000e18, CURATOR); // curator now holds shares
        vm.stopPrank();

        uint256 washRatio = vault.pokeSkinRatio();
        assertLt(washRatio, 1e15, "wash skin should count ~0");

        vm.warp(block.timestamp + SKIN_WINDOW());
        uint256 agedRatio = vault.pokeSkinRatio();
        assertGt(agedRatio, 1e17, "aged skin should count");
    }

    // 6 — registry bond counts toward skin
    function test_Skin_BondCounts() public {
        registry.setBond(address(vault), 500e18);
        // No curator shares; skin is entirely the bond over managed TVL (1000).
        uint256 ratio = vault.pokeSkinRatio();
        assertApproxEqRel(ratio, 5e17, 1e16); // ~0.5 WAD
    }

    // 7 — settle: curator leg buffered (G), honest skin+gain passed to award
    function test_Settle_BuffersCuratorLeg_AndAwards() public {
        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17); // 10%; from 0 is an increase
        vm.warp(block.timestamp + 7 days);
        vault.applyCuratorFee();

        vault.mockEarn(200e18); // realized gain
        vault.settle();

        // curator leg = 10% of 200 = 20, buffered (not paid)
        assertEq(vault.feeBufferLedger(), 20e18);
        assertEq(vault.currentFeeEpoch(), 0);
        assertEq(points.curatorAwardCount(), 1);
        (address who, uint256 dv, uint256 skin, uint256 gainR) = points.lastCuratorAward();
        assertEq(who, CURATOR);
        assertEq(dv, 20e18); // gross of sacrifice, scale=1 (18 decimals)
        assertEq(skin, 0); // no bond, no curator shares
        // gain ratio = gain / ta = 200 / 1200
        assertApproxEqRel(gainR, uint256(200e18) * 1e18 / 1200e18, 1e12);
    }

    // 8 — affiliate leg pays immediately, buffer holds only the curator leg
    function test_Settle_AffiliateLegPaysImmediately() public {
        vm.startPrank(CURATOR);
        vault.declareCuratorFee(1e17);
        vault.setCuratorAffiliate(AFFILIATE, 5e17); // 50% of the curator leg
        vm.stopPrank();
        vm.warp(block.timestamp + 7 days);
        vault.applyCuratorFee();

        uint256 affBefore = asset.balanceOf(AFFILIATE);
        vault.mockEarn(200e18);
        vault.settle();

        // curator leg 20 → 10 affiliate (paid now) + 10 curator (buffered)
        assertEq(asset.balanceOf(AFFILIATE) - affBefore, 10e18);
        assertEq(vault.feeBufferLedger(), 10e18);
        assertEq(points.affiliateAwardCount(), 1);
        assertEq(points.lastAffiliate(), AFFILIATE);
    }

    // 9 — fee-first-loss buffer vests only after VESTING_EPOCHS
    function test_Buffer_VestingWithdrawal() public {
        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17);
        vm.warp(block.timestamp + 7 days);
        vault.applyCuratorFee();
        vault.mockEarn(200e18);
        vault.settle(); // buffers 20 at epoch 0

        vm.prank(CURATOR);
        uint256 early = vault.withdrawBufferedFees(100);
        assertEq(early, 0, "nothing vested yet");

        vm.warp(block.timestamp + VESTING * EPOCH);
        uint256 curBefore = asset.balanceOf(CURATOR);
        vm.prank(CURATOR);
        uint256 paid = vault.withdrawBufferedFees(100);
        assertEq(paid, 20e18);
        assertEq(asset.balanceOf(CURATOR) - curBefore, 20e18);
        assertEq(vault.feeBufferLedger(), 0);
    }

    // 10 — loss bridge: buffer absorbs first, points+bond slashed, no double-report
    function test_LossBridge_BufferFirst_NoDoubleReport() public {
        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17);
        vm.warp(block.timestamp + 7 days);
        vault.applyCuratorFee();
        vault.mockEarn(200e18);
        vault.settle(); // buffer = 20, lastSettled = 1180 (20 moved to buffer)

        assertEq(vault.feeBufferLedger(), 20e18);
        uint256 backingBefore = vault.backing();

        vault.mockLose(100e18); // realized loss below the HWM
        vault.settle();

        // buffer absorbed first (20), crediting backing; remainder is user loss
        assertEq(vault.feeBufferLedger(), 0, "buffer drained first");
        assertEq(vault.backing(), backingBefore - 100e18 + 20e18, "20 absorbed into backing");
        assertEq(points.lossReportCount(), 1);
        assertEq(registry.slashCount(), 1);
        assertGt(vault.lossFloorAssets(), 0);

        // a second settle at the SAME depth must not re-report / re-slash
        vault.settle();
        assertEq(points.lossReportCount(), 1, "no double report");
        assertEq(registry.slashCount(), 1, "no double slash");
    }

    // 11 — sacrifice toggle reduces the payout but the award rides the gross leg
    function test_Sacrifice_ReducesPayout_GrossAward() public {
        points.setSacrifice(CURATOR, PointsSystem.Class.RiskManager, 5e17); // 50% sacrifice
        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17);
        vm.warp(block.timestamp + 7 days);
        vault.applyCuratorFee();

        vault.mockEarn(200e18);
        vault.settle();

        // leg = 20; payout = 20 * (1 - 0.5) = 10 buffered; award value = gross 20
        assertEq(vault.feeBufferLedger(), 10e18);
        (, uint256 dv,,) = points.lastCuratorAward();
        assertEq(dv, 20e18, "award on gross leg");
    }

    function SKIN_WINDOW() internal pure returns (uint256) {
        return VESTING * EPOCH;
    }
}
