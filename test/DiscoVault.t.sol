// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {DiscoVault} from "../contracts/vaults/DiscoVault.sol";
import {DiscoVaultFactory} from "../contracts/DiscoVaultFactory.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";

// =====================================================================
// Mocks — the vault touches registry.{pointsSystem,bondOf,slashOnLoss},
// the IPointsAwardable award/loss/sacrifice + epoch-claim surface, and the
// LtvDisco depositor lifecycle (submit / two-step unstake / revenue claim /
// loss-index views). MockDisco mirrors the REAL LtvDisco semantics the
// vault depends on: 1/(1-idx) entry mint, permissionless completeUnstake,
// expired-request GC that moves nothing, request-time revenue auto-claim.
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

    function setSacrifice(address user, PointsSystem.Class c, uint256 wad) external {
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

    /// @dev Mirrors PointsSystem.claim: mints to msg.sender, one-shot,
    ///      reverts NothingToClaim on zero weight.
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

contract MockDisco {
    using SafeERC20 for IERC20;

    // struct layouts EXACTLY mirror LtvDisco's so the public-mapping
    // auto-getters match the vault's ILtvDiscoBacking tuple order.
    struct BackingDeposit {
        address user;
        address depositor;
        address revenueDestination;
        uint256 vaultTokens;
        uint256 lastClaimedAt;
        uint256 startTime;
        bool exists;
    }

    struct UnstakeRequest {
        bytes32 depositKey;
        address user;
        uint256 vaultTokens;
        uint256 createdAt;
        uint256 unlockTime;
        uint256 expireTime;
        bool active;
    }

    uint256 public constant COOLDOWN = 14 days;
    uint256 public constant WINDOW = 2 days;
    uint256 internal constant WAD = 1e18;

    IERC20 public immutable mbrn;
    MockToken public immutable cdt;

    mapping(bytes32 => BackingDeposit) public backingDeposits;
    mapping(bytes32 => UnstakeRequest) public unstakeRequests;
    mapping(bytes32 => uint256) public depositLossIndex;
    /// @dev Q83: the real LtvDisco records the exact MBRN a completed unstake
    ///      paid; the vault books a third-party completion from it.
    mapping(bytes32 => uint256) public completedUnstakePayout;
    mapping(address => mapping(bytes32 => uint256)) public vtOf; // (user, asset)
    mapping(address => mapping(bytes32 => uint256)) public claimableCdt;
    uint256 public nextId;
    uint256 public moveCount;

    constructor(IERC20 mbrn_, MockToken cdt_) {
        mbrn = mbrn_;
        cdt = cdt_;
    }

    // ---- test drivers ----
    function setLossIndex(bytes32 asset, uint256 idx) external {
        depositLossIndex[asset] = idx;
    }

    function setClaimable(address user, bytes32 asset, uint256 amount) external {
        claimableCdt[user][asset] += amount;
        cdt.mint(address(this), amount);
    }

    // ---- depositor lifecycle (real semantics) ----
    function submitDeposit(bytes32 asset, uint256, uint256 amount, address user, address revenueDestination)
        external
        returns (bytes32 key)
    {
        address owner_ = user == address(0) ? msg.sender : user;
        uint256 idx = depositLossIndex[asset];
        uint256 vt = idx == 0 ? amount : amount * WAD / (WAD - idx);
        key = keccak256(abi.encode(asset, owner_, ++nextId));
        backingDeposits[key] = BackingDeposit(owner_, msg.sender, revenueDestination, vt, block.timestamp, block.timestamp, true);
        vtOf[owner_][asset] += vt;
        assetOf[key] = asset;
        mbrn.safeTransferFrom(msg.sender, address(this), amount);
    }

    mapping(bytes32 => bytes32) public assetOf;

    function requestUnstake(bytes32 depositKey, uint256 vtAmount) external returns (bytes32 requestKey) {
        BackingDeposit storage d = backingDeposits[depositKey];
        require(d.exists && d.user == msg.sender, "auth");
        // request-time revenue auto-claim (LTVP-Mn-01 mirror)
        _claim(d.user, assetOf[depositKey]);
        requestKey = keccak256(abi.encode("unstake", depositKey, msg.sender, block.timestamp));
        unstakeRequests[requestKey] = UnstakeRequest(
            depositKey, msg.sender, vtAmount, block.timestamp, block.timestamp + COOLDOWN, block.timestamp + COOLDOWN + WINDOW, true
        );
    }

    function completeUnstake(bytes32 requestKey) external {
        UnstakeRequest storage r = unstakeRequests[requestKey];
        require(r.active, "missing");
        require(block.timestamp >= r.unlockTime && block.timestamp <= r.expireTime, "window");
        BackingDeposit storage d = backingDeposits[r.depositKey];
        bytes32 asset = assetOf[r.depositKey];
        uint256 burn = r.vaultTokens > d.vaultTokens ? d.vaultTokens : r.vaultTokens;
        uint256 payout = burn * (WAD - depositLossIndex[asset]) / WAD;
        d.vaultTokens -= burn;
        vtOf[d.user][asset] -= burn;
        address user = r.user;
        delete unstakeRequests[requestKey];
        completedUnstakePayout[requestKey] = payout;
        if (payout > 0) mbrn.safeTransfer(user, payout);
    }

    function restake(bytes32 requestKey) external {
        UnstakeRequest storage r = unstakeRequests[requestKey];
        require(r.active && r.user == msg.sender, "missing/auth");
        delete unstakeRequests[requestKey];
    }

    /// @dev Real `pruneExpiredUnstakes` semantics: expired rows are DELETED
    ///      without any payout or VT burn.
    function pruneExpiredUnstake(bytes32 requestKey) external {
        UnstakeRequest storage r = unstakeRequests[requestKey];
        require(r.active && block.timestamp > r.expireTime, "not expired");
        delete unstakeRequests[requestKey];
    }

    function claimRevenueForUser(address user, bytes32 asset) external returns (uint256 paid) {
        return _claim(user, asset);
    }

    function _claim(address user, bytes32 asset) internal returns (uint256 paid) {
        paid = claimableCdt[user][asset];
        if (paid == 0) return 0;
        claimableCdt[user][asset] = 0;
        cdt.transfer(user, paid);
    }

    function moveDeposit(bytes32 depositKey, uint256, bool) external {
        require(backingDeposits[depositKey].user == msg.sender, "auth");
        moveCount++;
    }

    function requestLowerLTVMove(bytes32 depositKey, bytes32, uint256, uint256, uint256)
        external
        returns (uint256)
    {
        require(backingDeposits[depositKey].user == msg.sender, "auth");
        moveCount++;
        return 1;
    }

    function cancelLowerLTVMove(uint256) external {
        moveCount++;
    }

    function userBalanceOf(address user, bytes32 asset) external view returns (uint256) {
        return vtOf[user][asset] * (WAD - depositLossIndex[asset]) / WAD;
    }
}

/// @dev Primary factory stand-in for the real-registry listing test: never
///      recognizes anything (all recognition flows through the approved
///      DiscoVaultFactory).
contract MockPrimaryFactory {
    function isFactoryVault(address) external pure returns (bool) {
        return false;
    }
}

// =====================================================================
// Suite
// =====================================================================

contract DiscoVaultTest is Test {
    MockToken mbrn;
    MockToken cdtTok;
    MockRegistry registry;
    MockPoints points;
    MockDisco disco;
    DiscoVault vault;

    address OWNER = address(0xA11CE);
    address CURATOR = address(0xC0FFEE);
    address AFFILIATE = address(0xAFF11);
    address LP = address(0x1111);
    address LP2 = address(0x2222);
    address GRIEFER = address(0xBAD);

    bytes32 constant DENOM = bytes32("wstETH");
    bytes32 constant DENOM2 = bytes32("weETH");

    uint256 constant WAD = 1e18;
    uint256 constant EPOCH = 30 days;
    uint256 constant VESTING = 3;

    function setUp() public {
        mbrn = new MockToken("MBRN");
        cdtTok = new MockToken("CDT");
        registry = new MockRegistry();
        points = new MockPoints(mbrn);
        registry.setPointsSystem(address(points));
        disco = new MockDisco(IERC20(address(mbrn)), cdtTok);

        vault = new DiscoVault(
            DiscoVault.CoreParams({
                owner: OWNER,
                mbrn: address(mbrn),
                name: "Disco MBRN",
                symbol: "dMBRN",
                registry: address(registry),
                disco: address(disco),
                cdt: address(cdtTok)
            })
        );
        vm.prank(OWNER);
        vault.setCurator(CURATOR);

        mbrn.mint(LP, 1_000_000e18);
        mbrn.mint(LP2, 1_000_000e18);
        vm.startPrank(LP);
        mbrn.approve(address(vault), type(uint256).max);
        vault.deposit(1000e18, LP);
        vm.stopPrank();
        vm.prank(LP2);
        mbrn.approve(address(vault), type(uint256).max);
    }

    // ---- helpers ----

    function _setFee(uint256 feeWad) internal {
        vm.prank(CURATOR);
        vault.declareCuratorFee(feeWad);
        vm.warp(block.timestamp + 7 days);
        vault.applyCuratorFee();
    }

    function _open(bytes32 denom, uint256 amount) internal returns (bytes32 key) {
        vm.prank(CURATOR);
        key = vault.openBacking(denom, 3, amount);
    }

    // =================================================================
    // 1-3: 4626 basics, auth, transferability
    // =================================================================

    function test_DepositWithdraw_RoundTrip() public {
        assertEq(vault.totalAssets(), 1000e18);
        assertEq(vault.idleLedger(), 1000e18);
        vm.prank(LP);
        vault.withdraw(400e18, LP, LP);
        assertEq(vault.totalAssets(), 600e18);
        assertEq(mbrn.balanceOf(LP), 1_000_000e18 - 600e18);
    }

    function test_NonTransferable() public {
        vm.startPrank(LP);
        vm.expectRevert(DiscoVault.SharesNotTransferable.selector);
        vault.transfer(CURATOR, 1);
        vm.expectRevert(DiscoVault.SharesNotTransferable.selector);
        vault.approve(CURATOR, 1);
        vm.expectRevert(DiscoVault.SharesNotTransferable.selector);
        vault.transferFrom(LP, CURATOR, 1);
        vm.stopPrank();
    }

    function test_BackingOps_CuratorOnly() public {
        vm.startPrank(LP);
        vm.expectRevert(DiscoVault.NotCurator.selector);
        vault.openBacking(DENOM, 3, 100e18);
        vm.expectRevert(DiscoVault.NotCurator.selector);
        vault.requestBackingWithdraw(DENOM, bytes32(0), 1);
        vm.expectRevert(DiscoVault.NotCurator.selector);
        vault.cancelBackingWithdraw(bytes32(0));
        vm.expectRevert(DiscoVault.NotCurator.selector);
        vault.withdrawBufferedCdtFees(0);
        vm.expectRevert(DiscoVault.NotCurator.selector);
        vault.moveBackingSlot(bytes32(0), 1);
        vm.stopPrank();
    }

    // =================================================================
    // 4-6: openBacking + managedTVL
    // =================================================================

    function test_OpenBacking_TVLNeutral() public {
        bytes32 key = _open(DENOM, 600e18);
        assertEq(vault.idleLedger(), 400e18);
        assertEq(disco.userBalanceOf(address(vault), DENOM), 600e18);
        assertEq(vault.totalAssets(), 1000e18, "idle->book is principal-neutral");
        (address user,,,,,, bool exists) = disco.backingDeposits(key);
        assertEq(user, address(vault));
        assertTrue(exists);
    }

    function test_OpenBacking_InsufficientIdle() public {
        vm.prank(CURATOR);
        vm.expectRevert(abi.encodeWithSelector(DiscoVault.InsufficientIdle.selector, 1001e18, 1000e18));
        vault.openBacking(DENOM, 3, 1001e18);
    }

    function test_ManagedTVL_LossAdjusted() public {
        _open(DENOM, 600e18);
        disco.setLossIndex(DENOM, 1e17); // 10% haircut
        assertEq(vault.totalAssets(), 400e18 + 540e18, "book = vt x (1 - idx)");
    }

    function test_OpenBacking_DenomCap() public {
        for (uint256 i = 0; i < 10; i++) {
            _open(bytes32(uint256(i + 1)), 10e18);
        }
        vm.prank(CURATOR);
        vm.expectRevert(DiscoVault.TooManyDenoms.selector);
        vault.openBacking(bytes32(uint256(99)), 3, 10e18);
    }

    // =================================================================
    // 7-9: realized loss -> base bridge (forfeiture + bond slash)
    // =================================================================

    function test_Loss_BridgeFires_NoDoubleReport() public {
        _open(DENOM, 600e18);
        disco.setLossIndex(DENOM, 1e17); // book 540, ta 940
        vault.settleLoss();

        assertEq(points.lossReportCount(), 1);
        assertEq(registry.slashCount(), 1);
        // lossRatio = 60 / 1000
        assertEq(points.lastLossRatioWad(), uint256(60e18) * WAD / 1000e18);
        assertEq(registry.lastSlashRatioWad(), points.lastLossRatioWad());
        assertEq(points.lastLossCurator(), CURATOR);
        assertGt(vault.lossFloorAssets(), 0);

        vault.settleLoss(); // same depth: no re-report
        assertEq(points.lossReportCount(), 1, "no double report");
        assertEq(registry.slashCount(), 1, "no double slash");
    }

    function test_Loss_DeeperLossReportsDelta() public {
        _open(DENOM, 600e18);
        disco.setLossIndex(DENOM, 1e17);
        vault.settleLoss();
        disco.setLossIndex(DENOM, 2e17); // book 480, ta 880
        vault.settleLoss();
        assertEq(points.lossReportCount(), 2);
        // second report: new loss 60 against ref = floor (940)
        assertEq(points.lastLossRatioWad(), uint256(60e18) * WAD / 940e18);
    }

    function test_Loss_DepositAfterLoss_NoPhantomReport() public {
        _open(DENOM, 600e18);
        disco.setLossIndex(DENOM, 1e17);
        vault.settleLoss();
        assertEq(points.lossReportCount(), 1);

        vm.prank(LP2);
        vault.deposit(500e18, LP2); // baseline + floor shift in lockstep
        vault.settleLoss();
        assertEq(points.lossReportCount(), 1, "principal move is not a loss");
        assertEq(registry.slashCount(), 1);
    }

    // =================================================================
    // 10-13: two-step unstake incl. front-run + pruned-expired
    // =================================================================

    function test_Unstake_HappyPath() public {
        bytes32 key = _open(DENOM, 600e18);
        vm.prank(CURATOR);
        bytes32 rk = vault.requestBackingWithdraw(DENOM, key, 300e18);
        assertEq(vault.totalAssets(), 1000e18, "request is TVL-neutral");
        assertEq(vault.pendingUnstakeCount(), 1);

        skip(14 days + 1);
        uint256 credited = vault.syncBackingWithdraw(rk);
        assertEq(credited, 300e18);
        assertEq(vault.idleLedger(), 700e18);
        assertEq(vault.totalAssets(), 1000e18);
        assertEq(vault.pendingUnstakeCount(), 0);
    }

    function test_Unstake_FrontRunCompletion_NoPhantomLoss() public {
        bytes32 key = _open(DENOM, 600e18);
        vm.prank(CURATOR);
        bytes32 rk = vault.requestBackingWithdraw(DENOM, key, 300e18);
        skip(14 days + 1);

        // A third party completes the vault's unstake directly on disco:
        // MBRN lands in the vault untracked.
        vm.prank(GRIEFER);
        disco.completeUnstake(rk);
        assertEq(vault.idleLedger(), 400e18, "idle not yet credited");
        assertEq(vault.totalAssets(), 1000e18, "estimator carries the proceeds");

        // The griefer cannot force a phantom loss through the bridge.
        vault.settleLoss();
        assertEq(points.lossReportCount(), 0, "no phantom loss");
        assertEq(registry.slashCount(), 0);

        uint256 credited = vault.syncBackingWithdraw(rk);
        assertEq(credited, 300e18);
        assertEq(vault.idleLedger(), 700e18);
        assertEq(vault.totalAssets(), 1000e18);
    }

    function test_Unstake_PrunedExpired_NothingCredited() public {
        bytes32 key = _open(DENOM, 600e18);
        vm.prank(CURATOR);
        bytes32 rk = vault.requestBackingWithdraw(DENOM, key, 300e18);

        skip(14 days + 2 days + 1); // past the execution window
        disco.pruneExpiredUnstake(rk); // GC: row deleted, VT untouched

        assertEq(vault.totalAssets(), 1000e18, "VT still live in the book");
        uint256 credited = vault.syncBackingWithdraw(rk);
        assertEq(credited, 0, "pruned row moved nothing");
        assertEq(vault.idleLedger(), 400e18);
        assertEq(vault.pendingUnstakeCount(), 0);

        // Curator can re-request the same deposit afterwards.
        vm.prank(CURATOR);
        vault.requestBackingWithdraw(DENOM, key, 300e18);
    }

    function test_Unstake_CancelRestakes() public {
        bytes32 key = _open(DENOM, 600e18);
        vm.prank(CURATOR);
        bytes32 rk = vault.requestBackingWithdraw(DENOM, key, 300e18);
        vm.prank(CURATOR);
        vault.cancelBackingWithdraw(rk);
        assertEq(vault.pendingUnstakeCount(), 0);
        assertEq(vault.totalAssets(), 1000e18);
        // one-pending-per-key guard released
        vm.prank(CURATOR);
        vault.requestBackingWithdraw(DENOM, key, 100e18);
    }

    function test_Unstake_OnePendingPerDepositKey() public {
        bytes32 key = _open(DENOM, 600e18);
        vm.startPrank(CURATOR);
        vault.requestBackingWithdraw(DENOM, key, 100e18);
        vm.expectRevert(abi.encodeWithSelector(DiscoVault.PendingUnstakeExists.selector, key));
        vault.requestBackingWithdraw(DENOM, key, 100e18);
        vm.stopPrank();
    }

    // =================================================================
    // 14: withdrawals idle-bounded (14d cooldown reality)
    // =================================================================

    function test_MaxWithdraw_IdleBounded() public {
        _open(DENOM, 600e18);
        assertEq(vault.maxWithdraw(LP), 400e18);
        vm.prank(LP);
        vm.expectRevert(); // OZ ERC4626ExceededMaxWithdraw
        vault.withdraw(500e18, LP, LP);
        vm.prank(LP);
        vault.withdraw(400e18, LP, LP); // exactly idle is fine
        assertEq(vault.idleLedger(), 0);
    }

    // =================================================================
    // 15-19: CDT revenue leg — split, buffer, sacrifice, award honesty
    // =================================================================

    function test_Revenue_SplitAndDividends() public {
        _setFee(1e17); // 10%
        _open(DENOM, 600e18);
        disco.setClaimable(address(vault), DENOM, 100e18);

        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = DENOM;
        uint256 processed = vault.claimRevenue(denoms);
        assertEq(processed, 100e18);

        assertEq(vault.cdtFeeBufferLedger(), 10e18, "curator leg buffered");
        assertEq(vault.undistributedCdt(), 90e18, "depositor remainder");

        // Single LP collects ~all of it.
        vm.prank(LP);
        (, uint256 cdtOut) = vault.collect();
        assertApproxEqAbs(cdtOut, 90e18, 1e6); // virtual-share rounding dust
        assertApproxEqAbs(cdtTok.balanceOf(LP), 90e18, 1e6);
    }

    function test_Revenue_AffiliateLeg() public {
        _setFee(1e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(AFFILIATE, 5e17); // 50% of the curator leg
        _open(DENOM, 600e18);
        disco.setClaimable(address(vault), DENOM, 100e18);

        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = DENOM;
        vault.claimRevenue(denoms);

        assertEq(cdtTok.balanceOf(AFFILIATE), 5e18, "affiliate paid immediately");
        assertEq(vault.cdtFeeBufferLedger(), 5e18, "curator net buffered");
        assertEq(points.affiliateAwardCount(), 1);
        assertEq(points.lastAffiliate(), AFFILIATE);
        assertEq(points.lastAffiliateValue(), 5e18, "gross affiliate cut");
    }

    function test_Revenue_SacrificeFoldsBackToDepositors() public {
        _setFee(1e17);
        points.setSacrifice(CURATOR, PointsSystem.Class.RiskManager, 5e17); // 50%
        _open(DENOM, 600e18);
        disco.setClaimable(address(vault), DENOM, 100e18);

        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = DENOM;
        vault.claimRevenue(denoms);

        assertEq(vault.cdtFeeBufferLedger(), 5e18, "half the fee sacrificed");
        assertEq(vault.undistributedCdt(), 95e18, "sacrifice boosts depositors");
        (, uint256 dv,,) = points.lastCuratorAward();
        assertEq(dv, 10e18, "award rides the gross leg");
    }

    function test_Revenue_CodelessPoints_ZeroFeeStillSettles() public {
        address ghost = address(0xC0DE1E55);
        assertEq(ghost.code.length, 0, "fixture must be code-less");
        registry.setPointsSystem(ghost);
        _open(DENOM, 600e18);
        disco.setClaimable(address(vault), DENOM, 100e18);

        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = DENOM;
        assertEq(vault.claimRevenue(denoms), 100e18, "zero fee never consults points");
        assertEq(vault.undistributedCdt(), 100e18, "all revenue reaches depositors");
    }

    function test_Revenue_CodelessPoints_PositiveFeeFailsClosedBeforeSettlement() public {
        _setFee(1e17);
        address ghost = address(0xC0DE1E55);
        assertEq(ghost.code.length, 0, "fixture must be code-less");
        registry.setPointsSystem(ghost);
        _open(DENOM, 600e18);
        disco.setClaimable(address(vault), DENOM, 100e18);

        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = DENOM;
        vm.expectRevert(
            abi.encodeWithSelector(bytes4(keccak256("MissingContractCode(address)")), ghost)
        );
        vault.claimRevenue(denoms);
        assertEq(vault.cdtFeeBufferLedger(), 0, "no partial curator settlement");
        assertEq(vault.undistributedCdt(), 0, "no unsacrificed depositor credit");
    }

    function test_Revenue_AwardHonestSkinAndGain() public {
        _setFee(1e17);
        registry.setBond(address(vault), 100e18);
        _open(DENOM, 600e18);
        disco.setClaimable(address(vault), DENOM, 100e18);

        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = DENOM;
        vault.claimRevenue(denoms);

        (address who, uint256 dv, uint256 skin, uint256 gainR) = points.lastCuratorAward();
        assertEq(who, CURATOR);
        assertEq(dv, 10e18);
        // skin = bond / managedTVL = 100 / 1000 (no curator shares)
        assertApproxEqRel(skin, 1e17, 1e12);
        // gainRatio = claimed CDT / managed MBRN TVL = 100 / 1000
        assertApproxEqRel(gainR, 1e17, 1e12);
    }

    function test_Revenue_ExternalClaimPickedUpByProcess() public {
        _setFee(1e17);
        bytes32 key = _open(DENOM, 600e18);
        disco.setClaimable(address(vault), DENOM, 40e18);

        // Anyone triggers the disco-side claim for the vault: CDT arrives
        // untracked (also happens on requestUnstake's auto-claim).
        vm.prank(GRIEFER);
        disco.claimRevenueForUser(address(vault), DENOM);
        assertEq(cdtTok.balanceOf(address(vault)), 40e18);
        assertEq(vault.undistributedCdt(), 0);

        vault.processRevenue();
        assertEq(vault.cdtFeeBufferLedger(), 4e18);
        assertEq(vault.undistributedCdt(), 36e18);

        // request-time auto-claim flows the same way
        disco.setClaimable(address(vault), DENOM, 10e18);
        vm.prank(CURATOR);
        vault.requestBackingWithdraw(DENOM, key, 100e18);
        vault.processRevenue();
        assertEq(vault.cdtFeeBufferLedger(), 5e18);
    }

    function test_CdtBuffer_VestsAfterEpochs() public {
        _setFee(1e17);
        _open(DENOM, 600e18);
        disco.setClaimable(address(vault), DENOM, 100e18);
        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = DENOM;
        vault.claimRevenue(denoms);
        assertEq(vault.cdtFeeBufferLedger(), 10e18);

        vm.prank(CURATOR);
        uint256 early = vault.withdrawBufferedCdtFees(100);
        assertEq(early, 0, "nothing vested yet");

        skip(VESTING * EPOCH);
        vm.prank(CURATOR);
        uint256 paid = vault.withdrawBufferedCdtFees(100);
        assertEq(paid, 10e18);
        assertEq(cdtTok.balanceOf(CURATOR), 10e18);
        assertEq(vault.cdtFeeBufferLedger(), 0);
    }

    function test_CdtBuffer_DoesNotAbsorbMbrnLoss() public {
        // FLAGGED CHOICE: the CDT buffer is VEST-ONLY. An MBRN principal
        // loss runs the bridge but leaves the CDT buffer untouched (no
        // CDT->MBRN venue exists to express first-loss absorption).
        _setFee(1e17);
        _open(DENOM, 600e18);
        disco.setClaimable(address(vault), DENOM, 100e18);
        bytes32[] memory denoms = new bytes32[](1);
        denoms[0] = DENOM;
        vault.claimRevenue(denoms);
        assertEq(vault.cdtFeeBufferLedger(), 10e18);

        disco.setLossIndex(DENOM, 1e17);
        vault.settleLoss();
        assertEq(points.lossReportCount(), 1);
        assertEq(vault.cdtFeeBufferLedger(), 10e18, "CDT buffer only vests");
        assertEq(vault.feeBufferLedger(), 0, "base MBRN buffer empty by construction");
    }

    // =================================================================
    // 20-24: Lender-points pass-through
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
        (uint256 m1,) = vault.collect();
        vm.prank(LP2);
        (uint256 m2,) = vault.collect();
        assertApproxEqAbs(m1, 10e18, 1e6);
        assertApproxEqAbs(m2, 30e18, 1e6);
    }

    function test_Points_WashProof_LateDepositorGetsNothing() public {
        points.setClaimable(3, 40e18);
        uint256[] memory epochs = new uint256[](1);
        epochs[0] = 3;
        vault.claimLenderPoints(epochs);

        // LP2 deposits AFTER the claim: the mint settles at the post-claim
        // accumulator, so LP2 captures none of it.
        vm.prank(LP2);
        vault.deposit(4000e18, LP2);
        vm.prank(LP2);
        (uint256 m2,) = vault.collect();
        assertEq(m2, 0, "late depositor gets nothing");
        vm.prank(LP);
        (uint256 m1,) = vault.collect();
        assertApproxEqAbs(m1, 40e18, 1e6);
    }

    function test_Points_LateCollect_AfterFullExit() public {
        points.setClaimable(3, 40e18);
        uint256[] memory epochs = new uint256[](1);
        epochs[0] = 3;
        vault.claimLenderPoints(epochs);

        vm.startPrank(LP);
        vault.redeem(vault.balanceOf(LP), LP, LP); // full exit settles accruals
        (uint256 m1,) = vault.collect();
        vm.stopPrank();
        assertApproxEqAbs(m1, 40e18, 1e6, "burn settles pending first");
    }

    function test_Points_SameTokenDiscipline() public {
        // The pass-through pot and donations are MBRN — the vault asset.
        // Neither may touch the share price or the loss bridge.
        uint256 taBefore = vault.totalAssets();
        points.setClaimable(2, 25e18);
        uint256[] memory epochs = new uint256[](1);
        epochs[0] = 2;
        vault.claimLenderPoints(epochs);
        assertEq(vault.totalAssets(), taBefore, "points pot excluded from TVL");

        mbrn.mint(address(vault), 777e18); // donation
        assertEq(vault.totalAssets(), taBefore, "donations inert");

        vault.settleLoss();
        assertEq(points.lossReportCount(), 0);

        // And the pot is actually paid out, not lendable into idle.
        vm.prank(LP);
        (uint256 m1,) = vault.collect();
        assertApproxEqAbs(m1, 25e18, 1e6);
    }

    function test_Points_SkipsEmptyEpochs_NoSharesGuard() public {
        // empty epochs are skipped best-effort
        points.setClaimable(5, 10e18);
        uint256[] memory epochs = new uint256[](3);
        epochs[0] = 4;
        epochs[1] = 5;
        epochs[2] = 6;
        uint256 total = vault.claimLenderPoints(epochs);
        assertEq(total, 10e18);

        // zero-supply guard (fresh vault)
        DiscoVault empty = new DiscoVault(
            DiscoVault.CoreParams({
                owner: OWNER,
                mbrn: address(mbrn),
                name: "e",
                symbol: "e",
                registry: address(registry),
                disco: address(disco),
                cdt: address(cdtTok)
            })
        );
        vm.expectRevert(DiscoVault.NoShares.selector);
        empty.claimLenderPoints(epochs);
        vm.expectRevert(DiscoVault.NoShares.selector);
        empty.processRevenue();
    }

    // =================================================================
    // 25: curator fee declare flow (inherited base, sanity on this template)
    // =================================================================

    function test_FeeDeclare_GateAndCap() public {
        vm.prank(CURATOR);
        vault.declareCuratorFee(2e17);
        assertEq(vault.curatorFeeWad(), 0, "increase is gated");
        vm.warp(block.timestamp + 7 days);
        vault.applyCuratorFee();
        assertEq(vault.curatorFeeWad(), 2e17);

        vm.prank(CURATOR);
        vm.expectRevert(DiscoVault.CuratorFeeTooHigh.selector);
        vault.declareCuratorFee(WAD + 1);
    }

    // =================================================================
    // 26: slot-placement wrappers route with curator auth
    // =================================================================

    function test_SlotMoves_RouteThroughDisco() public {
        bytes32 key = _open(DENOM, 600e18);
        vm.startPrank(CURATOR);
        vault.moveBackingSlot(key, 5);
        vault.requestBackingSlotLower(key, DENOM, 5, 2, 100e18);
        vault.cancelBackingSlotLower(1);
        vm.stopPrank();
        assertEq(disco.moveCount(), 3);
    }

    // =================================================================
    // 27: pruneDenom hygiene
    // =================================================================

    function test_PruneDenom_OnlyWhenEmpty() public {
        bytes32 key = _open(DENOM, 600e18);
        vm.prank(CURATOR);
        vm.expectRevert(abi.encodeWithSelector(DiscoVault.DenomNotEmpty.selector, DENOM));
        vault.pruneDenom(DENOM);

        vm.prank(CURATOR);
        bytes32 rk = vault.requestBackingWithdraw(DENOM, key, 600e18);
        skip(14 days + 1);
        vault.syncBackingWithdraw(rk);

        vm.prank(CURATOR);
        vault.pruneDenom(DENOM);
        assertEq(vault.backedDenomsLength(), 0);
        assertEq(vault.totalAssets(), 1000e18);
    }
}

// =====================================================================
// Factory + real CuratorRegistry multi-factory listing
// =====================================================================

contract DiscoVaultFactoryTest is Test {
    MockToken mbrn;
    MockToken cdtTok;
    MockDisco disco;
    DiscoVaultFactory factory;
    CuratorRegistry registry;
    MockPrimaryFactory primary;

    address OWNER = address(0xA11CE);
    address GOV = address(0x60);

    function setUp() public {
        mbrn = new MockToken("MBRN");
        cdtTok = new MockToken("CDT");
        disco = new MockDisco(IERC20(address(mbrn)), cdtTok);
        factory = new DiscoVaultFactory();
        primary = new MockPrimaryFactory();

        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdtTok)));
        vm.prank(OWNER);
        registry.initialize(address(0xD15), address(primary), address(0), address(0xA110C));
    }

    function _params() internal view returns (DiscoVault.CoreParams memory) {
        return DiscoVault.CoreParams({
            owner: OWNER,
            mbrn: address(mbrn),
            name: "Disco MBRN",
            symbol: "dMBRN",
            registry: address(registry),
            disco: address(disco),
            cdt: address(cdtTok)
        });
    }

    function test_CreateAndPredict() public {
        DiscoVault.CoreParams memory p = _params();
        address predicted = factory.predictDiscoVault(p, bytes32("s1"));
        address vault = factory.createDiscoVault(p, bytes32("s1"));
        assertEq(vault, predicted);
        assertTrue(factory.isDiscoVault(vault));
        assertTrue(factory.isFactoryVault(vault));
        assertEq(factory.allVaultsLength(), 1);
        assertEq(IERC4626(vault).asset(), address(mbrn));
    }

    function test_Registry_MultiFactoryListing() public {
        address vault = factory.createDiscoVault(_params(), bytes32("s1"));

        // Not recognized by the primary factory -> unlistable...
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.NotFactoryVault.selector, vault));
        registry.list(vault);

        // ...until the DiscoVaultFactory is approved (launch-window owner op).
        vm.prank(OWNER);
        registry.addFactory(address(factory));
        registry.list(vault);
        assertTrue(registry.isListed(vault));

        // MBRN vault self-classifies redemption-INCAPABLE: the engine's
        // bucket walk must skip it (it has no USDC to serve).
        assertFalse(registry.redemptionExposed(vault), "engine walk must skip MBRN vaults");
    }

    function test_Registry_AddFactory_AuthAndDedup() public {
        vm.expectRevert(); // AccessControl: not owner
        registry.addFactory(address(factory));

        vm.startPrank(OWNER);
        registry.addFactory(address(factory));
        vm.expectRevert(
            abi.encodeWithSelector(CuratorRegistry.FactoryAlreadyApproved.selector, address(factory))
        );
        registry.addFactory(address(factory));
        vm.expectRevert(
            abi.encodeWithSelector(CuratorRegistry.FactoryAlreadyApproved.selector, address(primary))
        );
        registry.addFactory(address(primary)); // primary is implicitly approved
        vm.stopPrank();
        assertEq(registry.extraFactoriesLength(), 1);
        assertTrue(registry.approvedFactory(address(factory)));
    }

    function test_Registry_AddFactory_Bounded() public {
        vm.startPrank(OWNER);
        for (uint256 i = 0; i < registry.MAX_EXTRA_FACTORIES(); i++) {
            registry.addFactory(address(new MockPrimaryFactory()));
        }
        address oneMore = address(new MockPrimaryFactory());
        vm.expectRevert(CuratorRegistry.TooManyFactories.selector);
        registry.addFactory(oneMore);
        vm.stopPrank();
    }
}

