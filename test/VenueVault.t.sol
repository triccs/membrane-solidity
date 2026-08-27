// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {VenueVault} from "../contracts/vaults/VenueVault.sol";
import {ICuratorRegistry} from "../contracts/interfaces/ICuratorRegistry.sol";
import {ITransmuterDrawTracker} from "../contracts/interfaces/ITransmuterDrawTracker.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";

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
///      `takeLoss` removes both. Used as the VenueVault's "market".
contract MockVenue is ERC20 {
    IERC20 public immutable underlying;
    uint256 public depositCap = type(uint256).max;
    uint256 public withdrawLimit = type(uint256).max; // cap on instant withdrawable
    bool public bricked; // reverting-venue (try/catch skip) test

    constructor(IERC20 u) ERC20("mv", "mv") {
        underlying = u;
    }

    function setCap(uint256 c) external {
        depositCap = c;
    }

    function setWithdrawLimit(uint256 l) external {
        withdrawLimit = l;
    }

    function setBricked(bool b) external {
        bricked = b;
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
        uint256 held = convertToAssets(balanceOf(owner));
        uint256 real = underlying.balanceOf(address(this));
        uint256 m = held < real ? held : real;
        return m < withdrawLimit ? m : withdrawLimit;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        if (bricked) revert("bricked");
        require(totalAssets() + assets <= depositCap, "cap");
        shares = convertToShares(assets);
        underlying.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner)
        external
        returns (uint256 shares)
    {
        if (bricked) revert("bricked");
        shares = totalSupply() == 0 ? assets : (assets * totalSupply() + totalAssets() - 1) / totalAssets();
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

/// @dev Best-effort curator-points recorder. Stands in for PointsSystem's
///      `awardCuratorFee` hook so tests can assert the vault's try-call fired
///      with the 1e18-normalized dollar value.
contract MockPoints {
    address public lastCurator;
    uint256 public lastValue;
    uint256 public calls;

    // awardAffiliateFee recorder (owner ruling 2026-08-20: curator affiliates
    // are paid + pointed for risk management).
    address public lastAffiliate;
    uint256 public lastAffiliateValue;
    PointsSystem.Class public lastAffiliateClass;
    uint256 public affiliateCalls;

    // Fee-sacrifice election (the payer reads this via a HARD view call at
    // the fee-transfer moment, so the getter must exist on every points mock
    // even in tests that never set a ratio).
    mapping(address => mapping(PointsSystem.Class => uint256)) public sacrificeRatioWad;

    function setSacrifice(address user, PointsSystem.Class class_, uint256 r) external {
        sacrificeRatioWad[user][class_] = r;
    }

    // S2 signature: the vault also passes its curator's skin ratio and the
    // epoch's realized gain ratio (compat placeholders until S3 measures
    // real skin — the vault passes (FLOOR, 0) with a TODO(S3)).
    uint256 public lastSkinRatioWad;
    uint256 public lastGainRatioWad;

    function awardCuratorFee(
        address curator,
        uint256 dollarValue,
        uint256 skinRatioWad,
        uint256 gainRatioWad
    ) external {
        lastCurator = curator;
        lastValue = dollarValue;
        lastSkinRatioWad = skinRatioWad;
        lastGainRatioWad = gainRatioWad;
        calls++;
    }

    function awardAffiliateFee(address affiliate, uint256 dollarValue, PointsSystem.Class class_)
        external
    {
        lastAffiliate = affiliate;
        lastAffiliateValue = dollarValue;
        lastAffiliateClass = class_;
        affiliateCalls++;
    }

    // S3 loss-bridge recorder: the vault calls this on a realized settle-loss.
    address public lastLossCurator;
    uint256 public lastLossRatioWad;
    uint256 public lossCalls;

    function reportCuratorLoss(address curator, uint256 lossRatioWad) external {
        lastLossCurator = curator;
        lastLossRatioWad = lossRatioWad;
        lossCalls++;
    }
}

/// @dev Records settled payments; declaredRate settable (the vault reads it
///      through its local ICuratorRegistryDeclaredRate seam). `settlePayment`
///      mirrors the REAL registry: it PULLS the CDT from the calling vault to
///      the RevenueDistributor via transferFrom (which only succeeds if the
///      vault approved us), then books the ranking total.
contract MockRegistry is ICuratorRegistry {
    mapping(address => uint256) public declared;
    mapping(address => uint256) public totalRecorded;
    uint256 public recordCalls;
    address public redemptionEngine; // G1: single source of truth for vault auth
    IERC20 internal cdt;
    address internal revdist;
    address internal _pointsSystem;

    /// @notice Wire the CDT token + RevenueDistributor the registry pulls into.
    function wire(address cdt_, address revdist_) external {
        cdt = IERC20(cdt_);
        revdist = revdist_;
    }

    function wireEngine(address e) external {
        redemptionEngine = e;
    }

    function setPointsSystem(address ps) external {
        _pointsSystem = ps;
    }

    function pointsSystem() external view override returns (address) {
        return _pointsSystem;
    }

    function setDeclaredRate(address vault, uint256 rateWad) external {
        declared[vault] = rateWad;
    }

    function declaredRate(address vault) external view returns (uint256) {
        return declared[vault];
    }

    function settlePayment(uint256 cdtAmount) external override {
        // Atomic pay+record: PULL exactly cdtAmount from the calling vault to
        // the RevenueDistributor (proves the vault approved us — reverts
        // otherwise), then record the ranking total.
        cdt.transferFrom(msg.sender, revdist, cdtAmount);
        totalRecorded[msg.sender] += cdtAmount;
        recordCalls++;
    }

    // --- S3 skin + loss-bridge surface (stateful, so tests can drive it) ---
    mapping(address => uint256) public bond;
    uint256 public lastSlashRatioWad;
    uint256 public slashOnLossCalls;

    function setBond(address vault, uint256 b) external {
        bond[vault] = b;
    }

    function bondOf(address vault) external view override returns (uint256) {
        return bond[vault];
    }

    /// @notice Mirrors the real registry: slash the bond pro-rata to the loss
    ///         ratio (capped at 1e18). Records the call for assertions.
    function slashOnLoss(address vault, uint256 lossRatioWad)
        external
        override
        returns (uint256 slashed)
    {
        require(msg.sender == vault, "not vault");
        uint256 ratio = lossRatioWad > 1e18 ? 1e18 : lossRatioWad;
        slashed = (bond[vault] * ratio) / 1e18;
        bond[vault] -= slashed;
        lastSlashRatioWad = lossRatioWad;
        slashOnLossCalls++;
    }

    // --- unused surface (revert if hit) ---
    function list(address) external pure override {revert("na");}
    function postBond(address, uint256) external pure override {revert("na");}
    function beginUnbond(address, uint256) external pure override {revert("na");}
    function completeUnbond(address) external pure override {revert("na");}
    function aumCap(address) external pure override returns (uint256) {return 0;}
    function declareRate(address, uint256) external pure override {revert("na");}
    function realizedRate(address) external pure override returns (uint256) {return 0;}
    function bucketOf(address) external pure override returns (uint256) {return 0;}
    function bucketMembers(uint256)
        external
        pure
        override
        returns (address[] memory, uint256[] memory)
    {
        return (new address[](0), new uint256[](0));
    }
    function slash(address, uint256) external pure override returns (uint256) {return 0;}
    function redemptionExposed(address) external pure override returns (bool) {return true;}
    function isListed(address) external pure override returns (bool) {return true;}
    function rampOf(address) external pure override returns (uint256) {return 0;}
}

/// @dev Stand-in redemption engine: the vault reads `servedAsset()` off its
///      caller to know what to deliver (G9).
contract MockEngine {
    address public immutable servedAsset;

    constructor(address u) {
        servedAsset = u;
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

    function drawnOf(address v) external view override returns (uint256) {return drawn[v];}
    function retiredOf(address v) external view override returns (uint256) {return retired[v];}
    function currentUtilizationFeeWad() external pure override returns (uint256) {return 0;}
}

// =====================================================================
// Test
// =====================================================================

contract VenueVaultTest is Test {
    MockToken internal cdt;
    MockToken internal usdc;
    MockRegistry internal registry;
    MockDrawTracker internal drawTracker;

    VenueVault internal vault; // USDC-deposit instance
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

    function setUp() public {
        vm.warp(30 days);
        cdt = new MockToken("CDT", "CDT");
        usdc = new MockToken("USDC", "USDC");
        registry = new MockRegistry();
        registry.wire(address(cdt), REVDIST);
        drawTracker = new MockDrawTracker(cdt, usdc);
        ENGINE = address(new MockEngine(address(usdc)));

        vault = new VenueVault(
            VenueVault.CoreParams({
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
            })
        );

        venueA = new MockVenue(IERC20(address(usdc)));
        venueB = new MockVenue(IERC20(address(usdc)));

        vm.startPrank(OWNER);
        vault.setCurator(CURATOR);
        vault.setGuardian(GUARDIAN);
        vault.setIsAllocator(ALLOCATOR, true);
        vm.stopPrank();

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
        usdc.approve(address(vault), amount);
        shares = vault.deposit(amount, user);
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
    // Reallocate net-zero
    // ================================================================

    function test_ReallocateNetZeroMovesBetweenVenues() public {
        _deposit(ALICE, 300e18); // all in venueA
        assertEq(venueA.totalAssets(), 300e18);
        assertEq(venueB.totalAssets(), 0);

        VenueVault.Reallocation[] memory r = new VenueVault.Reallocation[](2);
        r[0] = VenueVault.Reallocation({venue: address(venueA), targetAssets: 200e18}); // -100
        r[1] = VenueVault.Reallocation({venue: address(venueB), targetAssets: 100e18}); // +100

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
        VenueVault.Reallocation[] memory r = new VenueVault.Reallocation[](1);
        r[0] = VenueVault.Reallocation({venue: address(venueA), targetAssets: 100e18}); // -200

        vm.prank(ALLOCATOR);
        vm.expectRevert(
            abi.encodeWithSelector(VenueVault.ReallocationNotNetZero.selector, 200e18, 0)
        );
        vault.reallocate(r);
    }

    function test_ReallocateAuth() public {
        VenueVault.Reallocation[] memory r = new VenueVault.Reallocation[](0);
        vm.prank(RANDO);
        vm.expectRevert(VenueVault.NotAllocator.selector);
        vault.reallocate(r);
    }

    // ================================================================
    // settleProtocolPayment (HP-30/34/38c)
    // ================================================================

    function test_SettleHappyPathThenNoop() public {
        registry.setDeclaredRate(address(vault), 1e17); // 10%
        _deposit(ALICE, 1000e18); // baseline = 1000

        // Venue yields 100.
        _accrueVenueYield(venueA, 100e18);
        assertEq(vault.totalAssets(), 1100e18);
        assertEq(vault.pendingProtocolPayment(), 10e18, "10% of 100 gain");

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

    function test_SettleNoChargeOnLossThenRecovery() public {
        registry.setDeclaredRate(address(vault), 2e17); // 20%
        _deposit(ALICE, 1000e18);

        _accrueVenueYield(venueA, 100e18); // +100 → 1100
        vm.prank(RANDO);
        vault.settleProtocolPayment(); // pays 20 → snapshot 1080

        // Loss: venue drops 200 → totalAssets 880 (< snapshot 1080).
        venueA.takeLoss(200e18);
        assertEq(vault.pendingProtocolPayment(), 0, "no pending on loss");
        vm.prank(RANDO);
        uint256 onLoss = vault.settleProtocolPayment();
        assertEq(onLoss, 0, "no charge on loss");

        // Recovery back above the snapshot: yield +300 → 1180 (snapshot 1080).
        _accrueVenueYield(venueA, 300e18);
        // gain measured from snapshot floor = 1180 - 1080 = 100 → 20% = 20.
        assertEq(vault.pendingProtocolPayment(), 20e18, "charged from snapshot floor");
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
        assertEq(vault.pendingProtocolPayment(), 0);
    }

    function test_DepositDoesNotCountAsGain() public {
        registry.setDeclaredRate(address(vault), 5e17); // 50%
        _deposit(ALICE, 1000e18);
        // Pure principal inflow must not be billable.
        _deposit(BOB, 500e18);
        assertEq(vault.pendingProtocolPayment(), 0, "principal is not gain");
        vm.prank(RANDO);
        assertEq(vault.settleProtocolPayment(), 0);
    }

    /// @notice Non-CDT (USDC) vault: the deposit-asset payment is force-
    ///         converted to CDT via the public transmute path, and the HP-13
    ///         utilization fee reduces the CDT that is recorded (owner ruling
    ///         2026-07-21). recordPayment must receive the CDT amount, NOT the
    ///         raw USDC `actual`.
    function test_SettleNonCdtConvertsToCdtNetOfFee() public {
        registry.setDeclaredRate(address(vault), 1e17); // 10%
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
        assertEq(
            registry.totalRecorded(address(vault)), 9e18, "recorded the CDT amount, not the 10 USDC"
        );
        assertEq(usdc.balanceOf(REVDIST), 0, "no USDC handed to revdist");
        // The 10 USDC left idle (converted); totalAssets drops by the full 10.
        assertEq(vault.totalAssets(), 1090e18, "assets reduced by the gathered payment");
    }

    /// @notice CDT-denominated instance (`asset()==cdt`): the gathered payment
    ///         IS CDT — transfer + record directly with NO transmute conversion.
    function test_SettleCdtVaultRecordsDirectlyNoConversion() public {
        (VenueVault cVault, MockVenue cVenue) = _newCdtVault();
        registry.setDeclaredRate(address(cVault), 2e17); // 20%

        // Deposit 1000 CDT.
        cdt.mint(ALICE, 1000e18);
        vm.startPrank(ALICE);
        cdt.approve(address(cVault), 1000e18);
        cVault.deposit(1000e18, ALICE);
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
    // HP-2 curator-fee declaration (gate) + three-way settlement split
    // ================================================================

    function test_DeclareCuratorFee_Auth() public {
        vm.prank(RANDO);
        vm.expectRevert(VenueVault.NotCurator.selector);
        vault.declareCuratorFee(1e17);
    }

    function test_DeclareCuratorFee_RejectsAboveWad() public {
        vm.prank(CURATOR);
        vm.expectRevert(VenueVault.CuratorFeeTooHigh.selector);
        vault.declareCuratorFee(1e18 + 1);
    }

    /// @notice An INCREASE is gated 7 days (depositors exit first); a settle
    ///         before maturity pays the curator nothing, after maturity pays.
    function test_DeclareCuratorFee_IncreaseGated() public {
        registry.setDeclaredRate(address(vault), 0); // isolate the curator leg
        _deposit(ALICE, 1000e18);

        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17); // +10% — gated, not yet applied
        assertEq(vault.curatorFeeWad(), 0, "increase not applied yet");

        _accrueVenueYield(venueA, 100e18);
        vm.prank(RANDO);
        vault.settleProtocolPayment();
        assertEq(usdc.balanceOf(CURATOR), 0, "no curator pay before the gate matures");

        skip(7 days);
        vault.applyCuratorFee();
        assertEq(vault.curatorFeeWad(), 1e17, "increase applied after the gate");

        _accrueVenueYield(venueA, 100e18); // fresh gain
        vm.prank(RANDO);
        vault.settleProtocolPayment();
        assertEq(usdc.balanceOf(CURATOR), 0, "curator leg buffered, not paid at settle");
        assertEq(vault.feeBufferLedger(), 10e18, "curator leg 10 buffered (G)");
    }

    function test_DeclareCuratorFee_DecreaseInstant() public {
        // Establish 20% via the gated path.
        vm.prank(CURATOR);
        vault.declareCuratorFee(2e17);
        skip(7 days);
        vault.applyCuratorFee();
        assertEq(vault.curatorFeeWad(), 2e17);

        // A DECREASE applies immediately and clears any pending change.
        vm.prank(CURATOR);
        vault.declareCuratorFee(5e16);
        assertEq(vault.curatorFeeWad(), 5e16, "decrease applied immediately");
        (uint192 val, uint64 validAt) = vault.pendingCuratorFee();
        assertEq(val, 0);
        assertEq(validAt, 0);
    }

    function test_ApplyCuratorFee_Standalone() public {
        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17);
        vault.applyCuratorFee(); // not matured ⇒ no-op
        assertEq(vault.curatorFeeWad(), 0);
        skip(7 days);
        vault.applyCuratorFee();
        assertEq(vault.curatorFeeWad(), 1e17);
    }

    /// @notice Three-way split on a gain of 100: declaredRate 20% + curatorFee
    ///         10% ⇒ protocol 20 (converted to CDT, pulled+recorded), curator
    ///         10 in the RAW deposit asset, residual 70 stays backing shares.
    function test_SettleThreeWaySplit() public {
        registry.setDeclaredRate(address(vault), 2e17); // 20%
        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17); // 10%
        skip(7 days);
        vault.applyCuratorFee();

        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18); // gain 100
        uint256 rdBefore = cdt.balanceOf(REVDIST);

        vm.prank(RANDO);
        uint256 paid = vault.settleProtocolPayment();

        // Protocol leg: 20 USDC → 20 CDT (fee 0), pulled to revdist + recorded.
        assertEq(paid, 20e18, "protocol leg = 20% of gain");
        assertEq(cdt.balanceOf(REVDIST) - rdBefore, 20e18, "protocol pulled to revdist in CDT");
        assertEq(registry.totalRecorded(address(vault)), 20e18, "only the protocol leg recorded");
        // Curator leg: 10 in the RAW deposit asset (never transmuted, never ranked).
        assertEq(vault.feeBufferLedger(), 10e18, "curator leg 10 buffered in deposit asset (G)");
        assertEq(usdc.balanceOf(CURATOR), 0, "curator not paid at settle (buffered)");
        assertEq(cdt.balanceOf(CURATOR), 0, "curator leg is raw USDC, not CDT");
        // Residual 70 stays with depositors.
        assertEq(vault.totalAssets(), 1070e18, "residual 70 backs share price");
    }

    /// @notice The curator cut is capped so protocol + curator never exceed the
    ///         gain: declaredRate 80% + curatorFee 50% ⇒ curator gets 20, not 50.
    function test_SettleCuratorFeeCappedByProtocolCut() public {
        registry.setDeclaredRate(address(vault), 8e17); // 80%
        vm.prank(CURATOR);
        vault.declareCuratorFee(5e17); // 50%
        skip(7 days);
        vault.applyCuratorFee();

        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18);

        vm.prank(RANDO);
        uint256 paid = vault.settleProtocolPayment();
        assertEq(paid, 80e18, "protocol leg = 80");
        assertEq(vault.feeBufferLedger(), 20e18, "curator capped to gain - protocol = 20 (buffered)");
        assertEq(vault.totalAssets(), 1000e18, "no residual left for depositors");
    }

    /// @notice An unset curator (address 0) never bricks the permissionless
    ///         settle with a transfer-to-zero, even with a nonzero fee set.
    function test_SettleWithNoCurator_DoesNotRevert() public {
        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17); // establish a 10% fee...
        skip(7 days);
        vault.applyCuratorFee();
        vm.prank(OWNER);
        vault.setCurator(address(0)); // ...then remove the curator

        registry.setDeclaredRate(address(vault), 1e17); // 10%
        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18);

        vm.prank(RANDO);
        uint256 paid = vault.settleProtocolPayment(); // must NOT revert
        assertEq(paid, 10e18, "protocol leg still settles");
        assertEq(vault.curatorFeeWad(), 1e17, "fee still set but curator leg skipped");
    }

    /// @notice Protocol-first on partial liquidity: when instant liquidity is
    ///         short of the total owed, the protocol leg is funded in FULL and
    ///         the curator gets only the residual (HP-38c ranking teeth).
    function test_SettlePartialLiquidity_ProtocolFirst() public {
        registry.setDeclaredRate(address(vault), 2e17); // 20%
        vm.prank(CURATOR);
        vault.declareCuratorFee(2e17); // 20%
        skip(7 days);
        vault.applyCuratorFee();

        _deposit(ALICE, 1000e18); // all into venueA
        _accrueVenueYield(venueA, 100e18); // gain 100 ⇒ owed 20 + 20 = 40
        venueA.setWithdrawLimit(30e18); // instant liquidity 30 < 40 owed

        uint256 rdBefore = cdt.balanceOf(REVDIST);
        vm.prank(RANDO);
        uint256 paid = vault.settleProtocolPayment();

        assertEq(paid, 20e18, "protocol leg fully funded first");
        assertEq(cdt.balanceOf(REVDIST) - rdBefore, 20e18, "protocol 20 pulled to revdist");
        assertEq(registry.totalRecorded(address(vault)), 20e18, "protocol recorded in full");
        assertEq(vault.feeBufferLedger(), 10e18, "curator buffered only the residual liquidity");
    }

    /// @notice The curator-points try-call fires with the 1e18-normalized fee
    ///         value when the registry has a PointsSystem wired.
    function test_SettleAwardsCuratorPointsWhenWired() public {
        MockPoints pts = new MockPoints();
        registry.setPointsSystem(address(pts));
        registry.setDeclaredRate(address(vault), 0); // isolate the curator leg

        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17);
        skip(7 days);
        vault.applyCuratorFee();

        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18); // curator leg = 10 USDC

        vm.prank(RANDO);
        vault.settleProtocolPayment();

        assertEq(pts.calls(), 1, "curator points awarded once");
        assertEq(pts.lastCurator(), CURATOR);
        // Mock USDC is 18-decimal ⇒ 1e18-normalized value == curatorActual.
        assertEq(pts.lastValue(), 10e18, "dollar value normalized to 1e18");
        assertEq(vault.feeBufferLedger(), 10e18, "curator leg buffered (G)");
    }

    /// @notice With no PointsSystem wired (pointsSystem() == 0) the award is
    ///         skipped and the settle still completes.
    function test_SettleSkipsCuratorPointsWhenUnwired() public {
        registry.setDeclaredRate(address(vault), 0);
        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17);
        skip(7 days);
        vault.applyCuratorFee();

        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18);

        vm.prank(RANDO);
        vault.settleProtocolPayment(); // pointsSystem unset ⇒ no award, no revert
        assertEq(vault.feeBufferLedger(), 10e18, "curator leg still buffered without points");
    }

    // ================================================================
    // Curator affiliate (owner ruling 2026-08-20: affiliates are paid +
    // pointed for risk management). The affiliate takes a curator-declared
    // share OF THE CURATOR'S OWN fee leg at settlement, in the deposit
    // asset. Protocol and user cuts are untouched, so the setter is
    // immediate (no gate).
    // ================================================================

    event CuratorAffiliateSet(address indexed affiliate, uint256 shareWad);
    event CuratorAffiliateFeeSettled(address indexed affiliate, uint256 amount);
    event CuratorFeeSettled(address indexed curator, uint256 amount);

    /// @dev Set curatorFee = 10% via the gated path and stage a 100-gain so
    ///      the curator leg is exactly 10 USDC. declaredRate is isolated to 0
    ///      so only the curator/affiliate legs move (no transmute path).
    function _stageCuratorLegOf10() internal {
        registry.setDeclaredRate(address(vault), 0);
        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17); // 10%
        skip(7 days);
        vault.applyCuratorFee();
        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18); // curator leg = 10 USDC
    }

    function test_SetCuratorAffiliate_Auth() public {
        vm.prank(RANDO);
        vm.expectRevert(VenueVault.NotCurator.selector);
        vault.setCuratorAffiliate(address(0xA5), 3e17);
    }

    function test_SetCuratorAffiliate_RejectsShareAboveWad() public {
        vm.prank(CURATOR);
        vm.expectRevert(VenueVault.CuratorFeeTooHigh.selector);
        vault.setCuratorAffiliate(address(0xA5), 1e18 + 1);
    }

    function test_SetCuratorAffiliate_Immediate() public {
        address aff = address(0xA5);
        vm.expectEmit(true, false, false, true, address(vault));
        emit CuratorAffiliateSet(aff, 3e17);
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(aff, 3e17);
        assertEq(vault.curatorAffiliate(), aff, "affiliate set immediately");
        assertEq(vault.curatorAffiliateShareWad(), 3e17, "share set immediately");
    }

    /// @notice Fee leg 10, 30% share ⇒ affiliate 3, curator 7 (deposit asset).
    function test_SettleCuratorAffiliate_ShareMath() public {
        address aff = address(0xA5);
        _stageCuratorLegOf10();
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(aff, 3e17); // 30%

        vm.prank(RANDO);
        vault.settleProtocolPayment();

        assertEq(usdc.balanceOf(aff), 3e18, "affiliate gets 30% of the 10-fee leg (immediate)");
        assertEq(vault.feeBufferLedger(), 7e18, "curator 70% remainder buffered (G)");
        assertEq(usdc.balanceOf(CURATOR), 0, "curator not paid at settle");
    }

    function test_SettleCuratorAffiliate_EmitsSettlementEvents() public {
        address aff = address(0xA5);
        _stageCuratorLegOf10();
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(aff, 3e17);

        vm.expectEmit(true, false, false, true, address(vault));
        emit CuratorAffiliateFeeSettled(aff, 3e18);
        vm.expectEmit(true, false, false, true, address(vault));
        emit CuratorFeeSettled(CURATOR, 7e18);
        vm.prank(RANDO);
        vault.settleProtocolPayment();
    }

    /// @notice Zero-address affiliate disables the leg — the full curator fee
    ///         goes to the curator, no affiliate transfer.
    function test_SettleCuratorAffiliate_ZeroAddressDisables() public {
        _stageCuratorLegOf10();
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(address(0), 3e17); // address 0 ⇒ disabled

        vm.prank(RANDO);
        vault.settleProtocolPayment();
        assertEq(vault.feeBufferLedger(), 10e18, "curator buffers the full leg, affiliate leg off");
    }

    /// @notice Zero share disables the leg even with an affiliate address set.
    function test_SettleCuratorAffiliate_ZeroShareDisables() public {
        address aff = address(0xA5);
        _stageCuratorLegOf10();
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(aff, 0); // zero share ⇒ disabled

        vm.prank(RANDO);
        vault.settleProtocolPayment();
        assertEq(usdc.balanceOf(aff), 0, "affiliate gets nothing on zero share");
        assertEq(vault.feeBufferLedger(), 10e18, "curator buffers the full leg");
    }

    /// @notice Points: both legs recorded — curator via awardCuratorFee, the
    ///         affiliate via awardAffiliateFee in the RiskManager class. Mock
    ///         USDC is 18-decimal so the 1e18-normalized values equal the raw
    ///         amounts (scale == 1).
    function test_SettleCuratorAffiliate_PointsRecordedRiskManagerClass() public {
        MockPoints pts = new MockPoints();
        registry.setPointsSystem(address(pts));
        address aff = address(0xA5);
        _stageCuratorLegOf10();
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(aff, 3e17);

        vm.prank(RANDO);
        vault.settleProtocolPayment();

        // Curator leg.
        assertEq(pts.calls(), 1, "awardCuratorFee called once");
        assertEq(pts.lastCurator(), CURATOR);
        assertEq(pts.lastValue(), 7e18, "curator points == net 7");
        // S3 HONEST measurement: this curator holds no shares and the mock
        // registry reports no bond, so the skin ratio is 0 (floor-to-earn
        // would zero the weight in the real PointsSystem). The realized gain
        // ratio is positive (gain 100 / managed TVL) — a real earn-back.
        assertEq(pts.lastSkinRatioWad(), 0, "honest skin == 0 (no bond, no own shares)");
        assertGt(pts.lastGainRatioWad(), 0, "honest gain ratio > 0");
        // Affiliate leg.
        assertEq(pts.affiliateCalls(), 1, "awardAffiliateFee called once");
        assertEq(pts.lastAffiliate(), aff);
        assertEq(pts.lastAffiliateValue(), 3e18, "affiliate points == cut 3");
        assertTrue(
            pts.lastAffiliateClass() == PointsSystem.Class.RiskManager, "RiskManager class"
        );
    }

    // ================================================================
    // Fee-sacrifice on the curator/affiliate legs (owner design
    // 2026-08-20): each earner is paid (1 - r) of their leg; the
    // sacrificed share is NOT debited from idleLedger, so it stays in
    // totalAssets backing the share price. The end-of-settle
    // lastSettledAssets snapshot absorbs it — no phantom gain next
    // period. Points stay on the FULL leg values.
    // ================================================================

    function test_SettleCuratorFullSacrifice_RetainedInSharePrice() public {
        MockPoints pts = new MockPoints();
        registry.setPointsSystem(address(pts));
        pts.setSacrifice(CURATOR, PointsSystem.Class.RiskManager, 1e18); // r = 100%
        _stageCuratorLegOf10(); // deposit 1000 + yield 100, curator leg 10

        vm.prank(RANDO);
        vault.settleProtocolPayment();

        assertEq(usdc.balanceOf(CURATOR), 0, "curator receives 0 at full sacrifice");
        // The 10 stays in the vault backing share price (1000 + 100 - 0 paid).
        assertEq(vault.totalAssets(), 1100e18, "sacrificed leg retained in totalAssets");
        // Snapshot absorbed the retained amount — no phantom gain next settle.
        assertEq(vault.lastSettledAssets(), 1100e18, "snapshot includes the retained fee");
        vm.prank(RANDO);
        assertEq(vault.settleProtocolPayment(), 0, "second settle sees zero gain");
        assertEq(usdc.balanceOf(CURATOR), 0, "nothing paid on the re-settle");
        // Points still on the FULL leg (10, 18-dec asset ⇒ scale 1).
        assertEq(pts.calls(), 1, "awardCuratorFee still fires");
        assertEq(pts.lastValue(), 10e18, "points on the FULL 10 leg");
    }

    function test_SettleCuratorHalfSacrifice_SplitsLeg() public {
        MockPoints pts = new MockPoints();
        registry.setPointsSystem(address(pts));
        pts.setSacrifice(CURATOR, PointsSystem.Class.RiskManager, 5e17); // r = 50%
        _stageCuratorLegOf10();

        vm.prank(RANDO);
        vault.settleProtocolPayment();

        assertEq(vault.feeBufferLedger(), 5e18, "curator half-leg buffered (G)");
        assertEq(usdc.balanceOf(CURATOR), 0, "curator not paid at settle");
        assertEq(vault.totalAssets(), 1095e18, "other half retained in share price");
        assertEq(vault.lastSettledAssets(), 1095e18, "snapshot absorbs the retained half");
        assertEq(pts.lastValue(), 10e18, "points on the FULL leg");
    }

    function test_SettleCuratorAffiliateFullSacrifice() public {
        MockPoints pts = new MockPoints();
        registry.setPointsSystem(address(pts));
        address aff = address(0xA5);
        _stageCuratorLegOf10();
        vm.prank(CURATOR);
        vault.setCuratorAffiliate(aff, 3e17); // affCut 3, curatorNet 7
        pts.setSacrifice(aff, PointsSystem.Class.RiskManager, 1e18);

        vm.prank(RANDO);
        vault.settleProtocolPayment();

        assertEq(usdc.balanceOf(aff), 0, "affiliate receives 0 at full sacrifice");
        assertEq(vault.feeBufferLedger(), 7e18, "curator leg unaffected (buffered)");
        assertEq(usdc.balanceOf(CURATOR), 0, "curator not paid at settle");
        // The curator's 7 is buffered (in-vault, excluded from totalAssets);
        // the affiliate's sacrificed 3 stays backing the share price.
        assertEq(vault.totalAssets(), 1093e18, "affiliate cut retained in share price");
        assertEq(vault.lastSettledAssets(), 1093e18, "snapshot absorbs it");
        vm.prank(RANDO);
        assertEq(vault.settleProtocolPayment(), 0, "no phantom gain on re-settle");
        // Points still on the FULL cut, RiskManager class.
        assertEq(pts.affiliateCalls(), 1);
        assertEq(pts.lastAffiliateValue(), 3e18, "points on the FULL affiliate cut");
        assertTrue(pts.lastAffiliateClass() == PointsSystem.Class.RiskManager);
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
        uint256 served = vault.serveRedemption(500e18, 500e18, BOB);
        vm.stopPrank();

        assertEq(served, 300e18, "partial fill = available liquidity");
        assertEq(usdc.balanceOf(BOB) - bobBefore, 300e18, "lender got USDC");
        assertEq(vault.bufferBalance(), 300e18, "only served CDT credited (G2: no leak)");
        // Position not closed: shares intact.
        assertGt(vault.balanceOf(ALICE), 0, "position not closed");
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
        usdc.approve(address(vault), 10e18);
        vm.expectRevert(abi.encodeWithSelector(VenueVault.HeldLedgerMismatch.selector, 100e18, 300e18));
        vault.deposit(10e18, ALICE);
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
        usdc.approve(address(vault), 10e18);
        vm.expectRevert(abi.encodeWithSelector(VenueVault.HeldLedgerMismatch.selector, 50e18, 110e18));
        vault.deposit(10e18, ALICE);
        vm.stopPrank();
    }

    function test_ServeRedemptionAuth() public {
        _wireEngine();
        vm.prank(RANDO);
        vm.expectRevert(VenueVault.NotRedemptionEngine.selector);
        vault.serveRedemption(1e18, 1e18, BOB);
    }

    function test_ServeRedemptionRevertsBeforeWired() public {
        // redemptionEngine still zero → any caller rejected.
        vm.prank(RANDO);
        vm.expectRevert(VenueVault.NotRedemptionEngine.selector);
        vault.serveRedemption(1e18, 1e18, BOB);
    }

    function test_RedemptionEngineSourcedFromRegistry() public {
        // G1: the vault reads the engine from the registry — no per-vault setter.
        // A non-engine caller is rejected even after the registry wires ENGINE.
        registry.wireEngine(ENGINE);
        vm.prank(RANDO);
        vm.expectRevert(VenueVault.NotRedemptionEngine.selector);
        vault.serveRedemption(1e18, 1e18, BOB);
        // Re-wiring the registry (single source of truth) moves auth atomically.
        registry.wireEngine(RANDO);
        vm.prank(ENGINE);
        vm.expectRevert(VenueVault.NotRedemptionEngine.selector);
        vault.serveRedemption(1e18, 1e18, BOB);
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
        vault.serveRedemption(300e18, 400e18, BOB);
        vm.stopPrank();
        assertEq(vault.bufferBalance(), 300e18);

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
        vm.expectRevert(VenueVault.SharesNotTransferable.selector);
        vault.transfer(BOB, 1e18);

        vm.prank(ALICE);
        vm.expectRevert(VenueVault.SharesNotTransferable.selector);
        vault.approve(BOB, 1e18);

        vm.prank(ALICE);
        vm.expectRevert(VenueVault.SharesNotTransferable.selector);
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
        vm.expectRevert(VenueVault.TimelockNotElapsed.selector);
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
        vm.expectRevert(abi.encodeWithSelector(VenueVault.NoPendingCap.selector, address(venueA)));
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
        vm.expectRevert(abi.encodeWithSelector(VenueVault.ZeroCapVenue.selector, address(venueC)));
        vault.setSupplyQueue(q);
    }

    function test_UpdateWithdrawQueueSupersetInvariant() public {
        _deposit(ALICE, 100e18); // gives venueA a position
        // Try to drop venueA (index 0) while it still holds assets ⇒ revert.
        uint256[] memory idx = new uint256[](1);
        idx[0] = 1; // keep only venueB, drop venueA
        vm.prank(ALLOCATOR);
        vm.expectRevert(abi.encodeWithSelector(VenueVault.MissingVenue.selector, address(venueA)));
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
        vm.expectRevert(abi.encodeWithSelector(VenueVault.DuplicateVenue.selector, address(venueA)));
        vault.updateWithdrawQueue(idx);
    }

    // ================================================================
    // Role auths
    // ================================================================

    function test_RoleAuths() public {
        // Only owner sets roles.
        vm.prank(RANDO);
        vm.expectRevert(VenueVault.NotOwner.selector);
        vault.setCurator(RANDO);

        // Only curator submits caps.
        vm.prank(RANDO);
        vm.expectRevert(VenueVault.NotCurator.selector);
        vault.submitCap(address(venueA), 1e18);

        // Only allocator sets queues.
        address[] memory q = new address[](0);
        vm.prank(RANDO);
        vm.expectRevert(VenueVault.NotAllocator.selector);
        vault.setSupplyQueue(q);

        // Guardian cannot raise caps (revoke-only): submitCap by guardian fails.
        vm.prank(GUARDIAN);
        vm.expectRevert(VenueVault.NotCurator.selector);
        vault.submitCap(address(venueA), 1e18);
    }

    function test_ConstructorRejectsBadTimelock() public {
        vm.expectRevert(VenueVault.TimelockOutOfBounds.selector);
        new VenueVault(
            VenueVault.CoreParams({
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
            })
        );
    }

    // ---------------- internal helpers ----------------

    // ================================================================
    // S3 — honest skin accumulator (L1), loss bridge (L2/L3), and the
    // fee-first-loss buffer (G). docs/CURATOR-INCENTIVE-ALIGNMENT.md §4 P1.
    // ================================================================

    /// @dev Curator deposits into their OWN vault (receiver==caller). Gives the
    ///      curator vault shares so the skin accumulator has something to track.
    function _curatorDeposit(uint256 amount) internal {
        usdc.mint(CURATOR, amount);
        vm.startPrank(CURATOR);
        usdc.approve(address(vault), amount);
        vault.deposit(amount, CURATOR);
        vm.stopPrank();
    }

    /// @dev Set curatorFee = 10% (gated path) and wire a points mock. Returns it.
    function _wirePointsAndFee() internal returns (MockPoints pts) {
        pts = new MockPoints();
        registry.setPointsSystem(address(pts));
        registry.setDeclaredRate(address(vault), 0); // isolate the curator leg
        vm.prank(CURATOR);
        vault.declareCuratorFee(1e17); // 10%
        skip(7 days);
        vault.applyCuratorFee();
    }

    /// @notice L1 wash-skin: shares deposited in the SAME block as settle carry
    ///         ~zero time-weight, so the honest skin ratio is 0 (floor-to-earn
    ///         would then zero the RiskManager weight in PointsSystem).
    function test_Skin_WashDepositCountsAsZero() public {
        MockPoints pts = _wirePointsAndFee();
        _deposit(ALICE, 1000e18); // TVL provider
        _accrueVenueYield(venueA, 100e18); // gain 100
        _curatorDeposit(100e18); // WASH: curator buys shares right before settle

        vm.prank(RANDO);
        vault.settleProtocolPayment();

        assertEq(pts.calls(), 1, "curator fee awarded");
        assertEq(pts.lastSkinRatioWad(), 0, "wash skin time-weights to ~0");
    }

    /// @notice L1 aged skin: shares held across the full VESTING window carry
    ///         full weight, so the honest skin ratio ~= own-share value / TVL.
    function test_Skin_AgedSharesCountFully() public {
        MockPoints pts = _wirePointsAndFee();
        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18); // gain 100
        _curatorDeposit(100e18); // curator's own skin
        skip(90 days); // >= SKIN_WINDOW ⇒ full time-weight

        vm.prank(RANDO);
        vault.settleProtocolPayment();

        uint256 skin = pts.lastSkinRatioWad();
        // curator owns ~100 of a ~1200 managed TVL ⇒ ~8.3% skin, well above the
        // 1% floor and far above the wash case (0).
        assertGt(skin, 5e16, "aged skin is materially positive");
        assertLt(skin, 1.1e17, "aged skin ~= own-share value / TVL");
    }

    /// @notice Interchangeability (owner ruling 2026-08-26): the registry bond
    ///         counts toward skin exactly as own-shares do. With no shares, the
    ///         honest skin ratio is precisely bond ÷ managed TVL.
    function test_Skin_BondCountsTowardSkin() public {
        MockPoints pts = _wirePointsAndFee();
        registry.setBond(address(vault), 50e18); // bond only, no curator shares
        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18); // gain 100 ⇒ managed TVL 1100 at settle

        vm.prank(RANDO);
        vault.settleProtocolPayment();

        // 18-dec asset ⇒ scale 1; skin = bond * 1e18 / TVL.
        assertEq(pts.lastSkinRatioWad(), uint256(50e18) * 1e18 / 1100e18, "skin == bond / TVL");
    }

    /// @notice Honest L3 gain ratio = realized gain ÷ managed TVL (the earn-back
    ///         the PointsSystem applies before the discount).
    function test_Skin_HonestGainRatio() public {
        MockPoints pts = _wirePointsAndFee();
        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18); // gain 100, TVL 1100

        vm.prank(RANDO);
        vault.settleProtocolPayment();

        assertEq(pts.lastGainRatioWad(), uint256(100e18) * 1e18 / 1100e18, "gain / TVL");
    }

    /// @notice The loss bridge end-to-end: a realized settle-loss forfeits the
    ///         curator's points (reportCuratorLoss), slashes the bond pro-rata
    ///         (slashOnLoss), and the fee buffer absorbs the loss first.
    function test_LossBridge_ReportsSlashesAndAbsorbs() public {
        MockPoints pts = _wirePointsAndFee();
        registry.setBond(address(vault), 100e18);
        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18); // gain 100

        vm.prank(RANDO);
        vault.settleProtocolPayment(); // curator leg 10 buffered; baseline 1090
        assertEq(vault.feeBufferLedger(), 10e18, "10 buffered");
        uint256 baseline = vault.lastSettledAssets();
        assertEq(baseline, 1090e18, "baseline after gain settle");

        // Realize a 200 loss in the venue.
        venueA.takeLoss(200e18);
        assertEq(vault.totalAssets(), 890e18, "TVL dropped by the loss");

        vm.prank(RANDO);
        assertEq(vault.settleProtocolPayment(), 0, "loss settle pays nothing");

        // Loss ratio = grossLoss / baseline; buffer (10) absorbed first.
        uint256 ratio = uint256(200e18) * 1e18 / baseline;
        assertEq(pts.lossCalls(), 1, "reportCuratorLoss fired once");
        assertEq(pts.lastLossCurator(), CURATOR, "reported against the curator");
        assertEq(pts.lastLossRatioWad(), ratio, "honest loss ratio");

        assertEq(registry.slashOnLossCalls(), 1, "bond slashed once");
        uint256 slashed = uint256(100e18) * ratio / 1e18;
        assertEq(registry.bond(address(vault)), 100e18 - slashed, "bond slashed pro-rata");

        assertEq(vault.feeBufferLedger(), 0, "buffer fully absorbed first");
        // HWM KEPT (doc §2 G): the baseline is NOT lowered — fee accrual stays
        // gated until full recovery. The recognized depth lands in the floor.
        assertEq(vault.lastSettledAssets(), baseline, "HWM baseline never lowered");
        assertEq(vault.lossFloorAssets(), 900e18, "loss floor = TVL after absorption");
    }

    /// @notice Anti-griefing: a second permissionless settle at the same depth
    ///         must NOT re-report the loss or re-slash the bond; only a DEEPER
    ///         drop reports the increment.
    function test_LossBridge_NoDoubleReportOnRepeatSettle() public {
        MockPoints pts = _wirePointsAndFee();
        registry.setBond(address(vault), 100e18);
        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18);
        vm.prank(RANDO);
        vault.settleProtocolPayment(); // baseline 1090, buffer 10

        venueA.takeLoss(200e18);
        vm.prank(RANDO);
        vault.settleProtocolPayment(); // reports 200/1090, floor 900
        assertEq(pts.lossCalls(), 1);
        uint256 bondAfterFirst = registry.bond(address(vault));

        // Same depth: repeat settles are no-ops on the bridge.
        vm.prank(RANDO);
        vault.settleProtocolPayment();
        vm.prank(RANDO);
        vault.settleProtocolPayment();
        assertEq(pts.lossCalls(), 1, "no re-report at the same depth");
        assertEq(registry.slashOnLossCalls(), 1, "no re-slash at the same depth");
        assertEq(registry.bond(address(vault)), bondAfterFirst, "bond untouched");

        // A deeper drop reports only the INCREMENT (50 below the 900 floor).
        venueA.takeLoss(50e18);
        vm.prank(RANDO);
        vault.settleProtocolPayment();
        assertEq(pts.lossCalls(), 2, "increment reported");
        assertEq(pts.lastLossRatioWad(), uint256(50e18) * 1e18 / 900e18, "ratio vs the floor");
        assertEq(vault.lossFloorAssets(), 850e18, "floor tracks the new depth");

        // Recovery above the HWM: gain settle charges only ABOVE the old
        // baseline and clears the floor.
        _accrueVenueYield(venueA, 260e18); // 850 -> 1110 > 1090 baseline
        vm.prank(RANDO);
        vault.settleProtocolPayment(); // gain vs HWM = 20 => curator leg 2
        assertEq(vault.lossFloorAssets(), 0, "floor cleared on recovery");
        assertEq(vault.feeBufferLedger(), 2e18, "fee charged only above the HWM");
    }

    /// @notice First-loss ORDERING: a loss smaller than the buffer is fully
    ///         absorbed, leaving USER principal (share price) intact — the
    ///         curator still takes the points/bond hit on the gross loss.
    function test_LossBridge_BufferAbsorbsBeforePrincipal() public {
        MockPoints pts = _wirePointsAndFee();
        registry.setBond(address(vault), 100e18);
        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 200e18); // gain 200 ⇒ curator leg 20 buffered

        vm.prank(RANDO);
        vault.settleProtocolPayment();
        assertEq(vault.feeBufferLedger(), 20e18, "20 buffered");
        uint256 baseline = vault.lastSettledAssets(); // 1180

        // A 10 loss — smaller than the 20 buffer.
        venueA.takeLoss(10e18);
        vm.prank(RANDO);
        vault.settleProtocolPayment();

        assertEq(vault.feeBufferLedger(), 10e18, "buffer drew down by the 10 loss");
        assertEq(vault.lastSettledAssets(), baseline, "user principal fully protected");
        assertEq(pts.lossCalls(), 1, "curator still takes the points hit on gross loss");
    }

    /// @notice Fee-buffer vesting gate: buffered fees are NOT withdrawable until
    ///         VESTING_EPOCHS after the epoch earned (mirrors the L2 window).
    function test_FeeBuffer_VestingGate() public {
        _wirePointsAndFee();
        _deposit(ALICE, 1000e18);
        _accrueVenueYield(venueA, 100e18);
        vm.prank(RANDO);
        vault.settleProtocolPayment(); // buffers 10 at epoch 0

        // Before vesting: nothing withdrawable.
        vm.prank(CURATOR);
        assertEq(vault.withdrawBufferedFees(type(uint256).max), 0, "nothing vested yet");
        assertEq(usdc.balanceOf(CURATOR), 0, "curator unpaid pre-vest");
        assertEq(vault.feeBufferLedger(), 10e18, "buffer intact");

        // After VESTING_EPOCHS (3 * 30d): the epoch-0 bucket releases.
        skip(90 days);
        vm.prank(CURATOR);
        uint256 paid = vault.withdrawBufferedFees(type(uint256).max);
        assertEq(paid, 10e18, "vested bucket withdrawn");
        assertEq(usdc.balanceOf(CURATOR), 10e18, "curator paid after vesting");
        assertEq(vault.feeBufferLedger(), 0, "buffer emptied");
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

    /// @dev Build a CDT-denominated VenueVault (asset()==cdt) over a single
    ///      CDT venue, fully wired (curator/allocator/cap/supply queue).
    function _newCdtVault() internal returns (VenueVault cVault, MockVenue cVenue) {
        cVault = new VenueVault(
            VenueVault.CoreParams({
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
            })
        );
        cVenue = new MockVenue(IERC20(address(cdt)));

        vm.startPrank(OWNER);
        cVault.setCurator(CURATOR);
        cVault.setIsAllocator(ALLOCATOR, true);
        vm.stopPrank();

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
