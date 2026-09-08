// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// =====================================================================
// CS-3 v2 — curator APR rate + depth-weighted discovery (N1 PRE-FIX RED)
// =====================================================================
//
// WHAT CS-3 v2 IS
// ---------------
// CS-3 v1 shipped the curator ranking on a TRAILING REALIZED payment window:
// `recordPayment` fed a 30-slot daily ring buffer, `realizedRate()` annualized
// that trailing sum over `reportedAum`, `bucketOf()` ranked on it, and the
// borrower avoidance rate was the AUM-weighted realized rate of the LOWEST
// non-empty bucket, gated by a 3%-of-exposed-AUM de-minimis floor.
//
// CS-3 v2 replaces that whole spine with a DECLARED ANNUAL RATE, so a curator's
// rank is what it PROMISES per year, not what it happened to have paid in the
// last 30 days, and the borrower rate is discovered from a depth slice of the
// book rather than from one bucket.
//
// OWNER RULINGS ENCODED HERE (2026-09-06)
// ---------------------------------------
// T1 — TRAILING WINDOW DELETED. `PAYMENT_SLOTS` / `SLOT_DURATION_S` /
//      `PAYMENT_WINDOW_S`, the `_slotDay`/`_slotAmount` ring buffer and
//      `realizedRate()` are GONE. `bucketOf(vault)` becomes
//      `declaredRate[vault] / BUCKET_WIDTH_WAD`, clamped to `MAX_BUCKET_INDEX`.
//      A recorded payment no longer moves rank at all — the amount is
//      irrelevant to ranking now.
//
// T2 — DEPTH-WEIGHTED DISCOVERY. `MIN_AUM_DISCOVERY_BPS` (the 3% dust floor) is
//      GONE, replaced by `DISCOVERY_DEPTH_BPS = 900` (X = 9%). `avoidanceRate()`
//      walks buckets ASCENDING accumulating each redemption-EXPOSED vault's AUM
//      until 9% of TOTAL exposed AUM is covered — PARTIAL fill on the vault that
//      crosses the boundary — and returns the AUM-weighted mean of
//      `declaredRate` over exactly that slice. `GENESIS_AVOIDANCE_RATE_WAD` (1%)
//      stays a SEED used only on hold-last when no qualifying data exists; it is
//      NOT a floor, so a discovered rate below 1% is returned as-is.
//
// T4 — APR-DENOMINATED PROTOCOL PAYMENT. In `CuratorVault.settleProtocolPayment`
//      the protocol leg becomes
//
//          protocolPay = min( declaredApr * AUM * dt / SECONDS_PER_YEAR , gain )
//
//      where `declaredApr` is `CuratorRegistry.declaredRate(vault)` RE-DENOMINATED
//      from today's fraction-of-gain (WAD 0..1e18) into an ANNUAL rate in WAD/yr
//      (the same units as `avoidanceRate`), and `dt` is seconds since that vault's
//      last settle, tracked by a NEW per-vault `lastSettleTime` that is
//      initialized at vault init (so the FIRST settle does not see
//      `dt == block.timestamp`). `declaredApr` has NO upper bound — the `gain`
//      term is the only cap. The R11 `owedProtocol` arrears ledger and the
//      `protocolPay + curatorPay <= gain` split cap are unchanged.
//
// AUM BASIS — PENDING T3
// ----------------------
// T4's `AUM` term is the vault's asset-denominated AUM, in the same denomination
// as `gain`. The protocol-tracked-AUM ledger that will define it authoritatively
// is T3 and has NOT been written yet. Every T4 case below is therefore set up so
// the deposited principal, the settled baseline (`lastSettledAssets`) and any
// plausible tracked-AUM figure are ALL 1000e18, and only `totalAssets()` (which
// carries the un-settled gain on top) differs. The expected values pin the
// PRE-GAIN basis; when T3 lands, these numbers stand as long as the ledger
// tracks principal.
//
// WHY THIS FILE IS RED
// --------------------
// N1 pre-fix RED evidence: NO contract is modified by this change. The file
// references the CS-3 v2 API (`DISCOVERY_DEPTH_BPS()`, `lastSettleTime()`) that
// does not exist yet, so it does not COMPILE against current code — a compile
// failure IS the RED evidence, and is preferred over weakening a test to
// something that compiles green against the v1 spine.
// =====================================================================

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {CuratorRegistry, IFactoryView, IRevDistRevenueRouter} from "../contracts/CuratorRegistry.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";

