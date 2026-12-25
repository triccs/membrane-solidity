// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {CuratorPhiFacet} from "../contracts/CuratorPhiFacet.sol";
import {CuratorPhiStorage} from "../contracts/lib/CuratorPhiStorage.sol";

contract PhiToken is ERC20 {
    bool public feeEnabled;

    constructor() ERC20("Paired", "PAIR") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setFeeEnabled(bool enabled) external {
        feeEnabled = enabled;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (feeEnabled && from != address(0) && to != address(0) && value != 0) {
            super._update(from, to, value - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, value);
        }
    }
}

contract PhiEscrowMock {
    using SafeERC20 for IERC20;

    IERC20 public immutable pairedAsset;
    address public immutable registry;
    uint256 public totalBonded;
    uint256 public totalShares;
    uint256 public bridgeAvailable;
    uint256 public bridgeTotalShares;
    mapping(bytes32 => bool) public processed;

    constructor(IERC20 pairedAsset_, address registry_) {
        pairedAsset = pairedAsset_;
        registry = registry_;
    }

    function fund(uint256 amount) external {
        pairedAsset.safeTransferFrom(msg.sender, address(this), amount);
        totalBonded += amount;
        totalShares += amount;
    }

    function seedBridge(uint256 amount) external {
        pairedAsset.safeTransferFrom(msg.sender, address(this), amount);
        bridgeAvailable += amount;
        bridgeTotalShares += amount;
    }

    function requiredBondForAum(uint256 aum) external pure returns (uint256) {
        uint256 canonical = (aum * 5e14 + 1e18 - 1) / 1e18;
        return (canonical + 1e12 - 1) / 1e12;
    }

    function debitPhi(bytes32 incidentId, uint256 amount, address recipient) external returns (uint256 debited) {
        require(msg.sender == registry, "not registry");
        require(!processed[incidentId], "processed");
        processed[incidentId] = true;
        debited = amount < totalBonded ? amount : totalBonded;
        totalBonded -= debited;
        if (debited != 0) pairedAsset.safeTransfer(recipient, debited);
    }
}

contract PhiRouterMock {
    using SafeERC20 for IERC20;

    IERC20 public immutable paired;
    address public immutable source;
    address public immutable transmuter;
    bool public fail;
    bool public retain;
    uint256 public routed;

    constructor(IERC20 paired_, address source_, address transmuter_) {
        paired = paired_;
        source = source_;
        transmuter = transmuter_;
    }

    function setFail(bool value) external {
        fail = value;
    }

    function setRetain(bool value) external {
        retain = value;
    }

    function recordPairedRevenue(uint256 amount) external {
        require(msg.sender == source, "not source");
        if (fail) revert("route failed");
        if (!retain) paired.safeTransferFrom(msg.sender, transmuter, amount);
        routed += amount;
    }
}