// =====================================================================
// Q83 / R57 — DiscoVault against the REAL LtvDisco (no MockDisco).
//
// `MockDisco` above is the only other implementer of `ILtvDiscoBacking` the
// vault is tested against, so every path Q83 changed in the vault is also
// driven here through the real contract (membrane-validation-and-qa §7.2):
// the slot a backing deposit sits in, a real slot move, the slot-ordered
// slash showing up in `totalAssets`, and a third-party unstake completion
// booked from `completedUnstakePayout`.
// =====================================================================

import {LtvDisco, IAuctionForLtvDisco} from "../contracts/LtvDisco.sol";

contract RealDiscoMockAuction is IAuctionForLtvDisco {
    function startMBRNSale(uint256, bytes32, uint256) external {}
}

contract DiscoVaultRealDiscoTest is Test {
    MockToken mbrn;
    MockToken cdtTok;
    MockRegistry registry;
    MockPoints points;
    LtvDisco disco;
    DiscoVault vault;
    RealDiscoMockAuction auction;

    address OWNER = address(0xA11CE);
    address GOV = address(0xB0B);
    address CURATOR = address(0xC0FFEE);
    address LP = address(0x1111);
    address OTHER = address(0x2222);
    address CDP = address(0xCD9);
    address BUYER = address(0xBEEF);

    bytes32 constant DENOM = bytes32("wstETH");

    function setUp() public {
        vm.warp(1_700_000_000);
        mbrn = new MockToken("MBRN");
        cdtTok = new MockToken("CDT");
        registry = new MockRegistry();
        points = new MockPoints(mbrn);
        registry.setPointsSystem(address(points));
        auction = new RealDiscoMockAuction();

        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 0,
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdtTok)), cfg);
        address[] memory noQuotes;
        vm.prank(OWNER);
        disco.initialize(
            address(0), address(auction), CDP, address(0), address(0), address(0), address(0), address(0),
            noQuotes, address(0), address(0), address(0)
        );

        vault = new DiscoVault(
            DiscoVault.CoreParams({
                owner: OWNER,
                mbrn: address(mbrn),
                name: "Disco MBRN",
                symbol: "dMBRN",
                registry: address(registry),
                disco: address(disco),
                cdt: address(cdtTok)
            })
        );
        vm.prank(OWNER);
        vault.setCurator(CURATOR);

        mbrn.mint(LP, 1_000_000e18);
        mbrn.mint(OTHER, 1_000_000e18);
        vm.startPrank(LP);
        mbrn.approve(address(vault), type(uint256).max);
        vault.deposit(1000e18, LP);
        vm.stopPrank();
        vm.prank(OTHER);
        mbrn.approve(address(disco), type(uint256).max);
    }

    function _slotMbrn(uint256 slot) internal view returns (uint256 m) {
        (m,,,) = disco.slotOf(DENOM, slot);
    }

    /// @notice The slot the curator opens at is the backing's real LTV vote,
    ///         and a slot move really moves the stake (it was an event only).
    function test_Real_backingSlotIsRealAndMoves() public {
        vm.prank(CURATOR);
        bytes32 key = vault.openBacking(DENOM, 60, 600e18);
        assertEq(_slotMbrn(60), 600e18);
        assertEq(vault.totalAssets(), 1000e18, "opening backing is totalAssets-neutral");

        vm.prank(CURATOR);
        vault.moveBackingSlot(key, 70);
        assertEq(_slotMbrn(60), 0);
        assertEq(_slotMbrn(70), 600e18, "the stake is in slot 70 now");
        assertEq(vault.totalAssets(), 1000e18, "a move loses no value");

        // Lower: the 14-day intent, then anyone executes.
        vm.prank(CURATOR);
        uint256 id = vault.requestBackingSlotLower(key, DENOM, 70, 40, 0);
        assertEq(_slotMbrn(70), 600e18, "still in slot 70 during the wait");
        vm.warp(vm.getBlockTimestamp() + 14 days);
        disco.executeLowerLTVMove(id);
        assertEq(_slotMbrn(40), 600e18);
        assertEq(vault.totalAssets(), 1000e18);
    }

    /// @notice A slash takes the HIGHEST slot first: a vault that placed its
    ///         backing above another staker carries the whole loss, and
    ///         `totalAssets` shows exactly that loss.
    function test_Real_slotOrderedSlashHitsTheVaultBook() public {
        vm.prank(CURATOR);
        vault.openBacking(DENOM, 80, 600e18);
        vm.prank(OTHER);
        bytes32 otherKey = disco.submitDeposit(DENOM, 50, 600e18, address(0), address(0));

        vm.prank(CDP);
        disco.queueAuction(DENOM, 150e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(DENOM, 150e18, BUYER);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(DENOM, 150e18);

        assertEq(vault.totalAssets(), 850e18, "400 idle + (600 - 150) backing");
        assertEq(disco.depositBalanceOf(otherKey), 600e18, "the lower slot lost nothing");
    }

    /// @notice A third party completes the vault's unstake; the vault books
    ///         the EXACT MBRN the disco recorded as paid (it used to estimate
    ///         it from the per-asset loss index, which no longer exists).
    function test_Real_thirdPartyCompletionIsBookedFromRecordedPayout() public {
        vm.prank(CURATOR);
        bytes32 key = vault.openBacking(DENOM, 80, 600e18);

        vm.prank(CDP);
        disco.queueAuction(DENOM, 150e18);
        vm.prank(address(auction));
        disco.sendMBRNForSale(DENOM, 150e18, BUYER);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(DENOM, 150e18);

        vm.prank(CURATOR);
        bytes32 req = vault.requestBackingWithdraw(DENOM, key, 600e18);
        vm.warp(vm.getBlockTimestamp() + 14 days);

        uint256 held = mbrn.balanceOf(address(vault));
        disco.completeUnstake(req); // anyone
        assertEq(mbrn.balanceOf(address(vault)) - held, 450e18, "MBRN actually arrived");
        assertEq(disco.completedUnstakePayout(req), 450e18);
        assertEq(vault.totalAssets(), 850e18, "unsynced proceeds valued at the exact payout");

        uint256 credited = vault.syncBackingWithdraw(req);
        assertEq(credited, 450e18);
        assertEq(vault.idleLedger(), 850e18, "400 idle + 450 booked");
        assertEq(vault.totalAssets(), 850e18);
    }
}
