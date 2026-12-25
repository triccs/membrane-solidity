// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {ICuratorRegistry} from "../contracts/interfaces/ICuratorRegistry.sol";
import {ITransmuterDrawTracker} from "../contracts/interfaces/ITransmuterDrawTracker.sol";
import {VaultLens} from "../contracts/lens/VaultLens.sol";
import {
    AllowAllDeploymentVaultProvenance,
    deployCuratorIncentiveFacet
} from "./mocks/MockDeploymentVaultProvenance.sol";

// =====================================================================
// Mocks
// =====================================================================

/// @dev Plain mintable ERC20 (CDT / USDC stand-ins).
contract MockToken is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Minimal ERC-4626 venue wrapper with settable yield/loss. Honest
///      preview/convert; `accrueYield` donates underlying + books it,
///      `takeLoss` removes both. Used as the CuratorVault's "market".
contract MockVenue is ERC20 {
    IERC20 public immutable underlying;
    uint256 public depositCap = type(uint256).max;
    bool public bricked; // reverting-venue (try/catch skip) test
    bool public zeroDelivery;
    uint256 public maxWithdrawGasFloor;

    constructor(IERC20 u) ERC20("mv", "mv") {
        underlying = u;
    }

    function setCap(uint256 c) external {
        depositCap = c;
    }

    function setBricked(bool b) external {
        bricked = b;
    }

    function setZeroDelivery(bool enabled) external {
        zeroDelivery = enabled;
    }

    function setMaxWithdrawGasFloor(uint256 floor) external {
        maxWithdrawGasFloor = floor;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        return underlying.balanceOf(address(this));
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        uint256 ts = totalSupply();
        if (ts == 0) return shares;
        return (shares * totalAssets()) / ts;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        uint256 ta = totalAssets();
        if (ta == 0 || totalSupply() == 0) return assets;
        return (assets * totalSupply()) / ta;
    }

    function maxWithdraw(address owner) external view returns (uint256) {
        if (bricked) revert("bricked");
        uint256 floor = maxWithdrawGasFloor;
        while (floor != 0 && gasleft() > floor) {}
        uint256 held = convertToAssets(balanceOf(owner));
        uint256 real = underlying.balanceOf(address(this));
        return held < real ? held : real;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        if (bricked) revert("bricked");
        require(totalAssets() + assets <= depositCap, "cap");
        shares = convertToShares(assets);
        underlying.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        if (bricked) revert("bricked");
        if (zeroDelivery) return 0;
        shares = totalSupply() == 0 ? assets : (assets * totalSupply() + totalAssets() - 1) / totalAssets();
        _burn(owner, shares);
        underlying.transfer(receiver, assets);
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        if (bricked) revert("bricked");
        assets = convertToAssets(shares);
        _burn(owner, shares);
        underlying.transfer(receiver, assets);
    }

    /// @notice Simulate yield: caller donates underlying, venue books it.
    function accrueYield(uint256 amount) external {
        underlying.transferFrom(msg.sender, address(this), amount);
    }

    /// @notice Simulate loss: underlying leaves the venue.
    function takeLoss(uint256 amount) external {
        underlying.transfer(msg.sender, amount);
    }
}

/// @dev Records payments and exposes the declared APR / accrued allowance
///      surfaces consumed by the vault and lens.
contract MockRegistry is ICuratorRegistry {
    address public override revenueDistributor;

    function setRevenueDistributor(address r) external {
        revenueDistributor = r;
    }
    IERC20 public override cdt;

    function setCdt(address c) external {
        cdt = IERC20(c);
    }
    address public override curatorAllocator;
    address public override transmuter;

    function setCuratorAllocator(address a) external {
        curatorAllocator = a;
    }

    function setTransmuter(address t) external {
        transmuter = t;
    }
    mapping(address => uint256) public declared;
    mapping(address => uint256) public totalRecorded;
    mapping(address => uint256) public override accruedAprAllowance;
    mapping(address => uint256) public override aprAllowanceRemainder;
    uint256 public recordCalls;
    uint256 public checkpointCalls;
    uint256 public consumeCalls;
    uint256 public totalConsumed;
    bool public revertRecord;
    address public redemptionEngine; // G1: single source of truth for vault auth

    function wireEngine(address e) external {
        redemptionEngine = e;
    }

    function setDeclaredRate(address vault, uint256 rateWad) external {
        declared[vault] = rateWad;
    }

    function setAprAllowance(address vault, uint256 allowance, uint256 remainder) external {
        accruedAprAllowance[vault] = allowance;
        aprAllowanceRemainder[vault] = remainder;
    }

    function setRevertRecord(bool enabled) external {
        revertRecord = enabled;
    }

    function declaredRate(address vault) external view returns (uint256) {
        return declared[vault];
    }

    function recordPayment(address vault, uint256 cdtAmount) external override {
        if (revertRecord) revert("record revert");
        totalRecorded[vault] += cdtAmount;
        recordCalls++;
    }

    function checkpointAprAllowance(address vault) external override returns (uint256) {
        checkpointCalls++;
        return accruedAprAllowance[vault];
    }

    function consumeAprAllowance(address vault, uint256 amount) external override returns (uint256 remaining) {
        require(msg.sender == vault, "not vault");
        remaining = accruedAprAllowance[vault] - amount;
        accruedAprAllowance[vault] = remaining;
        consumeCalls++;
        totalConsumed += amount;
    }

    function aprAllowance(address vault) external view override returns (uint256) {
        return accruedAprAllowance[vault];
    }

    mapping(address => uint256) public trackedAum;

    function setTrackedAum(address vault, uint256 amount) external {
        trackedAum[vault] = amount;
    }

    function creditAum(address vault, uint256 amount) external override {
        trackedAum[vault] += amount;
    }

    function debitAum(address vault, uint256 amount) external override {
        trackedAum[vault] -= amount;
    }

    function rateDenominator(address) external pure override returns (uint256) {
        return 0;
    }

    address public override pointsSystem;

    function setPointsSystem(address next) external {
        pointsSystem = next;
    }

    function incentivesEnabled(address) external pure returns (bool) {
        return true;
    }

    function settlePayment(uint256) external pure override {
        revert("legacy vault must not pull");
    }

    function slashOnLoss(address, uint256) external pure override returns (uint256) {
        revert("na");
    }

    function slashAmountOnLoss(address, uint256, uint256) external pure override returns (uint256) {
        return 0;
    }

    // --- unused surface (revert if hit) ---
    function list(address) external pure override {
        revert("na");
    }

    function postBond(address, uint256) external pure override {
        revert("na");
    }

    function beginUnbond(address, uint256) external pure override {
        revert("na");
    }

    function completeUnbond(address) external pure override {
        revert("na");
    }

    function aumCap(address) external pure override returns (uint256) {
        return 0;
    }

    function declareRate(address, uint256) external pure override {
        revert("na");
    }

    function applyPendingRate(address) external pure override returns (bool) {
        return false;
    }

    function pendingRate(address) external pure override returns (uint256, uint64) {
        return (0, 0);
    }

    function bucketOf(address) external pure override returns (uint256) {
        return 0;
    }

    function redemptionBucketOf(address) external pure override returns (uint256) {
        return 0;
    }

    function bucketMembers(uint256) external pure override returns (address[] memory, uint256[] memory) {
        return (new address[](0), new uint256[](0));
    }

    function redemptionBucketSlice(uint256, uint256 start, uint256)
        external
        pure
        override
        returns (address[] memory, uint256[] memory, uint256)
    {
        return (new address[](0), new uint256[](0), start);
    }

    function redemptionBucketAum(uint256) external pure override returns (uint256) {
        return 0;
    }

    function nextRedemptionBucket(uint256) external pure override returns (uint256) {
        return type(uint256).max;
    }

    function inRedemptionSet(address) external pure override returns (bool) {
        return false;
    }

    function bucketIndexOf(address) external pure override returns (uint256) {
        return 0;
    }

    function redemptionBucketIndexOf(address) external pure override returns (uint256) {
        return 0;
    }

    function noBucketSentinel() external pure override returns (uint256) {
        return type(uint256).max;
    }

    function recordPhiBreach(address, uint256) external pure override returns (bool, uint256, uint256) {
        return (false, 0, 0);
    }

    function repayPhi(address, uint256) external pure override returns (uint256, uint256) {
        revert("na");
    }

    function avoidanceRate() external pure override returns (uint256) {
        return 0;
    }

    function phiRankRate(address) external pure override returns (uint256) {
        return 0;
    }

    function phiLockUntil(address) external pure override returns (uint64) {
        return 0;
    }

    function owedPhi(address) external pure override returns (uint256) {
        return 0;
    }

    function declarationVersion(address) external pure override returns (uint256) {
        return 0;
    }

    function redemptionExposed(address) external pure override returns (bool) {
        return true;
    }

    function isListed(address) external pure override returns (bool) {
        return true;
    }

    function bondOf(address) external pure override returns (uint256) {
        return 0;
    }

    function rampOf(address) external pure override returns (uint256) {
        return 0;
    }
}