// =====================================================================
// Mocks (Apr* prefix: this file must not collide with the mocks in
// CuratorRegistry.t.sol / CuratorVault.t.sol)
// =====================================================================

/// @dev Stand-in for DeploymentVaultFactory's `isFactoryVault` getter.
contract AprMockFactory is IFactoryView {
    mapping(address => bool) public recognized;

    function setVault(address v, bool ok) external {
        recognized[v] = ok;
    }

    function isFactoryVault(address v) external view returns (bool) {
        return recognized[v];
    }
}

/// @dev Stand-in RevenueDistributor sink.
contract AprMockRevDist is IRevDistRevenueRouter {
    uint256 public totalRecorded;

    function recordRevenue(bytes32, uint256 amount) external {
        totalRecorded += amount;
    }
}

/// @dev A CDT-denominated curator vault: asset()==cdt ⇒ NOT redemption-exposed,
///      so it never joins the discovery slice (HP-35).
contract AprMockCdtVault {
    address private immutable _cdt;

    constructor(address cdt_) {
        _cdt = cdt_;
    }

    function asset() external view returns (address) {
        return _cdt;
    }
}

/// @dev Plain mintable ERC20 (CDT / USDC stand-ins) for the T4 vault harness.
contract AprMockToken is ERC20 {
    constructor(string memory n, string memory s) ERC20(n, s) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Minimal ERC-4626 venue with settable yield — the CuratorVault's market.
contract AprMockVenue is ERC20 {
    IERC20 public immutable underlying;
    uint256 public depositCap = type(uint256).max;

    constructor(IERC20 u) ERC20("amv", "amv") {
        underlying = u;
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
        uint256 held = convertToAssets(balanceOf(owner));
        uint256 real = underlying.balanceOf(address(this));
        return held < real ? held : real;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        require(totalAssets() + assets <= depositCap, "cap");
        shares = convertToShares(assets);
        underlying.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner)
        external
        returns (uint256 shares)
    {
        shares = totalSupply() == 0
            ? assets
            : (assets * totalSupply() + totalAssets() - 1) / totalAssets();
        _burn(owner, shares);
        underlying.transfer(receiver, assets);
    }

    /// @notice Simulate yield: caller donates underlying, venue books it.
    function accrueYield(uint256 amount) external {
        underlying.transferFrom(msg.sender, address(this), amount);
    }
}

/// @dev Duck-typed registry seam for the T4 vault harness. Deliberately NOT
///      `is ICuratorRegistry`: T1 removes `realizedRate` from that interface, and
///      this file must stay a statement about the TARGET design rather than a
///      hostage of the v1 interface shape. The vault reaches the registry by
///      selector, so only the surface it actually calls is implemented here.
contract AprMockRegistry {
    mapping(address => uint256) public declared;
    mapping(address => uint256) public totalRecorded;
    mapping(address => uint256) public reportedAum;
    uint256 public recordCalls;
    address public redemptionEngine;

    /// @notice Under T4 this value is an ANNUAL rate in WAD/yr, not a
    ///         fraction-of-gain.
    function setDeclaredRate(address vault, uint256 aprWad) external {
        declared[vault] = aprWad;
    }

    function declaredRate(address vault) external view returns (uint256) {
        return declared[vault];
    }

    function declareRate(address vault, uint256 aprWad) external {
        declared[vault] = aprWad;
    }

    function recordPayment(address vault, uint256 cdtAmount) external {
        totalRecorded[vault] += cdtAmount;
        recordCalls++;
    }

    function setAum(uint256 aum) external {
        reportedAum[msg.sender] = aum;
    }

    function isListed(address) external pure returns (bool) {
        return true;
    }
}

/// @dev Transmuter seam: USDC→CDT at 1:1, zero utilization fee (the fee path is
///      already covered by CuratorVault.t.sol and would only obscure the APR
///      arithmetic here).
contract AprMockDrawTracker {
    AprMockToken public immutable cdt;
    AprMockToken public immutable usdc;
    mapping(address => uint256) public drawn;
    mapping(address => uint256) public retired;

    constructor(AprMockToken c, AprMockToken u) {
        cdt = c;
        usdc = u;
    }

    function drawForVault(uint256 cdtIn) external returns (uint256 usdcOut) {
        cdt.transferFrom(msg.sender, address(this), cdtIn);
        usdcOut = cdtIn;
        drawn[msg.sender] += cdtIn;
        usdc.mint(msg.sender, usdcOut);
    }

    function retireForVault(uint256 usdcIn) external returns (uint256 cdtOut) {
        usdc.transferFrom(msg.sender, address(this), usdcIn);
        cdtOut = usdcIn;
        retired[msg.sender] += usdcIn;
        cdt.mint(msg.sender, cdtOut);
    }

    function transmute(bool cdtIn, uint256 amount, address recipient)
        external
        returns (uint256 received, uint256 fee)
    {
        address rcpt = recipient == address(0) ? msg.sender : recipient;
        fee = 0;
        received = amount;
        if (cdtIn) {
            cdt.transferFrom(msg.sender, address(this), amount);
            usdc.mint(rcpt, received);
        } else {
            usdc.transferFrom(msg.sender, address(this), amount);
            cdt.mint(rcpt, received);
        }
    }

    function drawnOf(address v) external view returns (uint256) {
        return drawn[v];
    }

    function retiredOf(address v) external view returns (uint256) {
        return retired[v];
    }

    function currentUtilizationFeeWad() external pure returns (uint256) {
        return 0;
    }
}

// =====================================================================
// T1 + T2 — CuratorRegistry: declared-APR ranking + depth discovery
// =====================================================================

contract CuratorAprRateRegistryTest is Test {
    CuratorRegistry internal reg;
    MembraneToken internal cdt;
    AprMockFactory internal factory;
    AprMockRevDist internal revdist;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ENGINE = address(0xE491E);

    // Curator vaults are bare addresses (no code ⇒ redemption-EXPOSED by
    // default, CuratorRegistry._isRedemptionExposed).
    address internal constant VAULT = address(0xA017);
    address internal constant VAULT2 = address(0xA022);
    address internal constant VAULT3 = address(0xA033);

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        reg = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        factory = new AprMockFactory();
        revdist = new AprMockRevDist();

        factory.setVault(VAULT, true);
        factory.setVault(VAULT2, true);
        factory.setVault(VAULT3, true);

        vm.prank(OWNER);
        reg.initialize(address(revdist), address(factory), ENGINE);
    }

    // ---------------- helpers ----------------

    /// @dev List + declare an ANNUAL rate + report AUM. Declared first so the
    ///      bucket assignment is settled by the time AUM lands, whichever of the
    ///      two the implementation hangs the refresh on.
    function _seedVault(address vault, uint256 aprWad, uint256 aum) internal {
        reg.list(vault);
        vm.prank(vault);
        reg.declareRate(vault, aprWad);
        vm.prank(vault);
        reg.setAum(aum);
    }

    // ================================================================
    // T1 — ranking is the DECLARED APR; the trailing window is gone
    // ================================================================

    /// @notice `bucketOf == declaredRate / BUCKET_WIDTH_WAD`. A 2%/yr declaration
    ///         at a 0.5% bucket width is bucket 4 — computed from the DECLARATION
    ///         alone, with no payment ever recorded (under v1 a vault that never
    ///         paid had `realizedRate == 0` and sat in bucket 0 forever).
    function test_T1_BucketTracksDeclaredApr() public {
        _seedVault(VAULT, 2e16, 1_000e18); // 2%/yr
        _seedVault(VAULT2, 7e15, 1_000e18); // 0.7%/yr

        assertEq(reg.declaredRate(VAULT), 2e16, "declaration stored");
        assertEq(reg.BUCKET_WIDTH_WAD(), 5e15, "0.5% bucket width");
        // 2e16 / 5e15 == 4  (2% / 0.5%)
        assertEq(reg.bucketOf(VAULT), 4, "2%/yr ranks in bucket 4");
        // 7e15 / 5e15 == 1  (floor division: 0.7% is a bucket-1 rate)
        assertEq(reg.bucketOf(VAULT2), 1, "0.7%/yr floors into bucket 1");
        assertEq(reg.bucketIndexOf(VAULT), 4, "settled membership matches");
        assertEq(reg.bucketIndexOf(VAULT2), 1, "settled membership matches");
    }

    /// @notice A recorded payment is IRRELEVANT to ranking now. Under v1 a
    ///         500e18 payment against 1_000e18 of AUM annualized over the 30-day
    ///         window to ~608%/yr and flung the vault to a bucket in the
    ///         hundreds; under T1 the vault does not move off its declaration.
    function test_T1_BucketDoesNotMoveOnRecordedPayment() public {
        _seedVault(VAULT, 2e16, 1_000e18); // 2%/yr ⇒ bucket 4
        assertEq(reg.bucketOf(VAULT), 4, "pre-payment bucket");

        vm.prank(VAULT);
        reg.recordPayment(VAULT, 500e18); // half of AUM in one day

        assertEq(reg.bucketOf(VAULT), 4, "payment amount does not rank");
        assertEq(reg.bucketIndexOf(VAULT), 4, "settled membership unchanged");
        assertEq(reg.declaredRate(VAULT), 2e16, "declaration untouched");
    }

    /// @notice The clamp survives T1: the index still bounds every bucket walk,
    ///         so an absurd declaration collapses into the top bucket instead of
    ///         pushing `_maxSeenBucket` near 1e14 (Bug08).
    function test_T1_BucketClampedAtMaxIndex() public {
        _seedVault(VAULT, 1e30, 1_000e18); // 1e30 / 5e15 == 2e14 raw index

        assertEq(reg.bucketOf(VAULT), reg.MAX_BUCKET_INDEX(), "clamped to the top bucket");
        assertEq(reg.MAX_BUCKET_INDEX(), 2000, "top bucket pin");
    }

    // ================================================================
    // T2 — depth-weighted avoidance-rate discovery (X = 9%)
    // ================================================================

    function test_T2_DiscoveryDepthConstantIs9Pct() public view {
        assertEq(reg.DISCOVERY_DEPTH_BPS(), 900, "X = 9% of total exposed AUM");
    }

    /// @notice The slice spans MULTIPLE buckets — the lowest non-empty bucket no
    ///         longer sets the rate by itself. 4k (bucket 2, 1%/yr) + 5k
    ///         (bucket 4, 2%/yr) exactly fill the 9k depth target out of 100k
    ///         total exposed AUM; the 91k bucket-20 vault is entirely outside it.
    function test_T2_DepthSliceSpansMultipleBuckets() public {
        _seedVault(VAULT, 1e16, 4_000e18); // 1%/yr  ⇒ bucket 2
        _seedVault(VAULT2, 2e16, 5_000e18); // 2%/yr  ⇒ bucket 4
        _seedVault(VAULT3, 10e16, 91_000e18); // 10%/yr ⇒ bucket 20

        assertEq(reg.bucketOf(VAULT), 2);
        assertEq(reg.bucketOf(VAULT2), 4);
        assertEq(reg.bucketOf(VAULT3), 20);

        // total exposed AUM = 4_000 + 5_000 + 91_000 = 100_000e18
        // depth target      = 100_000e18 * 900 / 10_000 = 9_000e18
        // slice             = VAULT 4_000e18 @ 1%/yr  +  VAULT2 5_000e18 @ 2%/yr
        uint256 expected = (1e16 * 4_000e18 + 2e16 * 5_000e18) / 9_000e18;
        assertEq(expected, 15_555_555_555_555_555, "hand-check: ~1.5556%/yr");
        assertEq(reg.avoidanceRate(), expected, "AUM-weighted mean over the depth slice");

        // The second bucket really did participate: a lowest-bucket-only rule
        // would return the 1%/yr of bucket 2.
        assertGt(reg.avoidanceRate(), 1e16, "not the lowest bucket alone");
        assertLt(reg.avoidanceRate(), 2e16, "and not the second bucket alone");
    }

    /// @notice The 3% de-minimis floor is GONE: a vault holding 2% of exposed AUM
    ///         (which v1's `MIN_AUM_DISCOVERY_BPS = 300` skipped outright) now
    ///         contributes its full 2k to the slice and drags the mean down.
    function test_T2_SubThreePercentVaultParticipates() public {
        _seedVault(VAULT, 1e16, 2_000e18); // 1%/yr, 2% of exposed AUM ⇒ bucket 2
        _seedVault(VAULT2, 10e16, 98_000e18); // 10%/yr ⇒ bucket 20

        // total exposed AUM = 100_000e18 ⇒ depth target 9_000e18
        // slice = VAULT 2_000e18 @ 1%/yr  +  VAULT2 7_000e18 @ 10%/yr (partial)
        uint256 expected = (1e16 * 2_000e18 + 10e16 * 7_000e18) / 9_000e18;
        assertEq(expected, 8e16, "hand-check: exactly 8%/yr");
        assertEq(reg.avoidanceRate(), expected, "the 2%-of-AUM vault is in the slice");
        assertLt(reg.avoidanceRate(), 10e16, "it pulled the rate below the big vault's 10%");
    }

    /// @notice The vault that CROSSES the 9% boundary is filled PARTIALLY and its
    ///         partial AUM is what weights it — no cliff to the lowest bucket's
    ///         rate, and no all-or-nothing admission of the boundary vault.
    function test_T2_PartialFillAtDepthBoundary() public {
        _seedVault(VAULT, 1e16, 1_000e18); // 1%/yr ⇒ bucket 2
        _seedVault(VAULT2, 5e16, 99_000e18); // 5%/yr ⇒ bucket 10

        // total exposed AUM = 100_000e18 ⇒ depth target 9_000e18
        // slice = VAULT 1_000e18 @ 1%/yr  +  VAULT2 8_000e18 @ 5%/yr (partial:
        // only 8_000 of its 99_000 is inside the depth window)
        uint256 expected = (1e16 * 1_000e18 + 5e16 * 8_000e18) / 9_000e18;
        assertEq(expected, 45_555_555_555_555_555, "hand-check: ~4.5556%/yr");
        assertEq(reg.avoidanceRate(), expected, "weighted mean across a partial fill");

        assertTrue(reg.avoidanceRate() != 1e16, "not a cliff onto the lowest bucket");
        assertTrue(reg.avoidanceRate() != 5e16, "not the boundary vault alone either");
    }

    /// @notice HOLD-LAST is intact: a CDT-denominated vault is not
    ///         redemption-exposed, so with it as the only listing there is no
    ///         exposed AUM, no qualifying slice, and the genesis SEED persists.
    function test_T2_HoldsGenesisSeedWhenNoExposedAum() public {
        AprMockCdtVault cdtVault = new AprMockCdtVault(address(cdt));
        factory.setVault(address(cdtVault), true);
        _seedVault(address(cdtVault), 3e16, 100_000e18); // 3%/yr, would-be bucket 6

        assertFalse(reg.redemptionExposed(address(cdtVault)), "CDT vault is not exposed");
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD(), "hold-last on the seed");
        assertEq(reg.avoidanceRate(), 1e16, "1% genesis pin (A11)");
    }

    /// @notice The genesis seed is a SEED, not a FLOOR: once a qualifying slice
    ///         exists, a discovered rate BELOW 1%/yr is returned unmodified.
    function test_T2_GenesisSeedIsNotAFloor() public {
        _seedVault(VAULT, 2e15, 100_000e18); // 0.2%/yr ⇒ bucket 0

        // Only one exposed vault: the depth target (9_000e18) is filled entirely
        // out of its AUM, so the weighted mean is just its declaration.
        uint256 expected = (2e15 * 9_000e18) / 9_000e18;
        assertEq(expected, 2e15, "hand-check: 0.2%/yr");
        assertEq(reg.avoidanceRate(), expected, "discovered rate returned as-is");
        assertLt(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD(), "below genesis, not clamped");
    }
}

