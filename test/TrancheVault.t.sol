// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {TrancheVault} from "../contracts/vaults/TrancheVault.sol";
import {TrancheVaultFactory} from "../contracts/TrancheVaultFactory.sol";
import {TrancheShareHistory} from "../contracts/vaults/TrancheShareHistory.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";

// =====================================================================
// Mocks — the vault touches registry.{pointsSystem,bondOf,slashOnLoss}, the
// IPointsAwardable award/loss/sacrifice + epoch-claim + setSacrifice surface,
// and the Transmuter tranche lifecycle (enter / exit / requestTrancheUpdate /
// previewSettledBalance). MockTransmuter mirrors the REAL single-token rebasing
// semantics: rho = total_staked/vault_token_supply, appreciation via addRevenue
// (staked up, supply flat), waterfall loss via haircut (staked down in place).
// =====================================================================

contract MockToken is ERC20 {
    constructor(string memory n) ERC20(n, n) {}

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

    MockToken public immutable mbrn;

    Award public lastCuratorAward;
    uint256 public curatorAwardCount;
    address public lastAffiliate;
    uint256 public lastAffiliateValue;
    uint256 public affiliateAwardCount;
    address public lastLossCurator;
    uint256 public lastLossRatioWad;
    uint256 public lossReportCount;

    mapping(address => mapping(PointsSystem.Class => uint256)) public sacrificeRatioWad;
    mapping(uint256 => uint256) public claimableByEpoch; // Lender-class MBRN

    error NothingToClaim();

    constructor(MockToken mbrn_) {
        mbrn = mbrn_;
    }

    /// @dev The REAL 2-arg setSacrifice: msg.sender-keyed, self-service. The
    ///      vault calls this to elect the vault-as-depositor's Lender-r.
    function setSacrifice(PointsSystem.Class c, uint256 wad) external {
        sacrificeRatioWad[msg.sender][c] = wad;
    }

    /// @dev Test driver: set an arbitrary actor's ratio (e.g. the curator's
    ///      RiskManager fee-sacrifice toggle).
    function setSacrificeFor(address user, PointsSystem.Class c, uint256 wad) external {
        sacrificeRatioWad[user][c] = wad;
    }

    function setClaimable(uint256 epoch, uint256 amount) external {
        claimableByEpoch[epoch] = amount;
    }

    function awardCuratorFee(address curator, uint256 dollarValue, uint256 skinRatioWad, uint256 gainRatioWad)
        external
    {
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

    /// @dev Mirrors PointsSystem.claim: mints to msg.sender, one-shot, reverts
    ///      NothingToClaim on zero weight.
    function claim(uint256 epoch, PointsSystem.Class class_) external returns (uint256 amount) {
        require(class_ == PointsSystem.Class.Lender, "class");
        amount = claimableByEpoch[epoch];
        if (amount == 0) revert NothingToClaim();
        claimableByEpoch[epoch] = 0;
        mbrn.mint(msg.sender, amount);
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

/// @dev Single-token rebasing tranche mock (CDT in / CDT out). rho =
///      staked/supply; appreciation bumps `staked`, loss haircuts it in place.
contract MockTransmuter {
    using SafeERC20 for IERC20;

    enum WithdrawAs {
        PROPORTIONAL,
        CDT,
        PAIRED
    }

    MockToken public immutable cdt;

    mapping(address => mapping(bytes32 => mapping(bool => uint256))) public userVt;
    mapping(bytes32 => mapping(bool => uint256)) public supply;
    mapping(bytes32 => mapping(bool => uint256)) public staked;

    error NotIntentOwner();
    error TitheDebtOnRemove();

    constructor(MockToken cdt_) {
        cdt = cdt_;
    }

    // ---- test drivers ----
    function addRevenue(bytes32 asset, bool junior, uint256 amount) external {
        staked[asset][junior] += amount;
        cdt.mint(address(this), amount); // revenue is really held
    }

    function haircut(bytes32 asset, bool junior, uint256 loss) external {
        uint256 s = staked[asset][junior];
        staked[asset][junior] = loss >= s ? 0 : s - loss;
    }

    // ---- depositor lifecycle ----
    function enterVault(
        address recipient,
        uint256 fundsCdt,
        uint256, // fundsPaired
        bytes32[] calldata assets,
        bool[] calldata junior,
        uint256[] calldata amounts,
        bytes32 // affiliate
    ) external {
        cdt.transferFrom(msg.sender, address(this), fundsCdt);
        for (uint256 i = 0; i < assets.length; i++) {
            uint256 st = staked[assets[i]][junior[i]];
            uint256 sup = supply[assets[i]][junior[i]];
            uint256 shares = st == 0 || sup == 0 ? amounts[i] : amounts[i] * sup / st;
            userVt[recipient][assets[i]][junior[i]] += shares;
            supply[assets[i]][junior[i]] = sup + shares;
            staked[assets[i]][junior[i]] = st + amounts[i];
        }
    }

    function exitVault(
        address effectiveUser,
        address recipient,
        bytes32[] calldata assets,
        bool[] calldata junior,
        uint256[] calldata vt,
        WithdrawAs
    ) external {
        require(effectiveUser == msg.sender, "auth");
        for (uint256 i = 0; i < assets.length; i++) {
            uint256 sup = supply[assets[i]][junior[i]];
            require(vt[i] <= userVt[effectiveUser][assets[i]][junior[i]], "bal");
            uint256 st = staked[assets[i]][junior[i]];
            uint256 stake = sup == 0 ? 0 : vt[i] * st / sup;
            userVt[effectiveUser][assets[i]][junior[i]] -= vt[i];
            supply[assets[i]][junior[i]] = sup - vt[i];
            staked[assets[i]][junior[i]] = st - stake;
            if (stake > 0) cdt.transfer(recipient, stake);
        }
    }

    // R40 fix: a tranche move is a delayed intent applied BY VALUE. The mock
    // models the delay, the owner-only execution and the value move; the
    // real-Transmuter path is driven in test/TrancheMove.t.sol (§7.2).
    struct Move {
        address owner;
        bytes32 fa;
        bool fj;
        bytes32 ta;
        bool tj;
        uint256 vt;
        uint256 unlock;
    }

    uint256 public constant SWITCHING_PERIOD = 7 days;
    uint256 public nextId = 1;
    mapping(uint256 => Move) public moves;

    function requestTrancheUpdate(bytes32 fa, bool fj, bytes32 ta, bool tj, uint256 vt)
        external
        returns (uint256 id)
    {
        require(vt <= userVt[msg.sender][fa][fj], "bal");
        id = nextId++;
        moves[id] = Move(msg.sender, fa, fj, ta, tj, vt, block.timestamp + SWITCHING_PERIOD);
    }

    function executeSwitch(uint256 id) external {
        Move memory m = moves[id];
        if (m.owner != msg.sender) revert NotIntentOwner();
        require(block.timestamp >= m.unlock, "not ready");
        delete moves[id];
        uint256 sup = supply[m.fa][m.fj];
        uint256 st = staked[m.fa][m.fj];
        uint256 value = sup == 0 ? 0 : m.vt * st / sup;
        userVt[m.owner][m.fa][m.fj] -= m.vt;
        supply[m.fa][m.fj] = sup - m.vt;
        staked[m.fa][m.fj] = st - value;
        uint256 tSup = supply[m.ta][m.tj];
        uint256 tSt = staked[m.ta][m.tj];
        uint256 minted = tSup == 0 ? value : value * tSup / tSt;
        userVt[m.owner][m.ta][m.tj] += minted;
        supply[m.ta][m.tj] = tSup + minted;
        staked[m.ta][m.tj] = tSt + value;
    }

    function cancelSwitch(uint256 id) external {
        if (moves[id].owner != msg.sender) revert NotIntentOwner();
        delete moves[id];
    }

    function userTranches(address user, bytes32 asset, bool junior) external view returns (uint256) {
        return userVt[user][asset][junior];
    }

    function previewSettledBalance(address user, bytes32 asset, bool junior)
        external
        view
        returns (uint256 vtBalance, uint256 stakeValue, uint256 pendingBurnVt)
    {
        vtBalance = userVt[user][asset][junior];
        uint256 sup = supply[asset][junior];
        stakeValue = sup == 0 ? 0 : vtBalance * staked[asset][junior] / sup;
        pendingBurnVt = 0;
    }
}

contract MockPrimaryFactory {
    function isFactoryVault(address) external pure returns (bool) {
        return false;
    }
}

// =====================================================================
// Suite
// =====================================================================

contract TrancheVaultTest is Test {
    MockToken cdt;
    MockToken mbrn;
    MockRegistry registry;
    MockPoints points;
    MockTransmuter tm;
    TrancheVault vault;

    address OWNER = address(0xA11CE);
    address CURATOR = address(0xC0FFEE);
    address AFFILIATE = address(0xAFF11);
    address LP = address(0x1111);
    address LP2 = address(0x2222);
    address STRANGER = address(0xBAD);

    bytes32 constant ASSET = bytes32("wstETH");

    uint256 constant WAD = 1e18;
    uint256 constant EPOCH = 30 days;
    uint256 constant VESTING = 3;

    function setUp() public {
        cdt = new MockToken("CDT");
        mbrn = new MockToken("MBRN");
        registry = new MockRegistry();
        points = new MockPoints(mbrn);
        registry.setPointsSystem(address(points));
        tm = new MockTransmuter(cdt);

        vault = new TrancheVault(
            TrancheVault.CoreParams({
                owner: OWNER,
                cdt: address(cdt),
                name: "Tranche CDT",
                symbol: "tCDT",
                registry: address(registry),
                transmuter: address(tm),
                mbrn: address(mbrn),
                trancheAsset: ASSET
            })
        );
        vm.prank(OWNER);
        vault.setCurator(CURATOR);

        cdt.mint(LP, 1_000_000e18);
        cdt.mint(LP2, 1_000_000e18);
        vm.startPrank(LP);
        cdt.approve(address(vault), type(uint256).max);
        vault.deposit(1000e18, LP);
        vm.stopPrank();
        vm.prank(LP2);
        cdt.approve(address(vault), type(uint256).max);
    }

    // ---- helpers ----
    function _setFee(uint256 feeWad) internal {
        vm.prank(CURATOR);
        vault.declareCuratorFee(feeWad);
        vm.warp(block.timestamp + 7 days);
        vault.applyCuratorFee();
    }

    // =================================================================
    // 1-3: 4626 basics, auth, transferability
    // =================================================================

    function test_DepositWithdraw_RoundTrip() public {
        // Deposit auto-entered the senior tranche: idle is ~0, position holds it.
        assertEq(vault.idleLedger(), 0, "deposit entered senior");
        assertApproxEqAbs(vault.totalAssets(), 1000e18, 1, "TVL = position");
        assertApproxEqAbs(vault.seniorPosition(), 1000e18, 1);

        // Withdraw must GATHER from the senior tranche (exercises _gatherCdt).
        vm.prank(LP);
        vault.withdraw(400e18, LP, LP);
        assertApproxEqAbs(vault.totalAssets(), 600e18, 2);
        assertEq(cdt.balanceOf(LP), 1_000_000e18 - 600e18);
    }

    function test_NonTransferable() public {
        vm.startPrank(LP);
        vm.expectRevert(TrancheVault.SharesNotTransferable.selector);
        vault.transfer(CURATOR, 1);
        vm.expectRevert(TrancheVault.SharesNotTransferable.selector);
        vault.approve(CURATOR, 1);
        vm.expectRevert(TrancheVault.SharesNotTransferable.selector);
        vault.transferFrom(LP, CURATOR, 1);
        vm.stopPrank();
    }

    function test_CuratorOps_CuratorOnly() public {
        vm.startPrank(LP);
        vm.expectRevert(TrancheVault.NotCurator.selector);
        vault.moveToJunior(1);
        vm.expectRevert(TrancheVault.NotCurator.selector);
        vault.moveToSenior(1);
        vm.expectRevert(TrancheVault.NotCurator.selector);
        vault.executeMove(1);
        vm.expectRevert(TrancheVault.NotCurator.selector);
        vault.cancelMove(1);
        vm.expectRevert(TrancheVault.NotCurator.selector);
        vault.setVaultSacrifice(1e17);
        vm.expectRevert(TrancheVault.NotCurator.selector);
        vault.withdrawBufferedFees(0);
        vm.stopPrank();
    }

    // =================================================================
    // 4-6: managedTVL (tithe-quoted) + reshuffle
    // =================================================================

    function test_Deposit_EntersSenior_TVLNeutral() public {
        assertApproxEqAbs(tm.userTranches(address(vault), ASSET, false), 1000e18, 1);
        assertEq(tm.userTranches(address(vault), ASSET, true), 0);
        assertApproxEqAbs(vault.totalAssets(), 1000e18, 1);
    }

    function test_ManagedTVL_AppreciationAndLoss() public {
        tm.addRevenue(ASSET, false, 100e18); // +10% share rate
        assertApproxEqAbs(vault.totalAssets(), 1100e18, 1, "appreciation via rho");
        tm.haircut(ASSET, false, 200e18); // waterfall haircut
        assertApproxEqAbs(vault.totalAssets(), 900e18, 1, "loss via staked haircut");
    }

    /// @dev R40: request, wait the switching period, execute (curator).
    function _moveNow(bool toJunior, uint256 vt) internal {
        vm.prank(CURATOR);
        uint256 id = toJunior ? vault.moveToJunior(vt) : vault.moveToSenior(vt);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.prank(CURATOR);
        vault.executeMove(id);
    }

    function test_Reshuffle_JuniorSenior_TVLNeutral() public {
        uint256 seniorShares = tm.userTranches(address(vault), ASSET, false);
        vm.prank(CURATOR);
        uint256 id = vault.moveToJunior(seniorShares / 2);
        // R40: nothing moves at request time, and not before the wait.
        assertEq(vault.juniorPosition(), 0, "no instant move");
        vm.warp(vm.getBlockTimestamp() + 7 days - 1);
        vm.prank(CURATOR);
        vm.expectRevert(bytes("not ready"));
        vault.executeMove(id);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(CURATOR);
        vault.executeMove(id);
        assertApproxEqAbs(vault.juniorPosition(), 500e18, 2);
        assertApproxEqAbs(vault.seniorPosition(), 500e18, 2);
        assertApproxEqAbs(vault.totalAssets(), 1000e18, 2, "reshuffle is TVL-neutral");

        // move back
        uint256 juniorShares = tm.userTranches(address(vault), ASSET, true);
        _moveNow(false, juniorShares);
        assertApproxEqAbs(vault.seniorPosition(), 1000e18, 3);
        assertEq(vault.juniorPosition(), 0);
    }

    function test_Reshuffle_InsufficientShares() public {
        uint256 seniorShares = tm.userTranches(address(vault), ASSET, false);
        vm.prank(CURATOR);
        vm.expectRevert(
            abi.encodeWithSelector(
                TrancheVault.InsufficientTrancheShares.selector, false, seniorShares + 1, seniorShares
            )
        );
        vault.moveToJunior(seniorShares + 1);
    }

    // =================================================================
    // 7-10: realized loss -> base bridge (buffer first-loss + forfeiture + slash)
    // =================================================================

    function test_Loss_BridgeFires_NoDoubleReport() public {
        tm.haircut(ASSET, false, 60e18); // ta 940
        vault.settle();

        assertEq(points.lossReportCount(), 1);
        assertEq(registry.slashCount(), 1);
        assertApproxEqRel(points.lastLossRatioWad(), uint256(60e18) * WAD / 1000e18, 1e12);
        assertEq(registry.lastSlashRatioWad(), points.lastLossRatioWad());
        assertEq(points.lastLossCurator(), CURATOR);
        assertGt(vault.lossFloorAssets(), 0);

        vault.settle(); // same depth: no re-report
        assertEq(points.lossReportCount(), 1, "no double report");
        assertEq(registry.slashCount(), 1, "no double slash");
    }

    function test_Loss_DeeperLossReportsDelta() public {
        tm.haircut(ASSET, false, 60e18);
        vault.settle();
        tm.haircut(ASSET, false, 60e18); // ta 880
        vault.settle();
        assertEq(points.lossReportCount(), 2);
        assertApproxEqRel(points.lastLossRatioWad(), uint256(60e18) * WAD / 940e18, 1e12);
    }

    function test_Loss_DepositAfterLoss_NoPhantomReport() public {
        tm.haircut(ASSET, false, 60e18);
        vault.settle();
        assertEq(points.lossReportCount(), 1);

        vm.prank(LP2);
        vault.deposit(500e18, LP2); // baseline + floor shift in lockstep
        vault.settle();
        assertEq(points.lossReportCount(), 1, "principal move is not a loss");
        assertEq(registry.slashCount(), 1);
    }

    function test_Loss_BufferFirstLossAbsorbs() public {
        // KEY DIFFERENCE FROM DiscoVault: the base CDT fee buffer genuinely
        // first-loss absorbs here (loss denom == buffer denom == CDT).
        _setFee(1e17); // 10%
        tm.addRevenue(ASSET, false, 100e18); // gain 100
        vault.settle(); // buffers 10 CDT curator fee
        assertEq(vault.feeBufferLedger(), 10e18, "curator leg buffered in CDT");

        uint256 idleBefore = vault.idleLedger();
        tm.haircut(ASSET, false, 6e18); // small realized loss
        vault.settle();
        assertEq(points.lossReportCount(), 1);
        // The buffer absorbed the loss into backing (drawn down), NOT vest-only.
        assertLt(vault.feeBufferLedger(), 10e18, "buffer drawn on first-loss");
        assertEq(vault.idleLedger(), idleBefore + 6e18, "absorbed into idle backing");
    }

    // =================================================================
    // 11-15: gain settle — curator fee, affiliate, sacrifice, skin, no-gain
    // =================================================================

    function test_Settle_GainCuratorFeeBuffered() public {
        _setFee(1e17);
        tm.addRevenue(ASSET, false, 100e18);
        vault.settle();
        assertApproxEqAbs(vault.feeBufferLedger(), 10e18, 1, "curator leg buffered");
        // depositor remainder (90) stays in backing (share price)
        assertApproxEqAbs(vault.totalAssets(), 1090e18, 2);
    }

    function test_Settle_AffiliateLeg() public {
        _setFee(1e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 5e17); // 50% of the curator leg
        tm.addRevenue(ASSET, false, 100e18);
        vault.settle();

        assertApproxEqAbs(cdt.balanceOf(AFFILIATE), 5e18, 1, "affiliate paid immediately");
        assertApproxEqAbs(vault.feeBufferLedger(), 5e18, 1, "curator net buffered");
        assertEq(points.affiliateAwardCount(), 1);
        assertEq(points.lastAffiliate(), AFFILIATE);
        assertApproxEqAbs(points.lastAffiliateValue(), 5e18, 1, "gross affiliate cut");
    }

    function test_Settle_SacrificeFoldsBack() public {
        _setFee(1e17);
        // The curator's OWN RiskManager fee-sacrifice toggle (distinct from the
        // vault-as-depositor Lender-r).
        points.setSacrificeFor(CURATOR, PointsSystem.Class.RiskManager, 5e17); // 50%
        tm.addRevenue(ASSET, false, 100e18);
        vault.settle();

        assertApproxEqAbs(vault.feeBufferLedger(), 5e18, 1, "half the fee sacrificed");
        (, uint256 dv,,) = points.lastCuratorAward();
        assertApproxEqAbs(dv, 10e18, 1, "award rides the gross leg");
        // sacrificed half stays in backing, boosting depositors
        assertApproxEqAbs(vault.totalAssets(), 1095e18, 2);
    }

    function test_Settle_AwardHonestSkinAndGain() public {
        _setFee(1e17);
        registry.setBond(address(vault), 100e18);
        tm.addRevenue(ASSET, false, 100e18);
        vault.settle();

        (address who, uint256 dv, uint256 skin, uint256 gainR) = points.lastCuratorAward();
        assertEq(who, CURATOR);
        assertApproxEqAbs(dv, 10e18, 1);
        // skin = bond / managedTVL = 100 / 1100 (no curator shares)
        assertApproxEqRel(skin, uint256(100e18) * WAD / 1100e18, 1e12);
        // gainRatio = gain / managed TVL = 100 / 1100
        assertApproxEqRel(gainR, uint256(100e18) * WAD / 1100e18, 1e12);
    }

    function test_Settle_NoGain_NoFee_RetiresFloor() public {
        // put a loss floor down first
        tm.haircut(ASSET, false, 60e18);
        vault.settle();
        assertGt(vault.lossFloorAssets(), 0);

        // recover above HWM: gain settle with no fee (curator fee 0) retires it
        tm.addRevenue(ASSET, false, 200e18); // back above 1000
        vault.settle();
        assertEq(vault.lossFloorAssets(), 0, "recovery retires the floor");
        assertEq(vault.feeBufferLedger(), 0, "no fee declared");
    }

    function test_FeeBuffer_VestsAfterEpochs() public {
        _setFee(1e17);
        tm.addRevenue(ASSET, false, 100e18);
        vault.settle();
        assertApproxEqAbs(vault.feeBufferLedger(), 10e18, 1);

        vm.prank(CURATOR);
        uint256 early = vault.withdrawBufferedFees(100);
        assertEq(early, 0, "nothing vested yet");

        skip(VESTING * EPOCH);
        vm.prank(CURATOR);
        uint256 paid = vault.withdrawBufferedFees(100);
        assertApproxEqAbs(paid, 10e18, 1);
        assertApproxEqAbs(cdt.balanceOf(CURATOR), 10e18, 1);
        assertEq(vault.feeBufferLedger(), 0);
    }

    function test_FeeDeclare_GateAndCap() public {
        vm.prank(CURATOR);
        vault.declareCuratorFee(2e17);
        assertEq(vault.curatorFeeWad(), 0, "increase is gated");
        vm.warp(block.timestamp + 7 days);
        vault.applyCuratorFee();
        assertEq(vault.curatorFeeWad(), 2e17);

        vm.prank(CURATOR);
        vm.expectRevert(TrancheVault.CuratorFeeTooHigh.selector);
        vault.declareCuratorFee(WAD + 1);
    }

    // =================================================================
    // 16: sacrifice-r curator op (vault-as-depositor Lender election)
    // =================================================================

    function test_SetVaultSacrifice_CuratorOp() public {
        vm.prank(CURATOR);
        vault.setVaultSacrifice(3e17);
        // The election is keyed to the VAULT address, Class.Lender (the tithe
        // knob), NOT the curator and NOT RiskManager.
        assertEq(points.sacrificeRatioWad(address(vault), PointsSystem.Class.Lender), 3e17);
        assertEq(points.sacrificeRatioWad(CURATOR, PointsSystem.Class.Lender), 0);
        assertEq(points.sacrificeRatioWad(address(vault), PointsSystem.Class.RiskManager), 0);
    }

    // =================================================================
    // 17: maxWithdraw senior-bounded (junior not instant)
    // =================================================================

    function test_MaxWithdraw_SeniorBounded() public {
        uint256 seniorShares = tm.userTranches(address(vault), ASSET, false);
        _moveNow(true, seniorShares * 6 / 10); // 60% to junior (illiquid)

        // Only idle + senior counts as instant liquidity.
        assertApproxEqAbs(vault.maxWithdraw(LP), 400e18, 3);
        vm.prank(LP);
        vm.expectRevert(); // OZ ERC4626ExceededMaxWithdraw
        vault.withdraw(500e18, LP, LP);
        vm.prank(LP);
        vault.withdraw(390e18, LP, LP); // within senior liquidity
    }

    // =================================================================
    // 18-22: Lender-points pass-through (MBRN)
    // =================================================================

    function test_Points_ClaimAndCollect_ProRata() public {
        vm.prank(LP2);
        vault.deposit(3000e18, LP2); // LP 1000 : LP2 3000

        points.setClaimable(7, 40e18);
        uint256[] memory epochs = new uint256[](1);
        epochs[0] = 7;
        uint256 total = vault.claimLenderPoints(epochs);
        assertEq(total, 40e18);
        assertEq(vault.undistributedLenderMbrn(), 40e18);

        vm.prank(LP);
        uint256 m1 = vault.collect();
        vm.prank(LP2);
        uint256 m2 = vault.collect();
        assertApproxEqAbs(m1, 10e18, 1e6);
        assertApproxEqAbs(m2, 30e18, 1e6);
    }

    function test_Points_WashProof_LateDepositorGetsNothing() public {
        points.setClaimable(3, 40e18);
        uint256[] memory epochs = new uint256[](1);
        epochs[0] = 3;
        vault.claimLenderPoints(epochs);

        vm.prank(LP2);
        vault.deposit(4000e18, LP2); // AFTER the claim
        vm.prank(LP2);
        uint256 m2 = vault.collect();
        assertEq(m2, 0, "late depositor gets nothing");
        vm.prank(LP);
        uint256 m1 = vault.collect();
        assertApproxEqAbs(m1, 40e18, 1e6);
    }

    function test_Points_LateCollect_AfterFullExit() public {
        points.setClaimable(3, 40e18);
        uint256[] memory epochs = new uint256[](1);
        epochs[0] = 3;
        vault.claimLenderPoints(epochs);

        vm.startPrank(LP);
        vault.redeem(vault.maxRedeem(LP), LP, LP); // exit settles accruals
        uint256 m1 = vault.collect();
        vm.stopPrank();
        assertApproxEqAbs(m1, 40e18, 1e6, "burn settles pending first");
    }

    function test_Points_SameTokenDiscipline() public {
        // MBRN pot + donations are excluded from the CDT share price / loss bridge.
        uint256 taBefore = vault.totalAssets();
        points.setClaimable(2, 25e18);
        uint256[] memory epochs = new uint256[](1);
        epochs[0] = 2;
        vault.claimLenderPoints(epochs);
        assertApproxEqAbs(vault.totalAssets(), taBefore, 1, "MBRN pot excluded from TVL");

        mbrn.mint(address(vault), 777e18); // donation
        cdt.mint(address(vault), 333e18); // CDT donation (surplus, inert)
        assertApproxEqAbs(vault.totalAssets(), taBefore, 1, "donations inert");

        vault.settle();
        assertEq(points.lossReportCount(), 0, "no phantom loss from donations");

        vm.prank(LP);
        uint256 m1 = vault.collect();
        assertApproxEqAbs(m1, 25e18, 1e6);
    }

    function test_Points_SkipsEmptyEpochs_NoSharesGuard() public {
        points.setClaimable(5, 10e18);
        uint256[] memory epochs = new uint256[](3);
        epochs[0] = 4;
        epochs[1] = 5;
        epochs[2] = 6;
        uint256 total = vault.claimLenderPoints(epochs);
        assertEq(total, 10e18);

        TrancheVault empty = new TrancheVault(
            TrancheVault.CoreParams({
                owner: OWNER,
                cdt: address(cdt),
                name: "e",
                symbol: "e",
                registry: address(registry),
                transmuter: address(tm),
                mbrn: address(mbrn),
                trancheAsset: ASSET
            })
        );
        vm.expectRevert(TrancheVault.NoShares.selector);
        empty.claimLenderPoints(epochs);
    }

    // =================================================================
    // 23: redemption self-classification
    // =================================================================

    function test_RedemptionIncapable() public view {
        assertFalse(vault.redemptionCapable());
    }
}

// =====================================================================
// Factory + real CuratorRegistry multi-factory listing
// =====================================================================

contract TrancheVaultFactoryTest is Test {
    MockToken cdt;
    MockToken mbrn;
    MockTransmuter tm;
    TrancheVaultFactory factory;
    CuratorRegistry registry;
    MockPrimaryFactory primary;

    address OWNER = address(0xA11CE);
    address GOV = address(0x60);
    address ALICE = address(0xA11);
    address BOB = address(0xB0B);

    bytes32 constant ASSET = bytes32("wstETH");

    function setUp() public {
        cdt = new MockToken("CDT");
        mbrn = new MockToken("MBRN");
        tm = new MockTransmuter(cdt);
        factory = new TrancheVaultFactory(address(new TrancheShareHistory()));
        primary = new MockPrimaryFactory();

        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        vm.prank(OWNER);
        registry.initialize(address(0xD15), address(primary), address(0), address(0xA110C));
    }

    function _params() internal view returns (TrancheVault.CoreParams memory) {
        return TrancheVault.CoreParams({
            owner: OWNER,
            cdt: address(cdt),
            name: "Tranche CDT",
            symbol: "tCDT",
            registry: address(registry),
            transmuter: address(tm),
            mbrn: address(mbrn),
            trancheAsset: ASSET
        });
    }

    function test_CreateAndPredict() public {
        TrancheVault.CoreParams memory p = _params();
        address predicted = factory.predictTrancheVault(p, bytes32("s1"));
        address vault = factory.createTrancheVault(p, bytes32("s1"));
        assertEq(vault, predicted);
        assertTrue(factory.isTrancheVault(vault));
        assertTrue(factory.isFactoryVault(vault));
        assertEq(factory.allVaultsLength(), 1);
        assertEq(IERC4626(vault).asset(), address(cdt));
        address history = factory.shareHistoryOf(vault);
        assertEq(history, factory.predictShareHistory(vault));
        assertEq(TrancheVault(vault).shareHistory(), history);
        assertEq(TrancheShareHistory(history).vault(), vault);
    }

    function test_Registry_MultiFactoryListing() public {
        address vault = factory.createTrancheVault(_params(), bytes32("s1"));

        // Not recognized by the primary factory -> unlistable...
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotFactoryVault.selector, vault));
        registry.list(vault);

        // ...until the TrancheVaultFactory is approved (launch-window owner op).
        vm.prank(OWNER);
        registry.addFactory(address(factory));
        registry.list(vault);
        assertTrue(registry.isListed(vault));

        // CDT vault self-classifies redemption-INCAPABLE: the engine walk skips it.
        assertFalse(registry.redemptionExposed(vault), "engine walk must skip CDT vaults");
    }

    function test_WrapperShareHistorySameBlockFullExitAndRetention() public {
        vm.warp(10 days);
        TrancheVault vault = TrancheVault(factory.createTrancheVault(_params(), bytes32("history")));
        TrancheShareHistory history = TrancheShareHistory(vault.shareHistory());

        cdt.mint(ALICE, 150e18);
        cdt.mint(BOB, 50e18);
        vm.startPrank(ALICE);
        cdt.approve(address(vault), 150e18);
        vault.deposit(100e18, ALICE);
        vault.deposit(50e18, ALICE);
        vm.stopPrank();
        vm.startPrank(BOB);
        cdt.approve(address(vault), 50e18);
        vault.deposit(50e18, BOB);
        vm.stopPrank();

        uint256 aliceShares = vault.balanceOf(ALICE);
        uint256 bobShares = vault.balanceOf(BOB);
        uint256 start = 10 days;
        assertEq(history.userCheckpointCount(ALICE), 1, "same-block top-ups coalesce");
        assertEq(history.totalCheckpointCount(), 1, "same-block deposits coalesce globally");

        vm.warp(start + 5);
        vm.prank(ALICE);
        vault.redeem(aliceShares, ALICE, ALICE);
        assertEq(history.userShares(ALICE), 0);
        assertEq(history.totalShares(), bobShares);
        assertEq(history.userShareSeconds(ALICE, start, block.timestamp), aliceShares * 5);

        vm.warp(start + 9);
        assertEq(
            history.userShareSeconds(ALICE, start, block.timestamp),
            aliceShares * 5,
            "full exit retains prior wrapper ownership"
        );
        assertEq(history.userShareSeconds(BOB, start, block.timestamp), bobShares * 9);
        assertEq(history.totalShareSeconds(start, block.timestamp), (aliceShares + bobShares) * 5 + bobShares * 4);
    }

    function test_WrapperShareHistoryCannotBeRebound() public {
        TrancheVault vault = TrancheVault(factory.createTrancheVault(_params(), bytes32("history-auth")));
        address original = vault.shareHistory();

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(TrancheVault.NotFactory.selector, ALICE));
        vault.setShareHistory(original);
        assertEq(vault.shareHistory(), original);
    }
}