contract MockLossPoints {
    uint256 public reports;
    uint256 public totalRatioWad;
    mapping(address => uint256) public ratioOf;

    function reportCuratorLoss(address account, uint256 ratioWad) external {
        ++reports;
        totalRatioWad += ratioWad;
        ratioOf[account] += ratioWad;
    }
}

    /// @dev Stand-in redemption engine: the vault reads `servedAsset()` off its
    ///      caller to know what to deliver (G9).
    contract MockEngine {
        address public immutable servedAsset;

        constructor(address u) {
            servedAsset = u;
        }
    }

    contract MockCdpEngineSource {
        address public immutable liquidationEngine;

        constructor(address engine_) {
            liquidationEngine = engine_;
        }
    }

    contract MockCanonicalCdpEngineSource {
        address public immutable liquidationEngine;
        address public immutable curatorAllocator;

        constructor(address engine_, address allocator_) {
            liquidationEngine = engine_;
            curatorAllocator = allocator_;
        }
    }

    /// @dev Draw tracker seam: CDT→USDC at 1:1 (mints USDC out, pulls CDT in).
    ///      Also stands in for the Transmuter's PUBLIC `transmute` path used by
    ///      `settleProtocolPayment` on a non-CDT vault (USDC→CDT), with a settable
    ///      HP-13 utilization fee so tests can assert the fee reduces recorded CDT.
    contract MockDrawTracker is ITransmuterDrawTracker {
        MockToken public immutable cdt;
        MockToken public immutable usdc;
        mapping(address => uint256) public drawn;
        mapping(address => uint256) public retired;
        uint256 public feeWad; // simulated utilization fee (WAD fraction of amount)

        constructor(MockToken c, MockToken u) {
            cdt = c;
            usdc = u;
        }

        function setFeeWad(uint256 w) external {
            feeWad = w;
        }

        function drawForVault(uint256 cdtIn) external override returns (uint256 usdcOut) {
            cdt.transferFrom(msg.sender, address(this), cdtIn);
            usdcOut = cdtIn; // 1:1
            drawn[msg.sender] += cdtIn;
            usdc.mint(msg.sender, usdcOut);
        }

        function retireForVault(uint256 usdcIn) external override returns (uint256 cdtOut) {
            usdc.transferFrom(msg.sender, address(this), usdcIn);
            cdtOut = usdcIn;
            retired[msg.sender] += usdcIn;
            cdt.mint(msg.sender, cdtOut);
        }

        function convertRecallForVault(uint256 usdcIn) external override returns (uint256 cdtOut) {
            usdc.transferFrom(msg.sender, address(this), usdcIn);
            cdtOut = usdcIn;
            cdt.mint(msg.sender, cdtOut);
        }

        /// @notice Public transmute path. `cdtIn=false` ⇒ USDC in / CDT out (the
        ///         settle-payment conversion direction), fee applied to output.
        function transmute(bool cdtIn, uint256 amount, address recipient)
            external
            returns (uint256 received, uint256 fee)
        {
            address rcpt = recipient == address(0) ? msg.sender : recipient;
            fee = (amount * feeWad) / 1e18;
            received = amount - fee;
            if (cdtIn) {
                cdt.transferFrom(msg.sender, address(this), amount);
                usdc.mint(rcpt, received);
            } else {
                usdc.transferFrom(msg.sender, address(this), amount);
                cdt.mint(rcpt, received);
            }
        }

        function drawnOf(address v) external view override returns (uint256) {
            return drawn[v];
        }

        function retiredOf(address v) external view override returns (uint256) {
            return retired[v];
        }

        function liveVaultExposure(address v) external view override returns (uint256) {
            uint256 d = drawn[v];
            uint256 r = retired[v];
            return d > r ? d - r : 0;
        }

        function currentUtilizationFeeWad() external pure override returns (uint256) {
            return 0;
        }
    }

    /// @dev MockVenue variant exposing the sUSDe-style cooling surface: the raw
    ///      `coolingAssets` field is what the VaultLens cooling probe reads
    ///      (docs/LENS-MIGRATION-MAP.md — the venue-side `pendingUnstake()` view
    ///      is retired in the same wave).
    contract MockCoolingVenue is MockVenue {
        uint256 public coolingAssets;

        constructor(IERC20 u) MockVenue(u) {}

        function setCooling(uint256 amt) external {
            coolingAssets = amt;
        }

        /// @dev Legacy venue-side view (same figure), kept so the parity test can
        ///      compare the retired CuratorVault.liquidityBands probe against the
        ///      lens's `coolingAssets` probe on one venue.
        function pendingUnstake() external view returns (uint256, uint256, bool) {
            return (coolingAssets, 0, false);
        }
    }

    // =====================================================================
    // Test
    // =====================================================================

    contract CuratorVaultTest is Test {
        /// @dev First return value only: the dollars served.
        function _served(uint256 want, uint256 cdtIn, address to) internal returns (uint256 served) {
            (served,) = vault.serveRedemption(want, cdtIn, to);
        }

        MockToken internal cdt;
        MockToken internal usdc;
        MockRegistry internal registry;
        CuratorAllocator internal protocolAllocator;
        MockDrawTracker internal drawTracker;

        CuratorVault internal vault; // USDC-deposit instance
        MockVenue internal venueA;
        MockVenue internal venueB;

        address internal constant OWNER = address(0xA11CE);
        address internal constant CURATOR = address(0xC0FFEE);
        address internal constant ALLOCATOR = address(0xA110C);
        address internal constant GUARDIAN = address(0x6DA2D);
        address internal ENGINE; // deployed MockEngine (returns servedAsset==usdc)
        address internal constant ALICE = address(0x1111);
        address internal constant BOB = address(0x2222);
        address internal constant RANDO = address(0x3333);
        address internal constant REVDIST = address(0xDDDD);

        uint256 internal constant TL = 1 days; // timelock

        VaultLens internal lens;

        function setUp() public {
            vm.warp(30 days);
            lens = new VaultLens();
            cdt = new MockToken("CDT", "CDT");
            usdc = new MockToken("USDC", "USDC");
            registry = new MockRegistry();
            registry.setCdt(address(cdt));
            registry.setRevenueDistributor(REVDIST);
            protocolAllocator = new CuratorAllocator(registry, address(cdt), address(usdc));
            vm.mockCall(address(registry), abi.encodeWithSignature("owner()"), abi.encode(OWNER));
            registry.setCuratorAllocator(address(protocolAllocator));
            drawTracker = new MockDrawTracker(cdt, usdc);
            registry.setTransmuter(address(drawTracker));
            ENGINE = address(new MockEngine(address(usdc)));

            vault = new CuratorVault(
                CuratorVault.CoreParams({
                    owner: OWNER,
                    asset: address(usdc),
                    name: "cvUSDC",
                    symbol: "cvUSDC",
                    cdt: address(cdt),
                    registry: address(registry),
                    drawTracker: address(drawTracker),
                    revenueDistributor: REVDIST,
                    timelock: TL,
                    bufferTargetWad: 0
                }),
                address(new AllowAllDeploymentVaultProvenance()),
                deployCuratorIncentiveFacet()
            );

            venueA = new MockVenue(IERC20(address(usdc)));
            venueB = new MockVenue(IERC20(address(usdc)));

            vm.startPrank(OWNER);
            vault.setCurator(CURATOR);
            vault.setGuardian(GUARDIAN);
            vault.setIsAllocator(ALLOCATOR, true);
            vm.stopPrank();
            vm.prank(CURATOR);
            vault.acceptCurator();

            // Enable both venues. Setting a cap from 0 is a RAISE ⇒ timelocked;
            // submit, warp, then accept. Route supply A→B afterward.
            vm.startPrank(CURATOR);
            vault.submitCap(address(venueA), 1_000_000e18);
            vault.submitCap(address(venueB), 1_000_000e18);
            vm.stopPrank();
            vm.warp(block.timestamp + TL);
            vault.acceptCap(address(venueA));
            vault.acceptCap(address(venueB));
            _setSupplyQueue(_arr(address(venueA), address(venueB)));

            usdc.mint(ALICE, 10_000_000e18);
            usdc.mint(BOB, 10_000_000e18);
            usdc.mint(RANDO, 10_000_000e18);
            cdt.mint(ENGINE, 10_000_000e18);
        }

        // ---------------- helpers ----------------

        function _arr(address a, address b) internal pure returns (address[] memory arr) {
            arr = new address[](2);
            arr[0] = a;
            arr[1] = b;
        }

        function _setSupplyQueue(address[] memory q) internal {
            vm.prank(ALLOCATOR);
            vault.setSupplyQueue(q);
        }

        function _deposit(address user, uint256 amount) internal returns (uint256 shares) {
            vm.startPrank(user);
            usdc.approve(address(protocolAllocator), amount);
            shares = protocolAllocator.allocate(address(vault), amount);
            vm.stopPrank();
        }

        // ================================================================
        // Deposit walk + caps + try/catch skip
        // ================================================================

        function test_DepositWalksSupplyQueueRespectingCaps() public {
            // Cap venueA at 100 so the rest overflows to venueB.
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 100e18); // immediate lower

            _deposit(ALICE, 300e18);

            assertEq(venueA.totalAssets(), 100e18, "A filled to cap");
            assertEq(venueB.totalAssets(), 200e18, "B took the rest");
            assertEq(vault.idleLedger(), 0, "no idle left");
            assertEq(vault.totalAssets(), 300e18, "totalAssets accounts everything");
        }

        function test_DepositSkipsBrickedVenue() public {
            venueA.setBricked(true); // deposit into A reverts → skipped
            _deposit(ALICE, 300e18);

            assertEq(venueA.totalAssets(), 0, "A skipped");
            assertEq(venueB.totalAssets(), 300e18, "B absorbed all");
            assertEq(vault.totalAssets(), 300e18);
        }

        function test_DepositLeavesIdleWhenAllCapsFull() public {
            vm.startPrank(CURATOR);
            vault.submitCap(address(venueA), 50e18);
            vault.submitCap(address(venueB), 50e18);
            vm.stopPrank();

            _deposit(ALICE, 300e18);
            assertEq(venueA.totalAssets(), 50e18);
            assertEq(venueB.totalAssets(), 50e18);
            assertEq(vault.idleLedger(), 200e18, "overflow stays idle");
            assertEq(vault.totalAssets(), 300e18);
        }

        // ================================================================
        // Withdraw walk
        // ================================================================

        function test_WithdrawWalksWithdrawQueue() public {
            _deposit(ALICE, 300e18); // A:100k-cap so all lands in A actually; cap 1M
            // With 1M caps everything went to venueA (first in supply queue).
            assertEq(venueA.totalAssets(), 300e18);

            uint256 balBefore = usdc.balanceOf(ALICE);
            vm.prank(ALICE);
            vault.withdraw(120e18, ALICE, ALICE);

            assertEq(usdc.balanceOf(ALICE) - balBefore, 120e18, "served in full");
            assertEq(vault.totalAssets(), 180e18);
        }

        function test_WithdrawBoundedByLiquidity() public {
            _deposit(ALICE, 300e18);
            // Brick venueA so its liquidity is unreachable → maxWithdraw shrinks.
            venueA.setBricked(true);
            assertEq(vault.maxWithdraw(ALICE), 0, "no reachable liquidity");
            vm.prank(ALICE);
            vm.expectRevert();
            vault.withdraw(1e18, ALICE, ALICE);
        }

        // ================================================================
        // Below-target buffer top-up on withdrawal (A2, owner ruling)
        // ================================================================

        function test_WithdrawTopsUpBufferBelowTarget() public {
            vm.prank(CURATOR);
            vault.setBufferTargetWad(0.1e18); // 10%
            _deposit(ALICE, 300e18); // all deployed to venueA, idle 0
            assertEq(vault.idleLedger(), 0, "precondition: nothing idle");

            uint256 balBefore = usdc.balanceOf(ALICE);
            vm.prank(ALICE);
            vault.withdraw(120e18, ALICE, ALICE);

            assertEq(usdc.balanceOf(ALICE) - balBefore, 120e18, "served in full");
            // TA now 180; 10% target = 18 auto-pulled from the venue into idle.
            assertEq(vault.totalAssets(), 180e18, "totalAssets drift");
            assertEq(vault.idleLedger(), 18e18, "buffer not topped up to target");
            assertEq(venueA.totalAssets(), 162e18, "venue not tapped for top-up");
        }

        function test_WithdrawNoTopUpWhenBufferTargetZero() public {
            _deposit(ALICE, 300e18); // default bufferTargetWad == 0
            vm.prank(ALICE);
            vault.withdraw(120e18, ALICE, ALICE);
            // No target ⇒ no reserve pulled; idle returns to 0 after the exit.
            assertEq(vault.idleLedger(), 0, "unexpected top-up with zero target");
            assertEq(venueA.totalAssets(), 180e18, "venue over-tapped");
        }

        function test_WithdrawTopUpIsBestEffortWhenShort() public {
            vm.prank(CURATOR);
            vault.setBufferTargetWad(0.5e18); // 50% target, cannot be fully met
            _deposit(ALICE, 300e18);
            // Withdraw most of it; the top-up wants 50% of the remaining TA but the
            // venue only holds what's left — must not revert, best-effort.
            uint256 balBefore = usdc.balanceOf(ALICE);
            vm.prank(ALICE);
            vault.withdraw(200e18, ALICE, ALICE);
            assertEq(usdc.balanceOf(ALICE) - balBefore, 200e18, "served in full");
            // TA=100, target=50, venue had 100 after the 200 pull path → tops up 50.
            assertEq(vault.idleLedger(), 50e18, "top-up should take what it can");
        }

        // ================================================================
        // Liquidity bands view (B4)
        // ================================================================

        function test_LiquidityBands_splitsInstantCoolingIlliquid() public {
            _deposit(ALICE, 300e18); // all to venueA (MockVenue: no cooling surface)
            (uint256 instant, uint256 cooling, uint256 illiquid) = lens.liquidityBands(address(vault));
            assertEq(cooling, 0, "MockVenue lacks pendingUnstake: 0 cooling");
            assertEq(instant, vault.instantLiquidity(), "instant band mismatch");
            assertEq(illiquid, 0, "all liquid: nothing structurally illiquid");
            assertApproxEqAbs(instant, 300e18, 1, "instant should cover the position");
        }

        /// @dev The `code.length` pre-check path: a code-less address in the
        ///      withdrawQueue must contribute 0 to every band WITHOUT reverting.
        function test_LiquidityBands_codelessVenueContributesZeroNoRevert() public {
            address ghost = address(0xBEEF);
            assertEq(ghost.code.length, 0, "ghost must be code-less");
            vm.prank(CURATOR);
            vault.submitCap(ghost, 1000e18);
            vm.warp(block.timestamp + TL);
            vault.acceptCap(ghost); // now in withdrawQueue
            _deposit(ALICE, 300e18);

            // Must not revert despite the code-less queue entry.
            (uint256 instant, uint256 cooling, uint256 illiquid) = lens.liquidityBands(address(vault));
            assertEq(cooling, 0, "code-less venue must contribute 0 cooling");
            assertEq(instant, vault.instantLiquidity(), "instant band mismatch");
            assertEq(illiquid, 0, "code-less venue must not inflate the illiquid band");
        }

        /// @dev Wave-1 lens parity (docs/LENS-MIGRATION-MAP.md): the lens must
        ///      report EXACTLY what the on-vault views report, across the plain,
        ///      code-less-venue and cooling-venue paths, before the on-vault
        ///      views are retired.
        function test_lens_liquidityBandsAndPendingPayment() public {
            registry.setDeclaredRate(address(vault), 1e17); // 10%
            registry.setAprAllowance(address(vault), 10e18, 0);
            _deposit(ALICE, 1000e18);
            _accrueVenueYield(venueA, 100e18);
            assertEq(lens.pendingProtocolPayment(address(vault)), 10e18, "10% of the 100 gain over the snapshot");

            (uint256 i0, uint256 c0, uint256 il0) = lens.liquidityBands(address(vault));
            assertEq(i0, vault.instantLiquidity(), "instant band == instantLiquidity");
            assertEq(c0, 0, "MockVenue lacks a cooling surface: 0 cooling");
            assertEq(il0, 0, "all liquid: nothing structurally illiquid");

            // Code-less queue entry: the lens pre-check path contributes 0.
            address ghost = address(0xBEEF);
            vm.prank(CURATOR);
            vault.submitCap(ghost, 1000e18);
            skip(TL);
            vault.acceptCap(ghost);

            // Cooling venue: the lens probes the raw coolingAssets field (the
            // venue-side pendingUnstake() view is retired in the same wave).
            MockCoolingVenue cool = new MockCoolingVenue(IERC20(address(usdc)));
            vm.prank(CURATOR);
            vault.submitCap(address(cool), 1000e18);
            skip(TL);
            vault.acceptCap(address(cool));
            cool.setCooling(40e18);

            (uint256 i1, uint256 c1, uint256 il1) = lens.liquidityBands(address(vault));
            assertEq(c1, 40e18, "cooling band reads the cooling venue");
            assertEq(i1, vault.instantLiquidity(), "instant band == instantLiquidity (mixed queue)");
            // Venue-wide cooling exceeds this vault's stake in it: floored at 0.
            assertEq(il1, 0, "illiquid band floors at 0");

            // Loss: pending payment floors at 0.
            venueA.takeLoss(200e18);
            assertEq(lens.pendingProtocolPayment(address(vault)), 0, "no pending on loss");
        }

        function test_LensPendingPaymentUsesAprAllowanceAndGainCap() public {
            _deposit(ALICE, 1000e18);
            _accrueVenueYield(venueA, 100e18);

            registry.setAprAllowance(address(vault), 7e18, 0);
            assertEq(lens.pendingProtocolPayment(address(vault)), 7e18, "allowance binds");

            registry.setAprAllowance(address(vault), 200e18, 0);
            assertEq(lens.pendingProtocolPayment(address(vault)), 100e18, "gain binds");
        }

        // ================================================================
        // Reallocate net-zero
        // ================================================================

        function test_ReallocateNetZeroMovesBetweenVenues() public {
            _deposit(ALICE, 300e18); // all in venueA
            assertEq(venueA.totalAssets(), 300e18);
            assertEq(venueB.totalAssets(), 0);

            CuratorVault.Reallocation[] memory r = new CuratorVault.Reallocation[](2);
            r[0] = CuratorVault.Reallocation({venue: address(venueA), targetAssets: 200e18}); // -100
            r[1] = CuratorVault.Reallocation({venue: address(venueB), targetAssets: 100e18}); // +100

            vm.prank(ALLOCATOR);
            vault.reallocate(r);

            assertEq(venueA.totalAssets(), 200e18);
            assertEq(venueB.totalAssets(), 100e18);
            assertEq(vault.totalAssets(), 300e18);
            assertEq(vault.idleLedger(), 0, "net-zero: no idle residue");
        }

        function test_ReallocateRevertsOnNetDrift() public {
            _deposit(ALICE, 300e18);
            // Only withdraw, no matching supply → net drift.
            CuratorVault.Reallocation[] memory r = new CuratorVault.Reallocation[](1);
            r[0] = CuratorVault.Reallocation({venue: address(venueA), targetAssets: 100e18}); // -200

            vm.prank(ALLOCATOR);
            vm.expectRevert(abi.encodeWithSelector(CuratorVault.ReallocationNotNetZero.selector, 200e18, 0));
            vault.reallocate(r);
        }

        function test_ReallocateAuth() public {
            CuratorVault.Reallocation[] memory r = new CuratorVault.Reallocation[](0);
            vm.prank(RANDO);
            vm.expectRevert(CuratorVault.NotAllocator.selector);
            vault.reallocate(r);
        }

        // ================================================================
        // settleProtocolPayment (HP-30/34/38c)
        // ================================================================

        function test_SettleHappyPathThenNoop() public {
            registry.setDeclaredRate(address(vault), 1e17); // 10%
            registry.setAprAllowance(address(vault), 10e18, 0);
            _deposit(ALICE, 1000e18); // baseline = 1000

            // Venue yields 100.
            _accrueVenueYield(venueA, 100e18);
            assertEq(vault.totalAssets(), 1100e18);
            assertEq(lens.pendingProtocolPayment(address(vault)), 10e18, "10% of 100 gain");

            // Non-CDT (USDC) vault: the 10 USDC payment is force-converted to CDT
            // (owner ruling 2026-07-21) and REVDIST is funded in CDT, not USDC.
            uint256 rdBefore = cdt.balanceOf(REVDIST);
            // Permissionless crank by a rando.
            vm.prank(RANDO);
            uint256 paid = vault.settleProtocolPayment();

            assertEq(paid, 10e18, "paid 10% of gain (CDT, fee 0)");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, 10e18, "revdist funded in CDT");
            assertEq(usdc.balanceOf(REVDIST), 0, "no USDC handed to revdist");
            assertEq(registry.totalRecorded(address(vault)), 10e18, "recorded CDT");
            assertEq(vault.totalAssets(), 1090e18, "assets reduced by payment");

            // Second call: no new gain → no-op returns 0.
            uint256 paid2 = vault.settleProtocolPayment();
            assertEq(paid2, 0, "no-op on zero gain");
            assertEq(registry.recordCalls(), 1, "no second record");
        }

        function test_SettleRevertRollsBackAllowanceConsumption() public {
            registry.setDeclaredRate(address(vault), type(uint256).max);
            registry.setAprAllowance(address(vault), 10e18, 123);
            _deposit(ALICE, 1000e18);
            _accrueVenueYield(venueA, 100e18);
            uint256 snapshot = vault.lastSettledAssets();
            uint256 rdBefore = cdt.balanceOf(REVDIST);
            registry.setRevertRecord(true);

            vm.prank(RANDO);
            vm.expectRevert(bytes("record revert"));
            vault.settleProtocolPayment();

            assertEq(registry.accruedAprAllowance(address(vault)), 10e18, "consumption rolled back");
            assertEq(registry.aprAllowanceRemainder(address(vault)), 123, "remainder unchanged");
            assertEq(registry.consumeCalls(), 0, "consume write rolled back");
            assertEq(vault.lastSettledAssets(), snapshot, "gain not recognized on revert");
            assertEq(cdt.balanceOf(REVDIST), rdBefore, "payment transfer rolled back");
        }

        function test_SettleNoChargeOnLossThenRecovery() public {
            registry.setDeclaredRate(address(vault), 2e17); // 20%
            registry.setAprAllowance(address(vault), 20e18, 0);
            _deposit(ALICE, 1000e18);

            _accrueVenueYield(venueA, 100e18); // +100 → 1100
            vm.prank(RANDO);
            vault.settleProtocolPayment(); // pays 20 → snapshot 1080

            // Loss: venue drops 200 → totalAssets 880 (< snapshot 1080).
            venueA.takeLoss(200e18);
            assertEq(lens.pendingProtocolPayment(address(vault)), 0, "no pending on loss");
            vm.prank(RANDO);
            uint256 onLoss = vault.settleProtocolPayment();
            assertEq(onLoss, 0, "no charge on loss");

            // Recovery back above the snapshot: yield +300 → 1180 (snapshot 1080).
            _accrueVenueYield(venueA, 300e18);
            // gain measured from snapshot floor = 1180 - 1080 = 100 → 20% = 20.
            registry.setAprAllowance(address(vault), 20e18, 0);
            assertEq(lens.pendingProtocolPayment(address(vault)), 20e18, "charged from snapshot floor");
            vm.prank(RANDO);
            uint256 onRecovery = vault.settleProtocolPayment();
            assertEq(onRecovery, 20e18, "recovery charged on new highs only");
        }

        function test_SettleZeroRateRecognizesGainWithoutPaying() public {
            registry.setDeclaredRate(address(vault), 0);
            _deposit(ALICE, 1000e18);
            _accrueVenueYield(venueA, 100e18);
            vm.prank(RANDO);
            uint256 paid = vault.settleProtocolPayment();
            assertEq(paid, 0);
            assertEq(registry.recordCalls(), 0, "nothing recorded");
            // Snapshot advanced so a later rate change doesn't retroactively bill.
            assertEq(lens.pendingProtocolPayment(address(vault)), 0);
        }

        function test_DepositDoesNotCountAsGain() public {
            registry.setDeclaredRate(address(vault), 5e17); // 50%
            _deposit(ALICE, 1000e18);
            // Pure principal inflow must not be billable.
            _deposit(BOB, 500e18);
            assertEq(lens.pendingProtocolPayment(address(vault)), 0, "principal is not gain");
            vm.prank(RANDO);
            assertEq(vault.settleProtocolPayment(), 0);
        }

        function test_ZeroGainSettlementPreservesAprAllowanceHorizon() public {
            _deposit(ALICE, 1000e18);
            registry.setAprAllowance(address(vault), 77e18, 123);
            uint256 checkpointsBefore = registry.checkpointCalls();

            vm.prank(RANDO);
            assertEq(vault.settleProtocolPayment(), 0, "zero gain is a no-op");

            assertEq(registry.checkpointCalls(), checkpointsBefore + 1, "allowance checkpointed first");
            assertEq(registry.accruedAprAllowance(address(vault)), 77e18, "allowance preserved");
            assertEq(registry.aprAllowanceRemainder(address(vault)), 123, "remainder preserved");
        }

        /// @notice Non-CDT (USDC) vault: the deposit-asset payment is force-
        ///         converted to CDT via the public transmute path, and the HP-13
        ///         utilization fee reduces the CDT that is recorded (owner ruling
        ///         2026-07-21). recordPayment must receive the CDT amount, NOT the
        ///         raw USDC `actual`.
        function test_SettleNonCdtConvertsToCdtNetOfFee() public {
            registry.setDeclaredRate(address(vault), 1e17); // 10%
            registry.setAprAllowance(address(vault), 10e18, 0);
            _deposit(ALICE, 1000e18);
            _accrueVenueYield(venueA, 100e18); // +100 gain
            // Simulate a 10% HP-13 utilization fee on the USDC→CDT conversion.
            drawTracker.setFeeWad(1e17);

            uint256 rdCdtBefore = cdt.balanceOf(REVDIST);
            vm.prank(RANDO);
            uint256 paid = vault.settleProtocolPayment();

            // pay = 10% of 100 = 10 USDC; converted at a 10% fee ⇒ 9 CDT.
            assertEq(paid, 9e18, "CDT received net of the utilization fee");
            assertEq(cdt.balanceOf(REVDIST) - rdCdtBefore, 9e18, "revdist funded in CDT net of fee");
            assertEq(registry.totalRecorded(address(vault)), 9e18, "recorded the CDT amount, not the 10 USDC");
            assertEq(usdc.balanceOf(REVDIST), 0, "no USDC handed to revdist");
            // The 10 USDC left idle (converted); totalAssets drops by the full 10.
            assertEq(vault.totalAssets(), 1090e18, "assets reduced by the gathered payment");
        }

        /// @notice CDT-denominated instance (`asset()==cdt`): the gathered payment
        ///         IS CDT — transfer + record directly with NO transmute conversion.
        function test_SettleCdtVaultRecordsDirectlyNoConversion() public {
            (CuratorVault cVault, MockVenue cVenue) = _newCdtVault();
            registry.setDeclaredRate(address(cVault), 2e17); // 20%
            registry.setAprAllowance(address(cVault), 20e18, 0);

            // Deposit 1000 CDT.
            cdt.mint(ALICE, 1000e18);
            vm.startPrank(ALICE);
            cdt.approve(address(protocolAllocator), 1000e18);
            protocolAllocator.allocate(address(cVault), 1000e18);
            vm.stopPrank();

            // Venue yields 100 CDT.
            cdt.mint(address(this), 100e18);
            cdt.approve(address(cVenue), 100e18);
            cVenue.accrueYield(100e18);
            assertEq(cVault.totalAssets(), 1100e18);

            uint256 rdBefore = cdt.balanceOf(REVDIST);
            uint256 drawnBefore = drawTracker.drawnOf(address(cVault));
            vm.prank(RANDO);
            uint256 paid = cVault.settleProtocolPayment();

            assertEq(paid, 20e18, "20% of 100 CDT gain, no fee");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, 20e18, "revdist funded directly in CDT");
            assertEq(registry.totalRecorded(address(cVault)), 20e18, "recorded CDT");
            // The conversion rail was NEVER touched for a CDT vault.
            assertEq(drawTracker.drawnOf(address(cVault)), drawnBefore, "no draw/transmute for CDT vault");
        }

        // ================================================================
        // serveRedemption (HP-3)
        // ================================================================

        function test_ServeRedemptionPartialFillAndBufferCredit() public {
            _wireEngine();
            _deposit(ALICE, 300e18); // liquidity in venueA

            // Engine allocates 500 USDC / 500 CDT (more than the 300 available).
            // Partial fill of 300; G2: ONLY the 300 CDT matching the served USDC is
            // pulled + credited (the unserved 200 is never taken — no leak).
            uint256 bobBefore = usdc.balanceOf(BOB);
            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 500e18);
            (uint256 served,) = vault.serveRedemption(500e18, 500e18, BOB);
            vm.stopPrank();

            assertEq(served, 300e18, "partial fill = available liquidity");
            assertEq(usdc.balanceOf(BOB) - bobBefore, 300e18, "lender got USDC");
            assertEq(vault.bufferBalance(), 300e18, "only served CDT credited (G2: no leak)");
            // Position not closed: shares intact.
            assertGt(vault.balanceOf(ALICE), 0, "position not closed");
        }

        function test_RepayUserDebt_CodelessDrawTracker_ServesBufferOnly() public {
            _deposit(ALICE, 300e18);
            _creditBuffer(vault, 100e18);
            MockCanonicalCdpEngineSource cdpSource =
                new MockCanonicalCdpEngineSource(ENGINE, address(protocolAllocator));
            vm.startPrank(OWNER);
            protocolAllocator.setCdp(address(cdpSource));
            vault.setCdpContract(address(cdpSource));
            vm.stopPrank();
            vm.etch(address(drawTracker), hex"");

            uint256 idleBefore = vault.idleLedger();
            uint256 vaultUsdcBefore = usdc.balanceOf(address(vault));
            uint256 venueSharesBefore = venueA.balanceOf(address(vault));
            uint256 engineBefore = cdt.balanceOf(ENGINE);
            vm.prank(ENGINE);
            uint256 sent = vault.repayUserDebt(ALICE, 200e18);

            assertEq(sent, 100e18, "only the existing CDT buffer is served");
            assertEq(cdt.balanceOf(ENGINE) - engineBefore, 100e18, "buffer reaches the engine");
            assertEq(vault.cdtBufferLedger(), 0, "served buffer is debited");
            assertEq(vault.idleLedger(), idleBefore, "paired asset is not debited for a skipped conversion");
            assertEq(usdc.balanceOf(address(vault)), vaultUsdcBefore, "idle paired tokens stay put");
            assertEq(venueA.balanceOf(address(vault)), venueSharesBefore, "venue shares stay put");
        }

        function test_RepayUserDebt_CodelessDrawTracker_ZeroBufferIsNoOp() public {
            _deposit(ALICE, 300e18);
            MockCanonicalCdpEngineSource cdpSource =
                new MockCanonicalCdpEngineSource(ENGINE, address(protocolAllocator));
            vm.startPrank(OWNER);
            protocolAllocator.setCdp(address(cdpSource));
            vault.setCdpContract(address(cdpSource));
            vm.stopPrank();
            vm.etch(address(drawTracker), hex"");

            uint256 idleBefore = vault.idleLedger();
            uint256 vaultUsdcBefore = usdc.balanceOf(address(vault));
            uint256 venueSharesBefore = venueA.balanceOf(address(vault));
            uint256 sharesBefore = vault.balanceOf(ALICE);
            uint256 principalBefore = vault.depositPrincipal(ALICE);
            vm.prank(ENGINE);
            uint256 sent = vault.repayUserDebt(ALICE, 100e18);

            assertEq(sent, 0, "no conversion means no CDT service");
            assertEq(vault.idleLedger(), idleBefore, "idle ledger is untouched");
            assertEq(vault.balanceOf(ALICE), sharesBefore, "no shares burn on a no-op");
            assertEq(vault.depositPrincipal(ALICE), principalBefore, "principal is untouched");
            assertEq(usdc.balanceOf(address(vault)), vaultUsdcBefore, "idle paired tokens stay put");
            assertEq(venueA.balanceOf(address(vault)), venueSharesBefore, "venue shares stay put");
        }

        function test_Phi_PartialFillProratesWithholdingOnActualService() public {
            _wireEngine();
            _deposit(ALICE, 300e18);
            uint256 engineBefore = cdt.balanceOf(ENGINE);
            uint256 bobBefore = usdc.balanceOf(BOB);
            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 475e18);
            (uint256 served,) = vault.serveRedemption(500e18, 475e18, BOB);
            vm.stopPrank();

            assertEq(served, 300e18);
            assertEq(usdc.balanceOf(BOB) - bobBefore, 300e18, "lender receives actual service at par");
            assertEq(vault.bufferBalance(), 285e18, "5% phi charged on actual 300 served");
            assertEq(engineBefore - cdt.balanceOf(ENGINE), 285e18, "engine pays vault net of proportional phi");
        }

        /// @dev Exploit tripwire: a CDT drain that bypasses the buffer ledger is
        ///      detected on the next money path (held < tracked ⇒ revert).
        function test_Guard_TripsOnCdtBufferDrain() public {
            _wireEngine();
            _deposit(ALICE, 300e18);
            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 300e18);
            vault.serveRedemption(300e18, 300e18, BOB);
            vm.stopPrank();
            assertEq(vault.bufferBalance(), 300e18);

            deal(address(cdt), address(vault), 100e18); // drain 200 CDT past the ledger
            usdc.mint(ALICE, 10e18);
            vm.startPrank(ALICE);
            usdc.approve(address(protocolAllocator), 10e18);
            vm.expectRevert(abi.encodeWithSelector(CuratorVault.HeldLedgerMismatch.selector, 100e18, 300e18));
            protocolAllocator.allocate(address(vault), 10e18);
            vm.stopPrank();
        }

        /// @dev Symmetric tripwire for the DEPOSIT-ASSET (idle) ledger: a USDC drain
        ///      below `idleLedger` is caught on the next money path (assetHeld <
        ///      tracked ⇒ revert). Kills the _checkHeldLedgers asset-side ROR mutant
        ///      (the CDT side is covered by test_Guard_TripsOnCdtBufferDrain).
        function test_Guard_TripsOnIdleAssetDrain() public {
            // Empty supply queue so the deposit stays as idle asset in the vault
            // (no venue absorbs it) and assetHeld == idleLedger to start.
            vm.prank(ALLOCATOR);
            vault.setSupplyQueue(new address[](0));
            _deposit(ALICE, 100e18);
            assertEq(vault.idleLedger(), 100e18);
            assertEq(usdc.balanceOf(address(vault)), 100e18);

            // Drain 60 USDC past the ledger (idle now over-states the real balance).
            deal(address(usdc), address(vault), 40e18);

            // The next money path detects held(40+10) < tracked(100+10) and reverts.
            usdc.mint(ALICE, 10e18);
            vm.startPrank(ALICE);
            usdc.approve(address(protocolAllocator), 10e18);
            vm.expectRevert(abi.encodeWithSelector(CuratorVault.HeldLedgerMismatch.selector, 50e18, 110e18));
            protocolAllocator.allocate(address(vault), 10e18);
            vm.stopPrank();
        }

        function test_ServeRedemptionAuth() public {
            _wireEngine();
            vm.prank(RANDO);
            vm.expectRevert(CuratorVault.NotRedemptionEngine.selector);
            vault.serveRedemption(1e18, 1e18, BOB);
        }

        function test_ServeRedemptionRevertsBeforeWired() public {
            // redemptionEngine still zero → any caller rejected.
            vm.prank(RANDO);
            vm.expectRevert(CuratorVault.NotRedemptionEngine.selector);
            vault.serveRedemption(1e18, 1e18, BOB);
        }

        function test_RedemptionEngineSourcedFromRegistry() public {
            // G1: the vault reads the engine from the registry — no per-vault setter.
            // A non-engine caller is rejected even after the registry wires ENGINE.
            registry.wireEngine(ENGINE);
            vm.prank(RANDO);
            vm.expectRevert(CuratorVault.NotRedemptionEngine.selector);
            vault.serveRedemption(1e18, 1e18, BOB);
            // Re-wiring the registry (single source of truth) moves auth atomically.
            registry.wireEngine(RANDO);
            vm.prank(ENGINE);
            vm.expectRevert(CuratorVault.NotRedemptionEngine.selector);
            vault.serveRedemption(1e18, 1e18, BOB);
        }

        function test_RedemptionFailureTimesOutExactVenueWhileHealthySiblingServes() public {
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 100e18);
            _deposit(ALICE, 200e18);
            assertEq(venueA.totalAssets(), 100e18);
            assertEq(venueB.totalAssets(), 100e18);

            _wireEngine();
            venueA.setBricked(true);
            uint256 failedAt = block.timestamp;
            uint256 bobBefore = usdc.balanceOf(BOB);
            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 200e18);
            (uint256 served,) = vault.serveRedemption(200e18, 200e18, BOB);
            vm.stopPrank();

            assertEq(served, 100e18, "healthy sibling still serves");
            assertEq(usdc.balanceOf(BOB) - bobBefore, 100e18);
            assertEq(
                vault.venueRedemptionRetryAt(address(venueA)), failedAt + 12 hours, "failure is keyed to exact child"
            );
            assertEq(vault.venueRedemptionRetryAt(address(venueB)), 0, "CV remains usable");
            assertEq(venueA.totalAssets(), 100e18, "failed child position preserved");
            assertEq(venueB.totalAssets(), 0, "healthy child funded service");
        }

        function test_PositiveQuoteWithZeroDeliveryTimesOutExactVenue() public {
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 100e18);
            _deposit(ALICE, 100e18);
            _wireEngine();
            venueA.setZeroDelivery(true);

            uint256 failedAt = block.timestamp;
            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 100e18);
            assertEq(_served(100e18, 100e18, BOB), 0);
            vm.stopPrank();

            assertEq(vault.venueRedemptionRetryAt(address(venueA)), failedAt + 12 hours);
            assertEq(venueA.totalAssets(), 100e18, "zero-delivery child position remains intact");
            assertEq(vault.venueRedemptionRetryAt(address(venueB)), 0);
        }

        function test_ZeroLiquidityVenueIsNotMislabeledAsFailed() public {
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 0);
            _deposit(ALICE, 100e18);
            assertEq(venueA.balanceOf(address(vault)), 0, "first child is honestly empty");
            assertEq(venueB.totalAssets(), 100e18);

            _wireEngine();
            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 100e18);
            (uint256 served,) = vault.serveRedemption(100e18, 100e18, BOB);
            vm.stopPrank();

            assertEq(served, 100e18);
            assertEq(vault.venueRedemptionRetryAt(address(venueA)), 0);
            assertEq(vault.venueRedemptionRetryAt(address(venueB)), 0);
        }

        function test_BoundedRedemptionCursorLetsHealthyTailServeNextCall() public {
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 0);
            _deposit(ALICE, 100e18);
            assertEq(venueA.balanceOf(address(vault)), 0, "head is honestly empty");
            assertEq(venueB.totalAssets(), 100e18, "tail holds redeemable liquidity");
            _wireEngine();
            // Consume most of the facet's bounded maxWithdraw probe without
            // reverting, making the first-call tail cutoff deterministic.
            venueA.setMaxWithdrawGasFloor(15_000);

            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 100e18);
            (bool ok, bytes memory ret) =
                address(vault).call{gas: 400_000}(abi.encodeCall(CuratorVault.serveRedemption, (100e18, 100e18, BOB)));
            vm.stopPrank();
            assertTrue(ok, "bounded first walk completes");
            (uint256 cutServed, uint256 cutMissed) = abi.decode(ret, (uint256, uint256));
            assertEq(cutServed, 0, "tail is deferred by the gas reserve");
            assertEq(cutMissed, 0, "money the call had no gas to reach is no miss (Q295)");
            assertEq(vault.venueRedemptionRetryAt(address(venueA)), 0, "honest empty head is not failed");

            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 100e18);
            assertEq(_served(100e18, 100e18, BOB), 100e18, "next walk resumes at healthy tail");
            vm.stopPrank();
        }

        function test_RedemptionVenueRetryAtExactTwelveHourBoundary() public {
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 100e18);
            _deposit(ALICE, 100e18);
            _wireEngine();
            venueA.setBricked(true);

            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 100e18);
            assertEq(_served(100e18, 100e18, BOB), 0);
            vm.stopPrank();
            uint64 retryAt = vault.venueRedemptionRetryAt(address(venueA));

            venueA.setBricked(false);
            vm.warp(uint256(retryAt) - 1);
            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 100e18);
            assertEq(_served(100e18, 100e18, BOB), 0, "still skipped at 12h-1");
            vm.stopPrank();
            assertEq(vault.venueRedemptionRetryAt(address(venueA)), retryAt, "skip does not roll deadline");

            vm.warp(retryAt);
            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 100e18);
            assertEq(_served(100e18, 100e18, BOB), 100e18, "retry allowed at exact boundary");
            vm.stopPrank();
            assertEq(vault.venueRedemptionRetryAt(address(venueA)), 0, "successful retry clears mark");
        }

        // ================================================================
        // Buffer rebalance (HP-11) — USDC instance uses the draw tracker
        // ================================================================

        function test_RebalanceBufferConvertsExcessCdtToVenue() public {
            _wireEngine();
            _deposit(ALICE, 300e18);
            vm.prank(CURATOR);
            vault.setBufferTargetWad(0); // target 0 → all buffer is excess

            // Credit the buffer via a redemption. Allocated 400 CDT but only 300
            // USDC is available ⇒ G2 pulls just the 300 CDT matching what's served.
            vm.startPrank(ENGINE);
            cdt.approve(address(vault), 400e18);
            uint256 engineCdtBefore = cdt.balanceOf(ENGINE);
            vault.serveRedemption(300e18, 400e18, BOB);
            vm.stopPrank();
            assertEq(vault.bufferBalance(), 300e18);
            assertEq(engineCdtBefore - cdt.balanceOf(ENGINE), 300e18, "surplus CDT remains with the engine");

            uint256 taBefore = vault.totalAssets();
            vault.rebalanceBuffer(); // permissionless

            assertEq(vault.bufferBalance(), 0, "buffer drained to venues");
            // 300 CDT → 300 USDC (1:1 mock) deployed into venues.
            assertEq(vault.totalAssets(), taBefore, "value neutral (1:1 draw)");
            assertGt(venueA.totalAssets() + venueB.totalAssets(), 0, "deployed to venues");
        }

        // ================================================================
        // Non-transferable shares
        // ================================================================

        function test_SharesNonTransferable() public {
            _deposit(ALICE, 100e18);
            vm.prank(ALICE);
            vm.expectRevert(CuratorVault.SharesNotTransferable.selector);
            vault.transfer(BOB, 1e18);

            vm.prank(ALICE);
            vm.expectRevert(CuratorVault.SharesNotTransferable.selector);
            vault.approve(BOB, 1e18);

            vm.prank(ALICE);
            vm.expectRevert(CuratorVault.SharesNotTransferable.selector);
            vault.transferFrom(ALICE, BOB, 1e18);
        }

        // ================================================================
        // Timelocked cap RAISE vs immediate lower
        // ================================================================

        function test_CapRaiseIsTimelockedLowerImmediate() public {
            // Lower is immediate.
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 10e18);
            assertEq(vault.venueCap(address(venueA)), 10e18, "lower immediate");

            // Raise is pending; not applied until the timelock elapses.
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 500e18);
            assertEq(vault.venueCap(address(venueA)), 10e18, "raise still pending");

            // Too early → reverts.
            vm.expectRevert(CuratorVault.TimelockNotElapsed.selector);
            vault.acceptCap(address(venueA));

            vm.warp(block.timestamp + TL);
            vault.acceptCap(address(venueA)); // permissionless accept
            assertEq(vault.venueCap(address(venueA)), 500e18, "raise applied");
        }

        function test_GuardianRevokesPendingCapRaise() public {
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 500e18); // pending raise from 1M? no: current 1M
            // venueA cap is 1M from setUp; 500e18 < 1M ⇒ that was an immediate lower.
            // Submit a genuine raise instead:
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 2_000_000e18);
            (uint192 val,) = vault.pendingCap(address(venueA));
            assertEq(val, 2_000_000e18, "pending raise queued");

            // Guardian revokes (revoke-only).
            vm.prank(GUARDIAN);
            vault.revokePendingCap(address(venueA));
            (uint192 val2, uint64 validAt2) = vault.pendingCap(address(venueA));
            assertEq(val2, 0);
            assertEq(validAt2, 0);

            // After revoke there is nothing to accept.
            vm.warp(block.timestamp + TL);
            vm.expectRevert(abi.encodeWithSelector(CuratorVault.NoPendingCap.selector, address(venueA)));
            vault.acceptCap(address(venueA));
        }

        // ================================================================
        // Queue management auth + invariants
        // ================================================================

        function test_SetSupplyQueueRejectsZeroCapVenue() public {
            MockVenue venueC = new MockVenue(IERC20(address(usdc)));
            address[] memory q = new address[](1);
            q[0] = address(venueC); // never capped ⇒ cap 0
            vm.prank(ALLOCATOR);
            vm.expectRevert(abi.encodeWithSelector(CuratorVault.ZeroCapVenue.selector, address(venueC)));
            vault.setSupplyQueue(q);
        }

        function test_UpdateWithdrawQueueSupersetInvariant() public {
            _deposit(ALICE, 100e18); // gives venueA a position
            // Try to drop venueA (index 0) while it still holds assets ⇒ revert.
            uint256[] memory idx = new uint256[](1);
            idx[0] = 1; // keep only venueB, drop venueA
            vm.prank(ALLOCATOR);
            vm.expectRevert(abi.encodeWithSelector(CuratorVault.MissingVenue.selector, address(venueA)));
            vault.updateWithdrawQueue(idx);
        }

        function test_UpdateWithdrawQueueDropsRetiredVenue() public {
            // venueB has cap>0; lower it to 0 and it has no position ⇒ droppable.
            vm.prank(CURATOR);
            vault.submitCap(address(venueB), 0);
            uint256[] memory idx = new uint256[](1);
            idx[0] = 0; // keep venueA only
            vm.prank(ALLOCATOR);
            vault.updateWithdrawQueue(idx);
            assertEq(vault.withdrawQueue(0), address(venueA));
            vm.expectRevert();
            vault.withdrawQueue(1); // length now 1
        }

        function test_UpdateWithdrawQueueRejectsReorderDuplicate() public {
            uint256[] memory idx = new uint256[](2);
            idx[0] = 0;
            idx[1] = 0; // duplicate
            vm.prank(ALLOCATOR);
            vm.expectRevert(abi.encodeWithSelector(CuratorVault.DuplicateVenue.selector, address(venueA)));
            vault.updateWithdrawQueue(idx);
        }

        // ================================================================
        // Role auths
        // ================================================================

        function test_RoleAuths() public {
            // Once accepted, only the active curator may propose a successor.
            vm.prank(RANDO);
            vm.expectRevert(CuratorVault.NotCurator.selector);
            vault.setCurator(RANDO);

            // Only curator submits caps.
            vm.prank(RANDO);
            vm.expectRevert(CuratorVault.NotCurator.selector);
            vault.submitCap(address(venueA), 1e18);

            // Only allocator sets queues.
            address[] memory q = new address[](0);
            vm.prank(RANDO);
            vm.expectRevert(CuratorVault.NotAllocator.selector);
            vault.setSupplyQueue(q);

            // Guardian cannot raise caps (revoke-only): submitCap by guardian fails.
            vm.prank(GUARDIAN);
            vm.expectRevert(CuratorVault.NotCurator.selector);
            vault.submitCap(address(venueA), 1e18);
        }

        function test_ConstructorRejectsBadTimelock() public {
            address provenance = address(new AllowAllDeploymentVaultProvenance());
            address incentiveFacet = deployCuratorIncentiveFacet();
            vm.expectRevert(CuratorVault.TimelockOutOfBounds.selector);
            new CuratorVault(
                CuratorVault.CoreParams({
                    owner: OWNER,
                    asset: address(usdc),
                    name: "x",
                    symbol: "x",
                    cdt: address(cdt),
                    registry: address(registry),
                    drawTracker: address(drawTracker),
                    revenueDistributor: REVDIST,
                    timelock: 1 hours, // < MIN_TIMELOCK
                    bufferTargetWad: 0
                }),
                provenance,
                incentiveFacet
            );
        }

        // ================================================================
        // Carry-spine: curator fee leg (declareCuratorFee + 7d gate)
        //   docs/CARRY-SPINE-DESIGN.md §3, ported from a07f8a86.
        // ================================================================

        function test_CuratorFee_OnlyCurator() public {
            vm.prank(RANDO);
            vm.expectRevert(CuratorVault.NotCurator.selector);
            vault.declareCuratorFee(1e17);
        }

        function test_CuratorFee_CapAboveWadReverts() public {
            vm.prank(CURATOR);
            vm.expectRevert(CuratorVault.CuratorFeeTooHigh.selector);
            vault.declareCuratorFee(1e18 + 1);
        }

        function test_CuratorFee_IncreaseIsPendingThenAppliesAfterGate() public {
            // From 0, declaring 50% is an INCREASE ⇒ pending, not immediate.
            vm.prank(CURATOR);
            vault.declareCuratorFee(5e17);
            assertEq(vault.curatorFeeWad(), 0, "increase must not apply immediately");
            (uint192 val, uint64 validAt) = vault.pendingCuratorFee();
            assertEq(val, 5e17, "pending raise queued");
            assertEq(validAt, uint64(block.timestamp + 7 days), "validAt = now + CURATOR_FEE_GATE_S");

            // Before the gate elapses: applyCuratorFee is a no-op.
            vault.applyCuratorFee();
            assertEq(vault.curatorFeeWad(), 0, "still pending before gate");

            // After 7d: applies (permissionless).
            skip(7 days);
            vault.applyCuratorFee();
            assertEq(vault.curatorFeeWad(), 5e17, "applied after gate");
            (uint192 val2, uint64 validAt2) = vault.pendingCuratorFee();
            assertEq(val2, 0, "pending cleared");
            assertEq(validAt2, 0);
        }

        function test_CuratorFee_DecreaseAppliesImmediately() public {
            _activateCuratorFee(5e17); // raise to 50% through the gate
            assertEq(vault.curatorFeeWad(), 5e17);

            // Decrease to 30% is IMMEDIATE and clears any pending.
            vm.prank(CURATOR);
            vault.declareCuratorFee(3e17);
            assertEq(vault.curatorFeeWad(), 3e17, "decrease immediate");
            (uint192 val,) = vault.pendingCuratorFee();
            assertEq(val, 0, "pending cleared on decrease");
        }

        function test_CuratorFee_PendingIncreaseAppliesOnNextSettle() public {
            registry.setDeclaredRate(address(vault), 0); // isolate the curator leg
            vm.prank(CURATOR);
            vault.declareCuratorFee(2e17); // 20% increase → pending
            skip(7 days);
            assertEq(vault.curatorFeeWad(), 0, "not applied until the top of settle");

            _deposit(ALICE, 1000e18);
            _accrueVenueYield(venueA, 100e18); // gain 100
            vm.prank(RANDO);
            vault.settleProtocolPayment();

            // Settle applied the pending fee at its top, then first-loss buffered
            // 20% of 100 for the curator.
            assertEq(vault.curatorFeeWad(), 2e17, "pending applied at top of settle");
            assertEq(vault.feeBufferLedger(), 20e18, "curator fee buffered at the applied rate");
        }

        // ================================================================
        // Carry-spine: three-way split arithmetic in settleProtocolPayment.
        // ================================================================

        function test_Split_ProtocolCdtCuratorAssetResidualInSharePrice() public {
            registry.setDeclaredRate(address(vault), 1e17); // p = 10%
            registry.setAprAllowance(address(vault), 20e18, 0);
            _activateCuratorFee(3e17); // c = 30%
            _deposit(ALICE, 1000e18);
            uint256 baseline = vault.lastSettledAssets(); // 1000
            uint256 aliceShares = vault.balanceOf(ALICE);
            _accrueVenueYield(venueA, 200e18); // gain G = 200
            assertEq(vault.totalAssets(), baseline + 200e18);

            uint256 protocolPay = (200e18 * 1e17) / 1e18; // 20
            uint256 curatorPay = (200e18 * 3e17) / 1e18; // 60 (<= G - protocolPay = 180)

            uint256 rdBefore = cdt.balanceOf(REVDIST);
            vm.prank(RANDO);
            uint256 paid = vault.settleProtocolPayment();

            // Protocol leg: G*p in CDT via master's recordPayment path (fee 0).
            assertEq(paid, protocolPay, "protocol paid G*p in CDT");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, protocolPay, "revdist funded in CDT");
            assertEq(registry.totalRecorded(address(vault)), protocolPay, "only protocol recorded/ranked");

            // Curator leg: G*c in the deposit asset, first-loss buffered,
            // un-converted, and un-ranked.
            assertEq(vault.feeBufferLedger(), curatorPay, "curator buffered G*c in USDC");
            assertEq(usdc.balanceOf(CURATOR), 0, "unvested curator fee is not transferred");
            assertEq(usdc.balanceOf(REVDIST), 0, "curator leg never touched revdist");

            // User leg = residual: TA fell by exactly protocol + curator.
            uint256 residualTA = baseline + 200e18 - protocolPay - curatorPay;
            assertEq(vault.totalAssets(), residualTA, "residual backs share price");
            assertApproxEqAbs(vault.convertToAssets(aliceShares), residualTA, 1, "sole depositor's claim == residual");
            assertLe(protocolPay + curatorPay, 200e18, "protocol + curator never exceed G");
        }

        function test_Split_CuratorPayCappedAtGainMinusProtocol() public {
            registry.setDeclaredRate(address(vault), 6e17); // p = 60%
            registry.setAprAllowance(address(vault), 60e18, 0);
            _activateCuratorFee(8e17); // c = 80% → uncapped 140% of G
            _deposit(ALICE, 1000e18);
            _accrueVenueYield(venueA, 100e18); // G = 100

            uint256 protocolPay = 60e18;
            uint256 curatorCapped = 100e18 - protocolPay; // 40, NOT 80

            vm.prank(RANDO);
            uint256 paid = vault.settleProtocolPayment();

            assertEq(paid, protocolPay, "protocol paid first");
            assertEq(vault.feeBufferLedger(), curatorCapped, "curator buffer capped at G - protocolPay");
            assertEq(vault.totalAssets(), 1000e18, "whole gain distributed: residual is zero");
        }

        /// @notice Partial liquidity: PROTOCOL FIRST. Route supply to venueA only
        ///         and cap it low so a deposit leaves idle; accrue yield into
        ///         venueA then BRICK it so the settle pull can reach only the idle.
        function test_Split_PartialLiquidityProtocolPaidFirst() public {
            address[] memory q = new address[](1);
            q[0] = address(venueA);
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 50e18); // immediate lower
            vm.prank(ALLOCATOR);
            vault.setSupplyQueue(q);

            registry.setDeclaredRate(address(vault), 1e17); // p = 10%
            registry.setAprAllowance(address(vault), 10e18, 0);
            _activateCuratorFee(8e17); // c = 80%
            _deposit(ALICE, 100e18); // 50 → venueA, 50 stays idle
            assertEq(vault.idleLedger(), 50e18, "overflow stayed idle (single-venue queue)");
            _accrueVenueYield(venueA, 100e18); // venueA 150, gain = 100, idle still 50
            assertEq(vault.totalAssets(), 200e18);
            assertEq(vault.lastSettledAssets(), 100e18);

            venueA.setBricked(true); // the pull can extract nothing more

            // need = 10 + 80 = 90; avail = min(90, idle 50) = 50.
            // protocol FIRST: actual = min(10, 50) = 10; curatorActual = 50 - 10 = 40.
            uint256 rdBefore = cdt.balanceOf(REVDIST);
            vm.prank(RANDO);
            uint256 paid = vault.settleProtocolPayment();

            assertEq(paid, 10e18, "protocol paid FIRST in full (CDT)");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, 10e18, "protocol CDT full");
            assertEq(vault.feeBufferLedger(), 40e18, "curator buffers only the remainder (50 - 10)");
            assertEq(vault.owedCurator(), 40e18, "unfunded curator half is carried, not forgiven");
            assertEq(vault.idleLedger(), 0, "idle fully consumed");
            assertEq(vault.totalAssets(), 110e18, "user NAV keeps only total gain - protocol - curator");

            venueA.setBricked(false);
            assertEq(vault.settleProtocolPayment(), 0, "curator-only retry reports no protocol payment");
            assertEq(vault.owedCurator(), 0, "junior arrears clear when liquidity returns");
            assertEq(vault.feeBufferLedger(), 80e18, "full intended curator fee is buffered exactly once");
            assertEq(vault.totalAssets(), 110e18, "paying a reserved liability does not move user NAV");
            assertEq(vault.settleProtocolPayment(), 0, "quiescent retry is a no-op");
            assertEq(vault.feeBufferLedger(), 80e18, "retry cannot double-recognize the curator fee");
        }

        function test_OwedCurator_RemainsJuniorUntilProtocolIsPaidInTotality() public {
            _activateCuratorFee(5e17);
            _shortedSettleSetup(5e17, 100e18, 50e18, 100e18);

            // First window has exactly enough idle for protocol. Its curator leg
            // becomes junior arrears rather than competing for that liquidity.
            assertEq(vault.settleProtocolPayment(), 50e18);
            assertEq(vault.owedProtocol(), 0);
            assertEq(vault.owedCurator(), 50e18);
            assertEq(vault.feeBufferLedger(), 0);

            // A second gain creates 50 protocol + 50 curator. Only 25 is liquid:
            // every unit goes to protocol and both curator windows remain unpaid.
            _accrueVenueYield(venueA, 100e18);
            registry.setAprAllowance(address(vault), 50e18, 0);
            _deposit(BOB, 25e18);
            assertEq(vault.settleProtocolPayment(), 25e18);
            assertEq(vault.owedProtocol(), 25e18, "protocol remainder stays senior");
            assertEq(vault.owedCurator(), 100e18, "curator receives nothing while any protocol amount remains");
            assertEq(vault.feeBufferLedger(), 0, "no curator fee buffered ahead of protocol totality");

            // Even the transaction that clears protocol cannot pay the curator
            // unless value remains after the protocol balance reaches zero.
            _deposit(BOB, 25e18);
            assertEq(vault.settleProtocolPayment(), 25e18);
            assertEq(vault.owedProtocol(), 0);
            assertEq(vault.owedCurator(), 100e18);
            assertEq(vault.feeBufferLedger(), 0);

            venueA.setBricked(false);
            assertEq(vault.settleProtocolPayment(), 0);
            assertEq(vault.owedCurator(), 0);
            assertEq(vault.feeBufferLedger(), 100e18, "both curator windows are recovered once");
        }

        function testFuzz_OwedCurator_RestoreConservesSplitExactlyOnce(
            uint256 p,
            uint256 c,
            uint256 gain,
            uint256 capSeed
        ) public {
            p = bound(p, 0, 1e18);
            c = bound(c, 0, 1e18);
            gain = bound(gain, 1e18, 100_000e18);
            uint256 principal = 100_000e18;
            uint256 cap = bound(capSeed, 1e18, principal - 1e18);

            _activateCuratorFee(c);
            _shortedSettleSetup(p, principal, cap, gain);
            uint256 protocolPay = (gain * p) / 1e18;
            uint256 curatorPay = (gain * c) / 1e18;
            if (curatorPay > gain - protocolPay) curatorPay = gain - protocolPay;
            uint256 rdBefore = cdt.balanceOf(REVDIST);

            vault.settleProtocolPayment();
            venueA.setBricked(false);
            vault.settleProtocolPayment();

            assertEq(vault.owedProtocol(), 0, "restored liquidity clears protocol arrears");
            assertEq(vault.owedCurator(), 0, "restored liquidity clears curator arrears");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, protocolPay, "protocol split is exact");
            assertEq(vault.feeBufferLedger(), curatorPay, "curator split is exact");
            assertEq(vault.totalAssets(), principal + gain - protocolPay - curatorPay, "user remainder is exact");

            vault.settleProtocolPayment();
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, protocolPay, "protocol is not recognized twice");
            assertEq(vault.feeBufferLedger(), curatorPay, "curator is not recognized twice");
        }

        function test_FundedCuratorClaimRemainsPullableAfterProtocolArrearsAppear() public {
            _activateCuratorFee(1e17);
            _deposit(ALICE, 1000e18);
            _accrueVenueYield(venueA, 100e18);
            vault.settleProtocolPayment();
            assertEq(vault.feeBufferLedger(), 10e18);

            venueA.setBricked(true);
            registry.setAprAllowance(address(vault), 100e18, 0);
            _accrueVenueYield(venueA, 100e18);
            vault.settleProtocolPayment();
            assertEq(vault.owedProtocol(), 100e18);

            vm.prank(CURATOR);
            assertEq(
                vault.withdrawBufferedFees(type(uint256).max), 10e18, "later arrears cannot claw back a funded fee"
            );
            assertEq(vault.feeBufferLedger(), 0, "funded claim clears exactly once despite later protocol arrears");

            venueA.setBricked(false);
            assertEq(vault.settleProtocolPayment(), 100e18);
            assertEq(vault.owedProtocol(), 0);
            vm.prank(CURATOR);
            assertEq(vault.withdrawBufferedFees(type(uint256).max), 0, "funded fee cannot be claimed twice");
        }

        function test_UnfundedFeeLoss_CancelsNewestBeneficiaryFirstAndNeverResurrects() public {
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 500e18);
            _activateCuratorFee(1e18);
            _deposit(ALICE, 1000e18); // 500 principal in each venue

            venueA.setBricked(true);
            venueB.setBricked(true);
            _accrueVenueYield(venueB, 100e18);
            vault.settleProtocolPayment();
            assertEq(vault.owedCurator(), 100e18, "old curator fee recognized unfunded");

            vm.prank(CURATOR);
            vault.setCurator(RANDO);
            vm.prank(RANDO);
            vault.acceptCurator();
            _accrueVenueYield(venueB, 100e18);
            vault.settleProtocolPayment();
            assertEq(vault.owedCurator(), 200e18, "successor fee forms a second beneficiary lot");
            assertEq(vault.totalAssets(), 1000e18, "fees leave the user principal as NAV");

            // A loses 50 of its 500 principal. Reallocate its surviving 450 into B
            // to make the loss durable without withdrawing any user principal.
            venueA.takeLoss(50e18);
            assertEq(vault.owedCurator(), 200e18, "mark drawdown alone does not cancel a recognized fee");
            assertEq(vault.pendingCuratorLoss(), 0, "mark drawdown is not yet a durable principal loss");
            venueA.setBricked(false);
            venueB.setBricked(false);
            CuratorVault.Reallocation[] memory moves = new CuratorVault.Reallocation[](2);
            moves[0] = CuratorVault.Reallocation({venue: address(venueA), targetAssets: 0});
            moves[1] = CuratorVault.Reallocation({venue: address(venueB), targetAssets: 1150e18});
            vm.prank(ALLOCATOR);
            vault.reallocate(moves);
            assertEq(vault.pendingCuratorLoss(), 50e18, "principal loss is durable before fee processing");

            assertTrue(vault.retryCuratorLoss(), "two fee versions fit in one bounded loss step");
            assertEq(vault.owedCurator(), 150e18, "loss cancels exactly one newest-fee slice");
            assertEq(vault.totalAssets(), 1000e18, "fee haircut preserves all user principal");
            assertTrue(vault.retryCuratorLoss(), "same deficit is already crystallized");
            assertEq(vault.owedCurator(), 150e18, "retry cannot cancel the same loss twice");

            vault.settleProtocolPayment();
            assertEq(vault.owedCurator(), 0, "surviving historical claims fund when liquidity returns");
            assertEq(vault.feeBufferLedger(), 150e18);
            vault.settleProtocolPayment();
            assertEq(vault.feeBufferLedger(), 150e18, "recovery cannot resurrect the cancelled fee");

            skip(90 days);
            vm.prank(CURATOR);
            assertEq(vault.withdrawBufferedFees(type(uint256).max), 100e18, "old lot remains whole");
            vm.prank(RANDO);
            assertEq(vault.withdrawBufferedFees(type(uint256).max), 50e18, "newest lot bears the full loss first");
        }

        function test_UnfundedFeeLoss_MultiStepBlocksPrincipalMovementUntilComplete() public {
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 500e18);
            _activateCuratorFee(1e18);
            uint256 aliceShares = _deposit(ALICE, 1000e18);
            venueA.setBricked(true);
            venueB.setBricked(true);

            address active = CURATOR;
            for (uint256 i; i < 9; ++i) {
                if (i != 0) {
                    address next = address(uint160(0x9000 + i));
                    vm.prank(active);
                    vault.setCurator(next);
                    vm.prank(next);
                    vault.acceptCurator();
                    active = next;
                }
                _accrueVenueYield(venueB, 10e18);
                vault.settleProtocolPayment();
            }
            assertTrue(active != CURATOR);
            assertEq(vault.owedCurator(), 90e18, "nine beneficiary versions remain independently owed");

            venueA.takeLoss(90e18);
            venueA.setBricked(false);
            venueB.setBricked(false);
            CuratorVault.Reallocation[] memory moves = new CuratorVault.Reallocation[](2);
            moves[0] = CuratorVault.Reallocation({venue: address(venueA), targetAssets: 0});
            moves[1] = CuratorVault.Reallocation({venue: address(venueB), targetAssets: 1000e18});
            vm.prank(ALLOCATOR);
            vault.reallocate(moves);

            assertFalse(vault.retryCuratorLoss(), "first bounded step consumes only four newest lots");
            assertEq(vault.owedCurator(), 50e18);
            uint256 aliceBefore = usdc.balanceOf(ALICE);
            vm.prank(ALICE);
            vm.expectRevert(CuratorVault.PendingCuratorLoss.selector);
            protocolAllocator.unwind(address(vault), aliceShares / 10);
            assertEq(usdc.balanceOf(ALICE), aliceBefore, "blocked path cannot move user principal");
            assertEq(vault.balanceOf(ALICE), aliceShares, "blocked path cannot burn user shares");
            assertEq(vault.owedCurator(), 50e18, "reverted user path cannot partially commit loss work");

            assertFalse(vault.retryCuratorLoss(), "second explicit step consumes four more lots");
            assertEq(vault.owedCurator(), 10e18);
            assertTrue(vault.retryCuratorLoss(), "third explicit step completes the waterfall");
            assertEq(vault.owedCurator(), 0);
            assertEq(vault.totalAssets(), 1000e18, "all principal survives after bounded processing");
        }

        function test_UnfundedFeeLoss_NewLossDuringPaginationReportsPostCapZeroDelta() public {
            MockVenue venueC = new MockVenue(IERC20(address(usdc)));
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 480e18);
            vm.prank(CURATOR);
            vault.submitCap(address(venueC), 20e18);
            skip(TL);
            vault.acceptCap(address(venueC));

            address[] memory supply = new address[](3);
            supply[0] = address(venueA);
            supply[1] = address(venueC);
            supply[2] = address(venueB);
            _setSupplyQueue(supply);
            _activateCuratorFee(1e18);
            _deposit(ALICE, 1000e18);
            assertEq(venueA.totalAssets(), 480e18);
            assertEq(venueC.totalAssets(), 20e18);
            assertEq(venueB.totalAssets(), 500e18);

            venueA.setBricked(true);
            venueB.setBricked(true);
            venueC.setBricked(true);
            address active = CURATOR;
            for (uint256 i; i < 13; ++i) {
                if (i != 0) {
                    address next = address(uint160(0xA000 + i));
                    vm.prank(active);
                    vault.setCurator(next);
                    vm.prank(next);
                    vault.acceptCurator();
                    active = next;
                }
                _accrueVenueYield(venueB, 10e18);
                vault.settleProtocolPayment();
            }
            assertEq(vault.owedCurator(), 130e18, "thirteen newest-first lots are open");

            // A deliberately small test-only AUM basis makes the first 100
            // loss saturate the points ratio. The later positive loss must
            // still report once with a zero ratio delta after that cap.
            registry.setTrackedAum(address(vault), 100e18);
            venueA.takeLoss(100e18);
            venueA.setBricked(false);
            venueB.setBricked(false);
            CuratorVault.Reallocation[] memory moves = new CuratorVault.Reallocation[](2);
            moves[0] = CuratorVault.Reallocation({venue: address(venueA), targetAssets: 0});
            moves[1] = CuratorVault.Reallocation({venue: address(venueB), targetAssets: 1010e18});
            vm.prank(ALLOCATOR);
            vault.reallocate(moves);
            assertEq(vault.pendingCuratorLoss(), 100e18, "first loss is queued");

            MockLossPoints lossPoints = new MockLossPoints();
            registry.setPointsSystem(address(lossPoints));
            assertFalse(vault.retryCuratorLoss(), "first page cancels four newest lots");
            assertEq(vault.owedCurator(), 90e18);
            assertEq(lossPoints.reports(), 1, "first loss ratio reported once");
            assertEq(lossPoints.totalRatioWad(), 1e18, "first ratio saturates at one hundred percent");

            // C becomes a worthless 20-principal position while the first
            // cancellation still has 60 pending. The next settlement consumes
            // only four more lots, remains incomplete, and then its liquidity
            // walk retires C while the original batch is still open.
            venueC.setBricked(false);
            venueC.takeLoss(20e18);
            venueB.setBricked(true);
            uint256[] memory order = new uint256[](3);
            order[0] = 2;
            order[1] = 0;
            order[2] = 1;
            vm.prank(ALLOCATOR);
            vault.updateWithdrawQueue(order);

            vault.settleProtocolPayment();
            assertEq(vault.pendingCuratorLoss(), 120e18, "new loss overlaps the still-paginated first batch");
            assertEq(vault.owedCurator(), 50e18, "settlement consumed only the second four-lot page");
            assertEq(vault.feeBufferLedger(), 0, "illiquidity cannot fund surviving claims");

            assertTrue(vault.retryCuratorLoss(), "remaining old and new loss reservations fit one page");
            assertEq(vault.pendingCuratorLoss(), 0, "both loss deltas finish without being conflated");
            assertEq(vault.owedCurator(), 10e18, "total 120 loss cancels 120 of the original 130 fees");
            assertEq(lossPoints.reports(), 2, "post-cap positive loss still reports once");
            assertEq(lossPoints.totalRatioWad(), 1e18, "post-cap report carries a zero ratio delta");

            assertTrue(vault.retryCuratorLoss(), "completed batch is an idempotent no-op");
            assertEq(vault.owedCurator(), 10e18, "retry cannot cancel the finished loss again");
            assertEq(lossPoints.reports(), 2, "retry cannot double-report points");
        }

        function test_LossPoints_DustLossReportsOnceWithRoundedZeroRatio() public {
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), 2e18);
            _deposit(ALICE, 2e18);

            venueA.takeLoss(1);
            CuratorVault.Reallocation[] memory moves = new CuratorVault.Reallocation[](2);
            moves[0] = CuratorVault.Reallocation({venue: address(venueA), targetAssets: 0});
            moves[1] = CuratorVault.Reallocation({venue: address(venueB), targetAssets: 2e18 - 1});
            vm.prank(ALLOCATOR);
            vault.reallocate(moves);
            assertEq(vault.pendingCuratorLoss(), 1, "one-atom loss is realized");

            MockLossPoints lossPoints = new MockLossPoints();
            registry.setPointsSystem(address(lossPoints));
            assertTrue(vault.retryCuratorLoss());
            assertEq(lossPoints.reports(), 1, "positive dust loss emits the forfeiture signal");
            assertEq(lossPoints.totalRatioWad(), 0, "dust ratio rounds to zero");

            assertTrue(vault.retryCuratorLoss());
            assertEq(lossPoints.reports(), 1, "completed dust loss cannot report twice");
        }

        function test_Split_NoChargeOnLossPeriodsRatchetUnchanged() public {
            registry.setDeclaredRate(address(vault), 2e17); // 20%
            registry.setAprAllowance(address(vault), 20e18, 0);
            _activateCuratorFee(3e17); // 30%
            _deposit(ALICE, 1000e18);
            _accrueVenueYield(venueA, 100e18);
            vm.prank(RANDO);
            vault.settleProtocolPayment(); // snapshot advances

            // Loss below the snapshot.
            venueA.takeLoss(200e18);
            uint256 curBefore = usdc.balanceOf(CURATOR);
            uint256 rdBefore = cdt.balanceOf(REVDIST);
            uint256 snapBefore = vault.lastSettledAssets();

            vm.prank(RANDO);
            uint256 paid = vault.settleProtocolPayment();

            assertEq(paid, 0, "no protocol charge on loss");
            assertEq(usdc.balanceOf(CURATOR), curBefore, "no curator charge on loss");
            assertEq(cdt.balanceOf(REVDIST), rdBefore, "revdist untouched on loss");
            assertEq(vault.lastSettledAssets(), snapBefore, "ratchet unchanged on loss (zeroFloorSub)");
        }

        function test_Split_CuratorZeroLegIsZeroDoesNotBrick() public {
            registry.setDeclaredRate(address(vault), 1e17); // 10%
            registry.setAprAllowance(address(vault), 10e18, 0);
            _activateCuratorFee(5e17); // 50% active
            vm.prank(CURATOR);
            vault.setCurator(address(0)); // clear the curator AFTER declaring the fee

            _deposit(ALICE, 1000e18);
            _accrueVenueYield(venueA, 100e18); // gain 100
            uint256 rdBefore = cdt.balanceOf(REVDIST);

            vm.prank(RANDO);
            uint256 paid = vault.settleProtocolPayment(); // must NOT brick

            assertEq(paid, 10e18, "protocol still paid with curator unset");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, 10e18, "revdist funded");
            // Curator leg = 0: only protocol's 10 left; residual 90 backs share price.
            assertEq(vault.totalAssets(), 1090e18, "curator leg 0; only protocol deducted");
        }

        /// @notice Fuzz the split over p, c ∈ [0, WAD]: protocol == floor(G*p) in
        ///         CDT, curator == capped floor(G*c) in the deposit asset, the sum
        ///         never exceeds G, and the residual is exact.
        function testFuzz_Split_NeverExceedsGain(uint256 p, uint256 c, uint256 gain) public {
            p = bound(p, 0, 1e18);
            c = bound(c, 0, 1e18);
            gain = bound(gain, 1e18, 500_000e18);

            registry.setDeclaredRate(address(vault), p);
            uint256 protocolPay = (gain * p) / 1e18;
            registry.setAprAllowance(address(vault), protocolPay, 0);
            _activateCuratorFee(c);
            _deposit(ALICE, 1_000_000e18);
            uint256 baseline = vault.lastSettledAssets();
            _accrueVenueYield(venueA, gain);

            uint256 rdBefore = cdt.balanceOf(REVDIST);
            vm.prank(RANDO);
            uint256 paid = vault.settleProtocolPayment();

            uint256 curatorPay = (gain * c) / 1e18;
            if (curatorPay > gain - protocolPay) curatorPay = gain - protocolPay;

            assertEq(paid, protocolPay, "protocol == floor(G*p) in CDT");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, protocolPay, "revdist CDT delta");
            assertEq(vault.feeBufferLedger(), curatorPay, "curator buffer == capped floor(G*c)");
            assertLe(protocolPay + curatorPay, gain, "sum never exceeds G");
            assertEq(vault.totalAssets(), baseline + gain - protocolPay - curatorPay, "residual exact in share price");
        }

        // -----------------------------------------------------------------
        // R11 — owed-protocol ledger (owner ruling 2026-09-06, carry-spine
        // risk review). Pre-fix `lastSettledAssets = totalAssets()` advanced
        // UNCONDITIONALLY, so a protocol leg that instant liquidity could only
        // partly fund was silently forgiven: the gain was marked recognized and
        // the remainder was never chargeable again. Under engineered illiquidity
        // (a curator-depositor draining the venue ahead of the permissionless
        // crank) that is a dodge of the protocol leg, and it understates the
        // per-vault realized rate the carry-spine offset design reads back.
        // -----------------------------------------------------------------

        /// @dev Cap venueA low so a deposit leaves idle, book the gain INSIDE
        ///      venueA, then brick venueA so the settle pull can reach only the
        ///      idle slice. `protocolPay` then strictly exceeds what is gatherable.
        function _shortedSettleSetup(uint256 rateWad, uint256 principal, uint256 cap, uint256 gain) internal {
            address[] memory q = new address[](1);
            q[0] = address(venueA);
            vm.prank(CURATOR);
            vault.submitCap(address(venueA), cap); // immediate lower
            vm.prank(ALLOCATOR);
            vault.setSupplyQueue(q);

            registry.setDeclaredRate(address(vault), rateWad);
            registry.setAprAllowance(address(vault), (gain * rateWad) / 1e18, 0);
            _deposit(ALICE, principal); // `cap` → venueA, the rest stays idle
            _accrueVenueYield(venueA, gain); // gain lands in venueA, not in idle
            venueA.setBricked(true); // the pull can extract nothing more
        }

        /// @notice R11 INSTANCE REGRESSION. 100% declared rate over a 100 gain with
        ///         only 50 gatherable: the protocol leg is shorted by 50. Once
        ///         liquidity returns there is NO new gain, so pre-fix the 50 is
        ///         gone forever. Post-fix it is carried in the arrears ledger and
        ///         collected first on the next settle. Asserted as a cumulative
        ///         BALANCE DELTA on the RevenueDistributor — the value-moving path.
        function test_R11_partialLiquidity_shortfallNotForgiven() public {
            _shortedSettleSetup(1e18, 100e18, 50e18, 100e18);
            assertEq(vault.idleLedger(), 50e18, "only the idle slice is gatherable");
            assertEq(vault.totalAssets(), 200e18, "gain of 100 on a principal of 100");

            uint256 rdBefore = cdt.balanceOf(REVDIST);
            vm.prank(RANDO);
            uint256 paid1 = vault.settleProtocolPayment();
            assertEq(paid1, 50e18, "protocol leg SHORTED by illiquidity (intended 100)");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, 50e18, "only half delivered so far");

            // Liquidity returns. No NEW gain exists, so the ONLY thing that can
            // fund the remainder is a carried-forward obligation.
            venueA.setBricked(false);
            vm.prank(RANDO);
            uint256 paid2 = vault.settleProtocolPayment();

            assertEq(paid2, 50e18, "arrears collected FIRST on the next settle");
            assertEq(
                cdt.balanceOf(REVDIST) - rdBefore,
                100e18,
                "cumulative protocol CDT == full intended leg (no leg forgiven)"
            );
        }

        /// @notice R11 LIABILITY REGRESSION. Once a partial settle recognizes
        ///         arrears, those assets are no longer shareholder backing. The
        ///         incumbent may exit only with the residual; the reserved old
        ///         position pays the arrears, while a later depositor routed to a
        ///         different venue keeps the same claim before and after payment.
        function test_R11_arrearsReservedFromIncumbentAndLaterDepositor() public {
            _shortedSettleSetup(1e18, 100e18, 50e18, 100e18);

            vm.prank(RANDO);
            assertEq(vault.settleProtocolPayment(), 50e18, "half paid from idle");
            assertEq(vault.owedProtocol(), 50e18, "unpaid half is senior arrears");
            assertEq(vault.totalAssets(), 100e18, "arrears excluded from share value");

            // Liquidity returns before the incumbent exits. The vault physically
            // owns 150, but ALICE can redeem only the 100 that remains after the
            // 50 protocol reserve. The same-tx withdrawal buffer refill may
            // move that reserve into idle, but it remains unavailable to ALICE.
            venueA.setBricked(false);
            (uint256 instant,,) = lens.liquidityBands(address(vault));
            assertEq(instant, 100e18, "lens excludes the liquid protocol reserve");
            uint256 aliceShares = vault.balanceOf(ALICE);
            uint256 aliceBefore = usdc.balanceOf(ALICE);
            vm.prank(ALICE);
            uint256 aliceAssets = vault.redeem(aliceShares, ALICE, ALICE);
            assertEq(aliceAssets, 100e18, "incumbent cannot extract protocol reserve");
            assertEq(usdc.balanceOf(ALICE) - aliceBefore, 100e18, "incumbent receives residual only");
            assertEq(venueA.totalAssets(), 0, "same-tx refill moves the old reserve out of venue A");
            assertEq(vault.idleLedger(), 50e18, "the old protocol reserve remains physically isolated in idle");
            assertEq(vault.totalAssets(), 0, "no shareholder backing remains");
            assertEq(vault.owedProtocol(), 50e18, "exit cannot transfer arrears");
            assertEq(registry.trackedAum(address(vault)), 0, "incumbent principal debited from tracked AUM");

            // Route BOB wholly to venue B. The withdraw queue remains A then B,
            // allowing the arrears settle to prove it consumes the reserved old
            // position first and leaves BOB's new position untouched.
            address[] memory q = new address[](1);
            q[0] = address(venueB);
            _setSupplyQueue(q);
            uint256 bobShares = _deposit(BOB, 100e18);
            assertEq(venueB.totalAssets(), 100e18, "later deposit isolated in venue B");
            assertEq(vault.convertToAssets(bobShares), 100e18, "later depositor starts whole");
            assertEq(registry.trackedAum(address(vault)), 100e18, "later principal is tracked exactly once");
            assertEq(lens.pendingProtocolPayment(address(vault)), 50e18, "lens reports old arrears only");

            uint256 rdBefore = cdt.balanceOf(REVDIST);
            vm.prank(RANDO);
            assertEq(vault.settleProtocolPayment(), 50e18, "reserved old assets clear arrears");

            assertEq(vault.owedProtocol(), 0, "arrears cleared");
            assertEq(venueA.totalAssets(), 0, "settlement consumed old reserved position");
            assertEq(venueB.totalAssets(), 100e18, "later deposit was not charged");
            assertEq(vault.convertToAssets(bobShares), 100e18, "later depositor remains whole");
            assertEq(vault.totalAssets(), 100e18, "share value unchanged by liability payment");
            assertEq(vault.lastSettledAssets(), 100e18, "arrears payment leaves gain baseline unchanged");
            assertEq(registry.trackedAum(address(vault)), 100e18, "settlement does not move tracked AUM");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, 50e18, "reserved assets reach revenue distributor");
            assertEq(lens.pendingProtocolPayment(address(vault)), 0, "lens clears with arrears");
        }

        /// @notice If a later venue loss leaves physical assets below recognized
        ///         arrears, accepting new principal would make that depositor fill
        ///         the old deficit. ERC-4626 admission therefore fails closed until
        ///         the senior liability is fully reserved again.
        function test_R11_underreservedArrearsRejectNewPrincipal() public {
            _shortedSettleSetup(1e18, 100e18, 50e18, 100e18);
            vm.prank(RANDO);
            vault.settleProtocolPayment();
            assertEq(vault.owedProtocol(), 50e18, "arrears established");

            // Gross assets fall from 150 to 40 while the senior liability remains
            // 50. The zero-floor net NAV is 0, but the 10 deficit must not be
            // silently recapitalized by BOB.
            venueA.takeLoss(110e18);
            assertEq(venueA.totalAssets(), 40e18, "physical reserve is deficient");
            assertEq(vault.totalAssets(), 0, "shareholder NAV floors at zero");
            assertEq(vault.maxDeposit(BOB), 0, "deposit admission closes on deficit");
            assertEq(vault.maxMint(BOB), 0, "mint admission closes on deficit");

            uint256 bobBefore = usdc.balanceOf(BOB);
            vm.startPrank(BOB);
            usdc.approve(address(protocolAllocator), 100e18);
            vm.expectRevert();
            protocolAllocator.allocate(address(vault), 100e18);
            vm.stopPrank();

            assertEq(usdc.balanceOf(BOB), bobBefore, "new principal remains with depositor");
            assertEq(vault.balanceOf(BOB), 0, "failed admission mints no vault shares");
            assertEq(protocolAllocator.shareOf(BOB, address(vault)), 0, "allocator records no shares");
            assertEq(vault.depositPrincipal(BOB), 0, "failed admission records no principal");
            assertEq(registry.trackedAum(address(vault)), 100e18, "failed admission leaves tracked AUM unchanged");
            assertEq(vault.owedProtocol(), 50e18, "old deficit remains with old pool");
        }

        /// @notice R11/CARRY RECALL REGRESSION. The cheap LE quote must reserve
        ///         protocol arrears before advertising liquidity, and the actual
        ///         recall must leave that same reserve intact.
        function test_R11_recallQuoteAndDeliveryReserveProtocolArrears() public {
            (CuratorVault cVault, MockVenue cVenue) = _newCdtVault();
            vm.prank(CURATOR);
            cVault.submitCap(address(cVenue), 50e18); // immediate lower

            cdt.mint(ALICE, 100e18);
            vm.startPrank(ALICE);
            cdt.approve(address(protocolAllocator), 100e18);
            protocolAllocator.allocate(address(cVault), 100e18);
            vm.stopPrank();

            registry.setDeclaredRate(address(cVault), 1e18);
            registry.setAprAllowance(address(cVault), 100e18, 0);
            cdt.mint(address(this), 100e18);
            cdt.approve(address(cVenue), 100e18);
            cVenue.accrueYield(100e18);
            cVenue.setBricked(true);

            assertEq(cVault.settleProtocolPayment(), 50e18, "idle half pays first");
            assertEq(cVault.owedProtocol(), 50e18, "other half becomes senior arrears");
            assertEq(cVault.retrievableCdt(ALICE), 0, "fully reserved liquidity is not advertised");

            cVenue.setBricked(false);
            assertEq(cVault.retrievableCdt(ALICE), 100e18, "quote exposes only liquidity above the reserve");

            MockCanonicalCdpEngineSource cdpSource =
                new MockCanonicalCdpEngineSource(ENGINE, address(protocolAllocator));
            vm.startPrank(OWNER);
            protocolAllocator.setCdp(address(cdpSource));
            cVault.setCdpContract(address(cdpSource));
            vm.stopPrank();
            uint256 engineBefore = cdt.balanceOf(ENGINE);
            vm.prank(ENGINE);
            uint256 sent = cVault.repayUserDebt(ALICE, 100e18);

            assertEq(sent, 100e18, "positive residual quote is delivered");
            assertEq(cdt.balanceOf(ENGINE) - engineBefore, 100e18, "LE receives the quoted residual");
            assertEq(cVault.owedProtocol(), 50e18, "recall cannot consume protocol arrears");
            assertEq(cVenue.totalAssets(), 50e18, "physical protocol reserve remains in the venue");
            assertEq(cVault.retrievableCdt(ALICE), 0, "exhausted shareholder claim is no longer advertised");
        }

        /// @notice R11: the arrears ledger itself accrues and clears, and the
        ///         curator leg never jumps the queue ahead of it.
        function test_R11_owedProtocolLedgerAccruesThenClears() public {
            _activateCuratorFee(5e17); // c = 50%, must stay behind the arrears
            _shortedSettleSetup(5e17, 100e18, 50e18, 100e18); // p = 50%

            // need = 50 (protocol) + 50 (curator) = 100; gatherable = idle 50.
            // Protocol first ⇒ protocol takes all 50, curator gets 0, owed = 0.
            vm.prank(RANDO);
            vault.settleProtocolPayment();
            assertEq(vault.owedProtocol(), 0, "protocol leg fully funded: nothing owed");

            // Now short the PROTOCOL leg itself: a fresh gain with zero idle.
            _accrueVenueYield(venueA, 100e18); // still bricked ⇒ nothing gatherable
            registry.setAprAllowance(address(vault), 50e18, 0);
            uint256 curBefore = usdc.balanceOf(CURATOR);
            uint256 rdBefore = cdt.balanceOf(REVDIST);
            vm.prank(RANDO);
            vault.settleProtocolPayment();
            assertEq(vault.owedProtocol(), 50e18, "whole protocol leg carried as arrears");
            assertEq(lens.pendingProtocolPayment(address(vault)), 50e18, "lens includes arrears on zero gain");
            assertEq(cdt.balanceOf(REVDIST), rdBefore, "nothing gatherable, nothing paid");
            assertEq(usdc.balanceOf(CURATOR), curBefore, "curator paid nothing ahead of arrears");

            registry.setAprAllowance(address(vault), 77e18, 123);
            uint256 checkpointsBefore = registry.checkpointCalls();
            venueA.setBricked(false);
            vm.prank(RANDO);
            vault.settleProtocolPayment();
            assertEq(vault.owedProtocol(), 0, "arrears cleared once liquidity returns");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, 50e18, "arrears delivered in CDT");
            assertEq(registry.checkpointCalls(), checkpointsBefore + 1, "allowance checkpointed first");
            assertEq(registry.accruedAprAllowance(address(vault)), 77e18, "arrears preserve allowance");
            assertEq(registry.aprAllowanceRemainder(address(vault)), 123, "arrears preserve remainder");
        }

        function test_R11_AprCarry_OldArrearsNewGainCuratorAndPartialLiquidity() public {
            // First window: 100 recognized, only 40 idle/gatherable => old arrears 60.
            _shortedSettleSetup(1e18, 100e18, 60e18, 100e18);
            assertEq(vault.settleProtocolPayment(), 40e18, "first window partially paid");
            assertEq(vault.owedProtocol(), 60e18, "pre-existing arrears established");

            _activateCuratorFee(5e17); // nonzero curator fee; protocol still ranks first

            // Venue is already over its 60 cap, so this principal stays idle and
            // is the only liquidity available while the venue remains bricked.
            _deposit(BOB, 50e18);
            assertEq(vault.idleLedger(), 50e18, "only partial obligation is liquid");
            _accrueVenueYield(venueA, 20e18);
            registry.setAprAllowance(address(vault), 100e18, 123);

            uint256 consumedBefore = registry.totalConsumed();
            uint256 rdBefore = cdt.balanceOf(REVDIST);
            uint256 curatorBefore = usdc.balanceOf(CURATOR);
            assertEq(lens.pendingProtocolPayment(address(vault)), 80e18, "lens = old arrears 60 + capped new window 20");

            assertEq(vault.settleProtocolPayment(), 50e18, "all available liquidity goes to protocol");

            assertEq(registry.totalConsumed() - consumedBefore, 20e18, "consume only new windowPay");
            assertEq(cdt.balanceOf(REVDIST) - rdBefore, 50e18, "old arrears paid first");
            assertEq(usdc.balanceOf(CURATOR), curatorBefore, "curator waits behind protocol");
            assertEq(vault.owedProtocol(), 30e18, "residual = old 60 - paid 50 + new window 20");
            assertEq(registry.accruedAprAllowance(address(vault)), 80e18, "unused allowance carries");
            assertEq(registry.aprAllowanceRemainder(address(vault)), 123, "remainder carries");
            assertEq(lens.pendingProtocolPayment(address(vault)), 30e18, "next preview is arrears only");

            uint256 consumedAfterPartial = registry.totalConsumed();
            venueA.setBricked(false);
            assertEq(vault.settleProtocolPayment(), 30e18, "next execution matches lens preview");
            assertEq(vault.owedProtocol(), 0, "arrears clear");
            assertEq(registry.totalConsumed(), consumedAfterPartial, "arrears consume no allowance");
            assertEq(registry.accruedAprAllowance(address(vault)), 80e18, "carry survives arrears settle");
            assertEq(registry.aprAllowanceRemainder(address(vault)), 123, "remainder survives arrears settle");
            assertEq(lens.pendingProtocolPayment(address(vault)), 0, "lens matches settled state");
        }

        /// @notice R11 CLASS DETECTOR. Over fuzzed (rate, gain, liquidity split)
        ///         no protocol leg is EVER forgiven: after liquidity is restored
        ///         and the crank is run to quiescence, the cumulative CDT
        ///         delivered to the RevenueDistributor equals the full intended
        ///         `floor(gain x rate)`, and the arrears ledger is empty. Any
        ///         window whose gatherable liquidity fell short of the intended
        ///         leg permanently loses the remainder pre-fix.
        function testFuzz_R11_protocolLegNeverForgiven(uint256 p, uint256 gain, uint256 capSeed) public {
            p = bound(p, 1e16, 1e18); // 1% .. 100%
            gain = bound(gain, 1e18, 100_000e18);
            uint256 principal = 100_000e18;
            uint256 cap = bound(capSeed, 1e18, principal - 1e18);

            _shortedSettleSetup(p, principal, cap, gain);
            uint256 intended = (gain * p) / 1e18;
            uint256 rdBefore = cdt.balanceOf(REVDIST);

            vm.prank(RANDO);
            vault.settleProtocolPayment(); // possibly short

            // Liquidity returns; crank to quiescence.
            venueA.setBricked(false);
            for (uint256 i = 0; i < 3; ++i) {
                vm.prank(RANDO);
                vault.settleProtocolPayment();
            }

            assertEq(vault.owedProtocol(), 0, "arrears must drain once liquidity is back");
            assertEq(
                cdt.balanceOf(REVDIST) - rdBefore, intended, "cumulative protocol CDT == intended leg: no leg forgiven"
            );
        }

        // ---------------- internal helpers ----------------

        /// @dev Raise the curator fee to `feeWad` through the 7-day gate (or set it
        ///      immediately when it is a decrease / no-op).
        function _activateCuratorFee(uint256 feeWad) internal {
            vm.prank(CURATOR);
            vault.declareCuratorFee(feeWad);
            skip(7 days);
            vault.applyCuratorFee();
        }

        function _accrueVenueYield(MockVenue venue, uint256 amount) internal {
            // Mint to this test, approve, and donate into the venue as yield.
            usdc.mint(address(this), amount);
            usdc.approve(address(venue), amount);
            venue.accrueYield(amount);
        }

        function _wireEngine() internal {
            registry.wireEngine(ENGINE);
        }

        function _creditBuffer(CuratorVault v, uint256 amount) internal {
            registry.wireEngine(ENGINE);
            cdt.mint(ENGINE, amount);
            vm.startPrank(ENGINE);
            cdt.approve(address(v), amount);
            v.serveRedemption(amount, amount, BOB);
            vm.stopPrank();
        }

        /// @dev Build a CDT-denominated CuratorVault (asset()==cdt) over a single
        ///      CDT venue, fully wired (curator/allocator/cap/supply queue).
        function _newCdtVault() internal returns (CuratorVault cVault, MockVenue cVenue) {
            cVault = new CuratorVault(
                CuratorVault.CoreParams({
                    owner: OWNER,
                    asset: address(cdt),
                    name: "cvCDT",
                    symbol: "cvCDT",
                    cdt: address(cdt),
                    registry: address(registry),
                    drawTracker: address(drawTracker),
                    revenueDistributor: REVDIST,
                    timelock: TL,
                    bufferTargetWad: 0
                }),
                address(new AllowAllDeploymentVaultProvenance()),
                deployCuratorIncentiveFacet()
            );
            cVenue = new MockVenue(IERC20(address(cdt)));

            vm.startPrank(OWNER);
            cVault.setCurator(CURATOR);
            cVault.setIsAllocator(ALLOCATOR, true);
            vm.stopPrank();
            vm.prank(CURATOR);
            cVault.acceptCurator();

            vm.prank(CURATOR);
            cVault.submitCap(address(cVenue), 1_000_000e18);
            vm.warp(block.timestamp + TL);
            cVault.acceptCap(address(cVenue));

            address[] memory q = new address[](1);
            q[0] = address(cVenue);
            vm.prank(ALLOCATOR);
            cVault.setSupplyQueue(q);
        }
    }