// =====================================================================
// T4 — CuratorVault: APR-denominated protocol payment
// =====================================================================

contract CuratorAprRateVaultTest is Test {
    AprMockToken internal cdt;
    AprMockToken internal usdc;
    AprMockRegistry internal registry;
    AprMockDrawTracker internal drawTracker;

    address internal constant OWNER = address(0xA11CE);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALLOCATOR = address(0xA110C);
    address internal constant ALICE = address(0x1111);
    address internal constant RANDO = address(0x3333);
    address internal constant REVDIST = address(0xDDDD);

    uint256 internal constant TL = 1 days; // instance timelock (venue cap raises)

    /// @dev MembraneMath.SECONDS_PER_YEAR — spelled out so the expected values
    ///      below can be checked by hand without opening the library.
    uint256 internal constant YEAR_S = 31_536_000;

    function setUp() public {
        vm.warp(30 days);
        cdt = new AprMockToken("CDT", "CDT");
        usdc = new AprMockToken("USDC", "USDC");
        registry = new AprMockRegistry();
        drawTracker = new AprMockDrawTracker(cdt, usdc);

        usdc.mint(ALICE, 10_000_000e18);
    }

    // ---------------- helpers ----------------

    /// @dev Fresh USDC vault + one uncapped venue. Returns the vault, its venue,
    ///      and `t0` — the timestamp the vault was CONSTRUCTED at, which under T4
    ///      is what `lastSettleTime` is initialized to. Every test warps to an
    ///      ABSOLUTE `t0 + elapsed` so the setup ritual's own 1-day cap-timelock
    ///      warp cannot leak into `dt`.
    function _newVault() internal returns (CuratorVault v, AprMockVenue venue, uint256 t0) {
        v = new CuratorVault(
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
            })
        );
        t0 = block.timestamp;
        venue = new AprMockVenue(IERC20(address(usdc)));

        vm.startPrank(OWNER);
        v.setCurator(CURATOR);
        v.setIsAllocator(ALLOCATOR, true);
        vm.stopPrank();

        vm.prank(CURATOR);
        v.submitCap(address(venue), 1_000_000e18);
        vm.warp(block.timestamp + TL);
        v.acceptCap(address(venue));

        address[] memory q = new address[](1);
        q[0] = address(venue);
        vm.prank(ALLOCATOR);
        v.setSupplyQueue(q);
    }

    function _deposit(CuratorVault v, address user, uint256 amount) internal {
        vm.startPrank(user);
        usdc.approve(address(v), amount);
        v.deposit(amount, user);
        vm.stopPrank();
    }

    function _accrue(AprMockVenue venue, uint256 amount) internal {
        usdc.mint(address(this), amount);
        usdc.approve(address(venue), amount);
        venue.accrueYield(amount);
    }

    // ================================================================
    // T4 — protocolPay = min(apr * AUM * dt / YEAR, gain)
    // ================================================================

    /// @notice The payment is TIME-proportional, not a fraction of the gain.
    ///         10%/yr on 1000 AUM held for one full year is 100 — the 500 of
    ///         realized gain only has to be large enough not to cap it. Under the
    ///         v1 fraction-of-gain rule the same inputs paid 50.
    function test_T4_PaymentIsTimeProportionalNotFractionOfGain() public {
        (CuratorVault v, AprMockVenue venue, uint256 t0) = _newVault();
        registry.setDeclaredRate(address(v), 1e17); // 10%/yr

        assertEq(v.lastSettleTime(), t0, "lastSettleTime seeded at vault init, not at 0");

        _deposit(v, ALICE, 1000e18); // AUM basis = 1000e18 (see T3 note in header)
        vm.warp(t0 + 365 days); // dt = 31_536_000 s == exactly one year
        _accrue(venue, 500e18); // gain = 500e18

        vm.prank(RANDO);
        uint256 paid = v.settleProtocolPayment();

        // apr * AUM * dt / YEAR = 1e17 * 1000e18 * 31_536_000 / (1e18 * 31_536_000)
        uint256 aprTerm = (1e17 * 1000e18 * YEAR_S) / (1e18 * YEAR_S);
        assertEq(aprTerm, 100e18, "hand-check: 10% of 1000 over one year");
        assertLt(aprTerm, 500e18, "gain does not cap here");
        assertEq(paid, 100e18, "APR-denominated payment");
        assertTrue(paid != 50e18, "NOT the v1 fraction-of-gain (10% of 500)");
        assertEq(v.lastSettleTime(), t0 + 365 days, "settle stamps the next window start");
    }

    /// @notice The `gain` term is the ONLY cap on the APR leg — `declaredApr` is
    ///         unbounded, so a 50%/yr declaration against 1000 AUM accrues 500 of
    ///         claim in a year but collects only the 10 of realized gain.
    function test_T4_GainCapBindsWhenAprTermExceedsGain() public {
        (CuratorVault v, AprMockVenue venue, uint256 t0) = _newVault();
        registry.setDeclaredRate(address(v), 5e17); // 50%/yr — no upper bound

        _deposit(v, ALICE, 1000e18);
        vm.warp(t0 + 365 days);
        _accrue(venue, 10e18); // gain = 10e18 only

        vm.prank(RANDO);
        uint256 paid = v.settleProtocolPayment();

        uint256 aprTerm = (5e17 * 1000e18 * YEAR_S) / (1e18 * YEAR_S);
        assertEq(aprTerm, 500e18, "hand-check: 50% of 1000 over one year");
        assertGt(aprTerm, 10e18, "the APR term exceeds the gain");
        assertEq(paid, 10e18, "capped at the realized gain, never charged to principal");
        assertTrue(paid != 5e18, "NOT the v1 fraction-of-gain (50% of 10)");
    }

    /// @notice While the APR term binds, the payment is INDEPENDENT of how much
    ///         yield was produced: 200 of gain and 400 of gain both pay the same
    ///         100. Under v1 doubling the gain doubled the payment.
    function test_T4_DoublingYieldDoesNotChangePaymentWhileAprBinds() public {
        (CuratorVault v1, AprMockVenue venue1, uint256 t1) = _newVault();
        registry.setDeclaredRate(address(v1), 1e17); // 10%/yr
        _deposit(v1, ALICE, 1000e18);
        vm.warp(t1 + 365 days);
        _accrue(venue1, 200e18);
        vm.prank(RANDO);
        uint256 paidLowYield = v1.settleProtocolPayment();

        (CuratorVault v2, AprMockVenue venue2, uint256 t2) = _newVault();
        registry.setDeclaredRate(address(v2), 1e17); // 10%/yr
        _deposit(v2, ALICE, 1000e18);
        vm.warp(t2 + 365 days);
        _accrue(venue2, 400e18); // twice the yield, same AUM and same window
        vm.prank(RANDO);
        uint256 paidHighYield = v2.settleProtocolPayment();

        // 1e17 * 1000e18 * 31_536_000 / (1e18 * 31_536_000) == 100e18 in BOTH.
        assertEq(paidLowYield, 100e18, "APR term binds against 200 of gain");
        assertEq(paidHighYield, 100e18, "APR term still binds against 400 of gain");
        assertEq(paidHighYield, paidLowYield, "payment is rate x AUM x time, not a yield share");
        assertTrue(paidHighYield != 40e18, "NOT the v1 fraction-of-gain (10% of 400)");
    }

    /// @notice Half the elapsed time pays half the amount. 182.5 days is
    ///         15_768_000 s == YEAR_S / 2.
    function test_T4_HalfTheElapsedTimePaysHalf() public {
        (CuratorVault v, AprMockVenue venue, uint256 t0) = _newVault();
        registry.setDeclaredRate(address(v), 1e17); // 10%/yr

        _deposit(v, ALICE, 1000e18);
        uint256 halfYear = 182 days + 12 hours; // 15_724_800 + 43_200 = 15_768_000
        assertEq(halfYear, YEAR_S / 2, "hand-check: exactly half a year");
        vm.warp(t0 + halfYear);
        _accrue(venue, 500e18); // gain far above the APR term ⇒ no cap

        vm.prank(RANDO);
        uint256 paid = v.settleProtocolPayment();

        uint256 aprTerm = (1e17 * 1000e18 * 15_768_000) / (1e18 * YEAR_S);
        assertEq(aprTerm, 50e18, "hand-check: 10% of 1000 for half a year");
        assertEq(paid, 50e18, "half the window pays half the annual amount");
    }
}