/// @dev Minimal Registry-shaped host. The production facet is delegatecalled,
///      so all state and transfers occur from this contract exactly as they do
///      in CuratorRegistry without pulling the full system fixture into scope.
contract PhiRegistryHarness {
    address public immutable engine;
    address public immutable vault;
    CuratorPhiFacet public immutable facet;
    PhiEscrowMock public escrow;
    PhiRouterMock public router;
    uint256 public declaredRate;
    uint256 public trackedAum;
    uint256 public lastAvoidanceRate;

    constructor(address engine_, address vault_) {
        engine = engine_;
        vault = vault_;
        facet = new CuratorPhiFacet();
    }

    function wire(PhiEscrowMock escrow_, PhiRouterMock router_) external {
        require(address(escrow) == address(0), "wired");
        escrow = escrow_;
        router = router_;
    }

    function setAum(uint256 next) external {
        trackedAum = next;
    }

    function setAvoidanceRate(uint256 next) external {
        lastAvoidanceRate = next;
    }

    function seedDeclaredRate(uint256 next) external {
        declaredRate = next;
    }

    function declare(uint256 next) external {
        require(msg.sender == vault, "not vault");
        bytes memory out = _delegate(abi.encodeCall(CuratorPhiFacet.applyDeclaration, (vault, declaredRate, next)));
        uint8 result = abi.decode(out, (uint8));
        if ((result & 1) != 0) declaredRate = next;
    }

    function pendingRate() external view returns (uint256 rate, uint64 validAt) {
        CuratorPhiStorage.Layout storage state = CuratorPhiStorage.layout();
        return (state.pendingDeclaredRate[vault], state.pendingDeclaredRateValidAt[vault]);
    }

    function checkpoint() external returns (bool released) {
        released = abi.decode(_delegate(abi.encodeCall(CuratorPhiFacet.checkpoint, (vault))), (bool));
    }

    function setStickyMode(bool enabled) external returns (bool released) {
        require(msg.sender == vault, "not vault");
        released = abi.decode(_delegate(abi.encodeCall(CuratorPhiFacet.setStickyMode, (vault, enabled))), (bool));
    }

    uint256 public missedNative = type(uint256).max;

    function setMissed(uint256 next) external {
        missedNative = next;
    }

    function recordPhiBreach() external returns (bool tripped, uint256 paid, uint256 charge) {
        require(msg.sender == engine, "not engine");
        uint256 avoidance = lastAvoidanceRate;
        (tripped, paid, charge) = abi.decode(
            _delegate(
                abi.encodeCall(
                    CuratorPhiFacet.trip,
                    (vault, declaredRate, avoidance, declaredRate > avoidance ? declaredRate : avoidance, trackedAum, missedNative, address(escrow), address(router))
                )
            ),
            (bool, uint256, uint256)
        );
        if (tripped && avoidance > declaredRate) declaredRate = avoidance;
    }

    function repayPhi(uint256 amount) external returns (uint256 paid, uint256 remaining) {
        return abi.decode(
            _delegate(abi.encodeCall(CuratorPhiFacet.repay, (vault, amount, address(escrow), address(router)))),
            (uint256, uint256)
        );
    }

    function phiRankRate() external view returns (uint256) {
        return CuratorPhiStorage.layout().phiRankRate[vault];
    }

    function phiLockUntil() external view returns (uint64) {
        return CuratorPhiStorage.layout().phiLockUntil[vault];
    }

    function owedPhi() external view returns (uint256) {
        return CuratorPhiStorage.layout().owedPhi[vault];
    }

    function declarationVersion() external view returns (uint256) {
        return CuratorPhiStorage.layout().declarationVersion[vault];
    }

    function stickyPhiRank() external view returns (bool) {
        return CuratorPhiStorage.layout().stickyPhiRank[vault];
    }

    function _delegate(bytes memory data) private returns (bytes memory result) {
        (bool ok, bytes memory out) = address(facet).delegatecall(data);
        if (!ok) assembly ("memory-safe") { revert(add(out, 32), mload(out)) }
        return out;
    }
}

contract CuratorPhiTest is Test {
    address internal constant ENGINE = address(0xE491E);
    address internal constant VAULT = address(0xA017);
    address internal constant TRANSMUTER = address(0x7A115);

    PhiToken internal paired;
    PhiRegistryHarness internal registry;
    PhiEscrowMock internal escrow;
    PhiRouterMock internal router;

    function setUp() public {
        vm.warp(10 days);
        paired = new PhiToken();
        registry = new PhiRegistryHarness(ENGINE, VAULT);
        escrow = new PhiEscrowMock(IERC20(address(paired)), address(registry));
        router = new PhiRouterMock(IERC20(address(paired)), address(registry), TRANSMUTER);
        registry.wire(escrow, router);
        registry.setAum(1000e18);
    }

    function _fund(uint256 amount) internal {
        paired.mint(address(this), amount);
        paired.approve(address(escrow), amount);
        escrow.fund(amount);
    }

    function _declare(uint256 rate) internal {
        vm.prank(VAULT);
        registry.declare(rate);
    }

    function _seedDeclared(uint256 rate) internal {
        registry.seedDeclaredRate(rate);
    }

    function _trip(uint256 rate) internal returns (bool tripped, uint256 paid, uint256 charge) {
        registry.setAvoidanceRate(rate);
        vm.prank(ENGINE);
        return registry.recordPhiBreach();
    }

    function _owe(uint256 amount) internal {
        registry.setAum(amount * 2e15);
        _trip(1e18);
        assertEq(registry.owedPhi(), amount);
    }

    function test_DirectFacetCallsFail() public {
        CuratorPhiFacet target = registry.facet();
        vm.expectRevert(CuratorPhiFacet.DirectFacetCall.selector);
        target.applyDeclaration(VAULT, 0, 1);
    }

    function test_FullTripRoutesCurrentAumChargeAndRetryIsIdempotent() public {
        _fund(500_000);
        _seedDeclared(1e16);
        uint64 expectedLock = uint64(block.timestamp + 12 hours);

        (bool tripped, uint256 paid, uint256 charge) = _trip(2e16);
        assertTrue(tripped);
        assertEq(charge, 500_000);
        assertEq(paid, charge);
        assertEq(registry.declaredRate(), 2e16);
        assertEq(registry.phiRankRate(), 2e16);
        assertEq(registry.phiLockUntil(), expectedLock);
        assertEq(registry.owedPhi(), 0);
        assertEq(paired.balanceOf(TRANSMUTER), charge);
        assertEq(paired.balanceOf(address(registry)), 0);

        vm.warp(vm.getBlockTimestamp() + 1 hours);
        (tripped, paid, charge) = _trip(2e16);
        assertFalse(tripped);
        assertEq(paid, 0);
        assertEq(charge, 0);
        assertEq(registry.phiLockUntil(), expectedLock);
    }

    function test_PartialBondAccruesExactOwedAndHigherBandRatchetCannotRecharge() public {
        _fund(250_000);
        _seedDeclared(1e16);
        (bool tripped, uint256 paid, uint256 charge) = _trip(2e16);
        assertTrue(tripped);
        assertEq(charge, 500_000);
        assertEq(paid, 250_000);
        assertEq(registry.owedPhi(), 250_000);

        (tripped, paid, charge) = _trip(3e16);
        assertTrue(tripped);
        assertEq(paid, 0);
        assertEq(charge, 0);
        assertEq(registry.owedPhi(), 250_000);
        assertEq(registry.declaredRate(), 3e16);
        assertEq(registry.phiRankRate(), 3e16);
    }

    function test_IncreasePreservesPhiAndDecreaseUnlocksAtExactBoundary() public {
        _trip(2e16);
        uint64 lock = registry.phiLockUntil();
        _declare(3e16);
        (uint256 pending, uint64 validAt) = registry.pendingRate();
        assertEq(pending, 3e16);
        assertEq(validAt, uint64(block.timestamp + 7 days));
        assertEq(registry.phiRankRate(), 2e16);
        assertEq(registry.phiLockUntil(), lock);
        assertEq(registry.declarationVersion(), 0);

        vm.warp(uint256(lock) - 1);
        vm.prank(VAULT);
        vm.expectRevert(abi.encodeWithSelector(CuratorPhiFacet.PhiLockActive.selector, lock));
        registry.declare(1e16);

        vm.warp(lock);
        _declare(1e16);
        (pending, validAt) = registry.pendingRate();
        assertEq(pending, 0, "immediate decrease clears a pending increase");
        assertEq(validAt, 0);
        assertEq(registry.phiRankRate(), 0);
        assertEq(registry.declarationVersion(), 1);
        assertEq(registry.declaredRate(), 1e16);
        assertEq(registry.owedPhi(), 500_000);
    }

    function test_PostDeadlineBreachUsesCurrentAumAndRouteFailureRollsBackEverything() public {
        _fund(1_000_000);
        _seedDeclared(1e16);
        _trip(2e16);
        vm.warp(registry.phiLockUntil());
        assertTrue(registry.checkpoint());
        _declare(1e16);
        registry.setAum(800e18);
        router.setFail(true);

        uint256 bondBefore = escrow.totalBonded();
        uint64 lockBefore = registry.phiLockUntil();
        registry.setAvoidanceRate(3e16);
        vm.prank(ENGINE);
        vm.expectRevert("route failed");
        registry.recordPhiBreach();

        assertEq(escrow.totalBonded(), bondBefore);
        assertEq(registry.declaredRate(), 1e16);
        assertEq(registry.phiRankRate(), 0);
        assertEq(registry.phiLockUntil(), lockBefore);
        assertEq(registry.owedPhi(), 0);

        router.setFail(false);
        (, uint256 paid, uint256 charge) = _trip(3e16);
        assertEq(charge, 400_000);
        assertEq(paid, charge);
    }

    function test_PhiRouteMustRestoreRegistryBalanceExactly() public {
        _fund(500_000);
        _seedDeclared(1e16);
        router.setRetain(true);
        registry.setAvoidanceRate(2e16);

        vm.prank(ENGINE);
        vm.expectRevert(abi.encodeWithSelector(CuratorPhiFacet.InexactPhiRouting.selector, 500_000, 0));
        registry.recordPhiBreach();

        assertEq(escrow.totalBonded(), 500_000);
        assertEq(registry.declaredRate(), 1e16);
        assertEq(registry.phiRankRate(), 0);
        assertEq(registry.owedPhi(), 0);
        assertEq(paired.balanceOf(address(registry)), 0);
        assertEq(router.routed(), 0);
    }

    function test_HigherBandsAtThreeAndElevenHoursRatchetWithoutChargeOrDeadlineExtension() public {
        _fund(1_500_000);
        _seedDeclared(1e16);
        _trip(2e16);

        uint64 firstLock = registry.phiLockUntil();
        uint256 bondAfterFirst = escrow.totalBonded();
        uint256 routedAfterFirst = router.routed();
        vm.warp(uint256(firstLock) - 9 hours);
        (bool tripped, uint256 paid, uint256 charge) = _trip(3e16);

        assertTrue(tripped);
        assertEq(paid, 0);
        assertEq(charge, 0);
        assertEq(escrow.totalBonded(), bondAfterFirst);
        assertEq(router.routed(), routedAfterFirst);
        assertEq(registry.declaredRate(), 3e16);
        assertEq(registry.phiRankRate(), 3e16);
        assertEq(registry.phiLockUntil(), firstLock);
        assertEq(registry.owedPhi(), 0);

        vm.warp(uint256(firstLock) - 1 hours);
        (tripped, paid, charge) = _trip(4e16);
        assertTrue(tripped);
        assertEq(paid, 0);
        assertEq(charge, 0);
        assertEq(registry.declaredRate(), 4e16);
        assertEq(registry.phiRankRate(), 4e16);
        assertEq(registry.phiLockUntil(), firstLock);
        assertEq(escrow.totalBonded(), bondAfterFirst);
        assertEq(router.routed(), routedAfterFirst);
    }

    function test_HigherBandRatchetPreservesHigherPendingDeclarationAndDeadline() public {
        _fund(1_000_000);
        _seedDeclared(1e16);
        _trip(2e16);
        uint64 originalDeadline = registry.phiLockUntil();
        uint256 bondAfterTrip = escrow.totalBonded();

        _declare(5e16);
        (uint256 pending, uint64 pendingValidAt) = registry.pendingRate();
        assertEq(pending, 5e16);
        assertEq(pendingValidAt, uint64(block.timestamp + 7 days));
        (bool tripped, uint256 paid, uint256 charge) = _trip(3e16);

        assertTrue(tripped, "avoidance rose above the charged rank band");
        assertEq(paid, 0);
        assertEq(charge, 0);
        assertEq(registry.declaredRate(), 3e16, "phi force is immediate while the voluntary increase is pending");
        assertEq(registry.phiRankRate(), 3e16, "redemption rank follows the higher avoidance band");
        assertEq(registry.phiLockUntil(), originalDeadline);
        assertEq(escrow.totalBonded(), bondAfterTrip);
        (uint256 pendingAfter, uint64 validAtAfter) = registry.pendingRate();
        assertEq(pendingAfter, pending, "risk ratchet cannot lower a higher pending obligation");
        assertEq(validAtAfter, pendingValidAt, "phi cannot restart the voluntary notice window");
    }

    function test_SameRoundedDustBandCannotRatchetOrRecharge() public {
        _fund(1_000_000);
        _seedDeclared(1);
        _trip(100);
        uint64 originalLock = registry.phiLockUntil();
        uint256 bondAfterTrip = escrow.totalBonded();
        uint256 routedAfterTrip = router.routed();

        (bool tripped, uint256 paid, uint256 charge) = _trip(1e15 - 1);
        assertFalse(tripped, "an exact-rate increase inside rounded band zero is the same incident");
        assertEq(paid, 0);
        assertEq(charge, 0);
        assertEq(registry.declaredRate(), 100);
        assertEq(registry.phiRankRate(), 100);
        assertEq(registry.phiLockUntil(), originalLock);
        assertEq(escrow.totalBonded(), bondAfterTrip);
        assertEq(router.routed(), routedAfterTrip);

        (tripped, paid, charge) = _trip(1e15);
        assertTrue(tripped, "crossing the exact 0.1%-point boundary ratchets");
        assertEq(paid, 0);
        assertEq(charge, 0);
        assertEq(registry.declaredRate(), 1e15);
        assertEq(registry.phiRankRate(), 1e15);
        assertEq(registry.phiLockUntil(), originalLock);
    }

    function test_AutoReturnIsLazyAndExactAtTwelveHoursWithoutErasingOwedPhi() public {
        _trip(2e16);
        uint64 deadline = registry.phiLockUntil();
        uint256 owed = registry.owedPhi();

        vm.warp(uint256(deadline) - 1);
        assertFalse(registry.checkpoint());
        assertEq(registry.phiRankRate(), 2e16);

        vm.warp(deadline);
        assertEq(registry.phiRankRate(), 2e16, "time alone cannot mutate storage");
        assertTrue(registry.checkpoint(), "the exact deadline is eligible");
        assertEq(registry.phiRankRate(), 0);
        assertEq(registry.phiLockUntil(), deadline, "release preserves original incident deadline");
        assertEq(registry.owedPhi(), owed, "rank return never forgives phi liability");
        assertFalse(registry.checkpoint(), "release is exact-once");
    }

    function test_StickyOptOutPersistsUntilCuratorDisablesItAfterDeadline() public {
        _trip(2e16);
        uint64 deadline = registry.phiLockUntil();
        uint256 owed = registry.owedPhi();
        vm.prank(VAULT);
        assertFalse(registry.setStickyMode(true));
        assertTrue(registry.stickyPhiRank());

        vm.warp(deadline + 1 days);
        assertFalse(registry.checkpoint());
        assertEq(registry.phiRankRate(), 2e16);
        assertEq(registry.owedPhi(), owed);

        vm.prank(VAULT);
        assertTrue(registry.setStickyMode(false));
        assertFalse(registry.stickyPhiRank());
        assertEq(registry.phiRankRate(), 0);
        assertEq(registry.owedPhi(), owed);
    }

    function test_OnlyFailedRedemptionAfterDeadlineCanStartAndChargeNextIncident() public {
        _fund(1_000_000);
        _seedDeclared(1e16);
        _trip(2e16);
        uint64 firstDeadline = registry.phiLockUntil();
        uint256 firstRouted = router.routed();

        vm.warp(firstDeadline);
        assertTrue(registry.checkpoint());
        assertEq(router.routed(), firstRouted, "deadline checkpoint cannot charge");
        _declare(1e16);
        assertEq(router.routed(), firstRouted, "post-lock rate checkpoint cannot charge");

        (bool tripped, uint256 paid, uint256 charge) = _trip(3e16);
        assertTrue(tripped);
        assertEq(paid, 500_000);
        assertEq(charge, 500_000);
        assertEq(router.routed(), firstRouted + 500_000);
        assertEq(registry.phiLockUntil(), uint64(block.timestamp + 12 hours));
    }

    function test_RepayPhi_PartialThenFullRoutesExactPairedAndExposesRemaining() public {
        _owe(500_000);
        address payer = address(0xB0B);
        paired.mint(payer, 500_000);
        vm.startPrank(payer);
        paired.approve(address(registry), 500_000);
        (uint256 paid, uint256 remaining) = registry.repayPhi(125_000);
        assertEq(paid, 125_000);
        assertEq(remaining, 375_000);
        assertEq(registry.owedPhi(), remaining);
        (paid, remaining) = registry.repayPhi(375_000);
        vm.stopPrank();

        assertEq(paid, 375_000);
        assertEq(remaining, 0);
        assertEq(registry.owedPhi(), 0);
        assertEq(paired.balanceOf(payer), 0);
        assertEq(paired.balanceOf(TRANSMUTER), 500_000);
        assertEq(paired.balanceOf(address(registry)), 0);
    }

    function test_RepayPhi_OverpaymentCapsToCurrentOwed() public {
        _owe(200_000);
        address payer = address(0xB0B);
        paired.mint(payer, 1_000_000);
        vm.startPrank(payer);
        paired.approve(address(registry), type(uint256).max);
        (uint256 paid, uint256 remaining) = registry.repayPhi(1_000_000);
        vm.stopPrank();

        assertEq(paid, 200_000);
        assertEq(remaining, 0);
        assertEq(paired.balanceOf(payer), 800_000);
        assertEq(paired.balanceOf(TRANSMUTER), 200_000);
    }

    function test_RepayPhi_RejectsZeroAndNoDebtWithoutMovement() public {
        paired.mint(address(this), 1_000_000);
        paired.approve(address(registry), type(uint256).max);
        vm.expectRevert(CuratorPhiFacet.ZeroPhiRepayment.selector);
        registry.repayPhi(0);
        vm.expectRevert(abi.encodeWithSelector(CuratorPhiFacet.NoOutstandingPhi.selector, VAULT));
        registry.repayPhi(1);

        assertEq(paired.balanceOf(address(this)), 1_000_000);
        assertEq(paired.balanceOf(TRANSMUTER), 0);
        assertEq(registry.owedPhi(), 0);
    }

    function test_RepayPhi_DoesNotMintSharesOrMutateBondOrBridgePools() public {
        _owe(300_000);
        paired.mint(address(this), 500_000);
        paired.approve(address(escrow), 200_000);
        escrow.fund(100_000);
        escrow.seedBridge(100_000);
        uint256 bondedBefore = escrow.totalBonded();
        uint256 sharesBefore = escrow.totalShares();
        uint256 bridgeBefore = escrow.bridgeAvailable();
        uint256 bridgeSharesBefore = escrow.bridgeTotalShares();

        paired.approve(address(registry), 300_000);
        registry.repayPhi(300_000);

        assertEq(escrow.totalBonded(), bondedBefore);
        assertEq(escrow.totalShares(), sharesBefore);
        assertEq(escrow.bridgeAvailable(), bridgeBefore);
        assertEq(escrow.bridgeTotalShares(), bridgeSharesBefore);
        assertEq(registry.owedPhi(), 0);
    }

    function test_RepayPhi_RoutingFailureRollsBackPullAndOwedDecrement() public {
        _owe(300_000);
        address payer = address(0xB0B);
        paired.mint(payer, 300_000);
        router.setFail(true);
        vm.startPrank(payer);
        paired.approve(address(registry), 300_000);
        vm.expectRevert("route failed");
        registry.repayPhi(300_000);
        vm.stopPrank();

        assertEq(registry.owedPhi(), 300_000);
        assertEq(paired.balanceOf(payer), 300_000);
        assertEq(paired.balanceOf(address(registry)), 0);
        assertEq(paired.balanceOf(TRANSMUTER), 0);
        assertEq(router.routed(), 0);
    }

    function test_RepayPhi_FeeOnTransferPullRevertsAndRestoresOwed() public {
        _owe(300_000);
        address payer = address(0xB0B);
        paired.mint(payer, 300_000);
        paired.setFeeEnabled(true);
        vm.startPrank(payer);
        paired.approve(address(registry), 300_000);
        vm.expectRevert(abi.encodeWithSelector(CuratorPhiFacet.InexactPhiRepayment.selector, 300_000, 300_000, 299_999));
        registry.repayPhi(300_000);
        vm.stopPrank();

        assertEq(registry.owedPhi(), 300_000);
        assertEq(paired.balanceOf(payer), 300_000);
        assertEq(paired.balanceOf(address(registry)), 0);
        assertEq(paired.balanceOf(TRANSMUTER), 0);
    }

    // =================================================================
    // Every miss is charged: the dollars missed, at most one full bond
    // (owner 2026-12-23 and 2026-12-24, board Q288 and Q295). FULL = $0.50.
    // =================================================================

    uint256 internal constant FULL = 500_000;

    function _miss(uint256 missed) internal returns (bool tripped, uint256 paid, uint256 charge) {
        registry.setMissed(missed);
        vm.prank(ENGINE);
        return registry.recordPhiBreach();
    }

    function test_MissAboveAvoidanceIsChargedWithoutTouchingRankOrDeclaration() public {
        _fund(FULL);
        _seedDeclared(5e16);
        registry.setAvoidanceRate(2e16);
        (bool tripped, uint256 paid, uint256 charge) = _miss(FULL);
        assertFalse(tripped, "rank is about the ladder, not delivery");
        assertEq(charge, FULL);
        assertEq(paid, FULL);
        assertEq(paired.balanceOf(TRANSMUTER), FULL, "lenders receive the charge in full");
        assertEq(registry.phiRankRate(), 0);
        assertEq(registry.phiLockUntil(), 0);
        assertEq(registry.declaredRate(), 5e16);
        _declare(4e16);
        assertEq(registry.declaredRate(), 4e16, "a charge alone does not lock the declaration");
    }

    /// @dev Attacker = a caller that asks for one unit to cost the vault a full
    ///      charge. It costs the vault one unit.
    function test_ChargeIsTheDollarsMissedUpToTheCap() public {
        _fund(3 * FULL);
        _seedDeclared(5e16);
        (,, uint256 charge) = _miss(1);
        assertEq(charge, 1);
        (,, charge) = _miss(125_000);
        assertEq(charge, 124_999);
        (,, charge) = _miss(FULL * 1_000);
        assertEq(charge, FULL - 125_000);
    }

    /// @dev Attacker = the curator. It wants the charge LOW: provoke a dust miss
    ///      first, then fail the real recall inside the window for free.
    function test_DustMissDoesNotShieldALargeOne() public {
        _fund(FULL);
        _seedDeclared(5e16);
        (,, uint256 first) = _miss(5_000);
        (,, uint256 second) = _miss(FULL);
        assertEq(first, 5_000);
        assertEq(first + second, FULL);
        (,, uint256 third) = _miss(FULL);
        assertEq(third, 0, "one full bond for each incident");
    }

    /// @dev Attacker = the curator with no bond: a dust debt must not shield the
    ///      next window. Attacker = a caller: the debt must not pass one bond.
    function test_UnpaidDustDebtDoesNotShieldNextWindowAndDebtStopsAtOneBond() public {
        _seedDeclared(5e16);
        _miss(5_000);
        assertEq(registry.owedPhi(), 5_000);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        (,, uint256 charge) = _miss(FULL);
        assertEq(charge, 495_000);
        assertEq(registry.owedPhi(), FULL);
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        (,, charge) = _miss(FULL);
        assertEq(charge, 0);
        assertEq(registry.owedPhi(), FULL);
    }

    /// @dev Attacker = a caller. It wants two full charges a minute apart: open
    ///      a dust incident, take the large miss just before its 12 hours end,
    ///      and again just after. The large miss restarts the clock.
    function test_LargeMissRestartsTheClock() public {
        _fund(3 * FULL);
        _seedDeclared(5e16);
        _miss(1);
        vm.warp(vm.getBlockTimestamp() + 12 hours - 1);
        _miss(FULL);
        vm.warp(vm.getBlockTimestamp() + 2);
        (,, uint256 charge) = _miss(FULL);
        assertEq(charge, 0, "no second full charge");
        vm.warp(vm.getBlockTimestamp() + 12 hours);
        (,, charge) = _miss(FULL);
        assertEq(charge, FULL, "a new incident after 12 quiet hours");
    }

    /// @dev Attacker = the curator. It wants to hold a paid incident open with
    ///      one-unit misses, so that later real misses are free.
    function test_DustTopUpsDoNotHoldAnIncidentOpen() public {
        _fund(3 * FULL);
        _seedDeclared(5e16);
        _miss(100_000);
        vm.warp(vm.getBlockTimestamp() + 11 hours);
        _miss(100_001);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        (,, uint256 charge) = _miss(100_000);
        assertEq(charge, 100_000, "the clock did not restart");
    }

    /// @dev Attacker = the curator that shrinks the vault to escape a top-up.
    ///      Attacker = a caller after the vault grew. The cap follows AUM now.
    function test_CapFollowsAumInsideAnIncident() public {
        _fund(3 * FULL);
        _seedDeclared(5e16);
        _miss(FULL);
        registry.setAum(500e18);
        (,, uint256 charge) = _miss(type(uint256).max);
        assertEq(charge, 0, "already above the smaller cap");
        registry.setAum(2_000e18);
        (,, charge) = _miss(type(uint256).max);
        assertEq(charge, FULL, "pays the difference to the larger cap");
    }

    /// @dev Two-sided (N10). Inside one incident the total equals the LARGEST
    ///      miss, capped: never less (the curator's gain), never more (a caller
    ///      that splits its exit into many asks).
    function testFuzz_IncidentTotalEqualsLargestMiss(uint256[6] memory misses, uint256 bond, uint256 rate) public {
        bond = bound(bond, 0, 1_000_000);
        if (bond != 0) _fund(bond);
        _seedDeclared(bound(rate, 0, 1e17));
        registry.setAvoidanceRate(3e16);
        uint256 worst;
        uint256 total;
        uint256 paidTotal;
        for (uint256 i; i < misses.length; ++i) {
            uint256 miss = bound(misses[i], 0, 2 * FULL);
            if (miss > worst) worst = miss;
            (, uint256 paid, uint256 charge) = _miss(miss);
            assertLe(charge, miss, "never more than the caller's own missed ask");
            total += charge;
            paidTotal += paid;
            vm.warp(vm.getBlockTimestamp() + 1 hours);
        }
        assertEq(total, worst < FULL ? worst : FULL);
        assertEq(registry.owedPhi(), total - paidTotal);
        assertLe(registry.owedPhi(), FULL);
        assertEq(paired.balanceOf(TRANSMUTER), paidTotal);
    }

    /// @dev Long run, any timing. Attacker = a caller that wants the vault to
    ///      pay more than one cap for each 12 hours. Two caps can fall in one
    ///      window of 12 hours only through the at-most-doubling top-ups.
    function testFuzz_LongRunChargeIsBoundedByTime(uint256[12] memory misses, uint256[12] memory gaps) public {
        _fund(100 * FULL);
        _seedDeclared(5e16);
        uint256 start = vm.getBlockTimestamp();
        uint256 total;
        for (uint256 i; i < 12; ++i) {
            (,, uint256 charge) = _miss(bound(misses[i], 0, 2 * FULL));
            total += charge;
            vm.warp(vm.getBlockTimestamp() + bound(gaps[i], 0, 14 hours));
        }
        assertLe(total, 2 * FULL * (1 + (vm.getBlockTimestamp() - start) / 12 hours));
    }

    /// @dev An unpaid incident stays open: an equal failure later is free, as
    ///      ruled on 2026-11-13. After repayment the next failure charges.
    function test_EqualMissWhileUnpaidIsNotChargedAgainUntilRepaid() public {
        _seedDeclared(5e16);
        _miss(200_000);
        assertEq(registry.owedPhi(), 200_000);
        _fund(FULL);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        (, uint256 paid, uint256 charge) = _miss(200_000);
        assertEq(charge, 0);
        assertEq(paid, 0);
        paired.mint(address(this), 200_000);
        paired.approve(address(registry), 200_000);
        registry.repayPhi(200_000);
        (, paid, charge) = _miss(200_000);
        assertEq(charge, 200_000);
        assertEq(paid, 200_000);
    }
}
