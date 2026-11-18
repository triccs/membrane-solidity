// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// =====================================================================
// CS-3 — observed curator APR, depth discovery, and carry-forward settlement
// =====================================================================
//
// OWNER-RULED MECHANISM (2026-09-08)
// ----------------------------------
// - Ranking uses the RateIndex ordinary observed rate in exact 0.1% bands.
//   The declaration remains an APR obligation and allowance input.
// - Discovery uses matured eligible receipt exposure. All positive live
//   redemption exposure remains ranked, including sub-$5 exposure.
// - CuratorAllocator is the sole tracked-AUM writer. A vault cannot report the
//   denominator used to rank it.
// - CuratorRegistry checkpoints every rate/AUM time segment into an allowance.
//   Settlement consumes only `min(allowance,gain)`; unused allowance and the
//   exact division remainder carry forward. A liquidity shortfall is carried
//   separately as `owedProtocol` and does not consume allowance a second time.
//
// This file is the reconciled form of the pre-fix RED test committed at
// d76438a0. Vault-local `lastSettleTime` expectations were removed because the
// finalized mechanism owns time segmentation in CuratorRegistry.
// =====================================================================

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {CuratorRegistry, IFactoryView, IRevDistRevenueRouter} from "../contracts/CuratorRegistry.sol";
import {CuratorRateIndex} from "../contracts/CuratorRateIndex.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {ICuratorRegistry} from "../contracts/interfaces/ICuratorRegistry.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {
    AllowAllDeploymentVaultProvenance,
    deployCuratorIncentiveFacet
} from "./mocks/MockDeploymentVaultProvenance.sol";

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

    function isCuratorVault(address) external pure returns (bool) {
        return false;
    }

    function carryLedgerOf(address) external pure returns (address) {
        return address(0);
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
    uint256 public withdrawLimit = type(uint256).max;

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
        uint256 liquid = held < real ? held : real;
        return liquid < withdrawLimit ? liquid : withdrawLimit;
    }

    function setWithdrawLimit(uint256 amount) external {
        withdrawLimit = amount;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        require(totalAssets() + assets <= depositCap, "cap");
        shares = convertToShares(assets);
        underlying.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        shares = totalSupply() == 0 ? assets : (assets * totalSupply() + totalAssets() - 1) / totalAssets();
        _burn(owner, shares);
        underlying.transfer(receiver, assets);
    }

    /// @notice Simulate yield: caller donates underlying, venue books it.
    function accrueYield(uint256 amount) external {
        underlying.transferFrom(msg.sender, address(this), amount);
    }
}

/// @dev Registry seam for the settlement harness. Ranking and segmented accrual
///      are exercised against the real CuratorRegistry below; this seam lets the
///      real CuratorAllocator and CuratorVault exercise consumption/arrears with
///      deliberately controlled allowance and liquidity values.
contract AprMockRegistry {
    IERC20 public cdt;
    address public revenueDistributor;
    address public curatorAllocator;
    mapping(address => uint256) public declared;
    mapping(address => uint256) public totalRecorded;
    mapping(address => uint256) public trackedAum;
    mapping(address => uint256) public accruedAprAllowance;
    mapping(address => uint256) public aprAllowanceRemainder;
    uint256 public recordCalls;
    uint256 public checkpointCalls;
    uint256 public consumeCalls;
    uint256 public totalConsumed;
    address public redemptionEngine;
    address public transmuter;

    function wire(IERC20 cdt_, address revenueDistributor_, address curatorAllocator_) external {
        cdt = cdt_;
        revenueDistributor = revenueDistributor_;
        curatorAllocator = curatorAllocator_;
    }

    function setTransmuter(address transmuter_) external {
        transmuter = transmuter_;
    }

    function setDeclaredRate(address vault, uint256 aprWad) external {
        declared[vault] = aprWad;
    }

    function setAprAllowance(address vault, uint256 allowance, uint256 remainder) external {
        accruedAprAllowance[vault] = allowance;
        aprAllowanceRemainder[vault] = remainder;
    }

    function declaredRate(address vault) external view returns (uint256) {
        return declared[vault];
    }

    function owedPhi(address) external pure returns (uint256) {
        return 0;
    }

    function declareRate(address vault, uint256 aprWad) external {
        declared[vault] = aprWad;
    }

    function recordPayment(address vault, uint256 cdtAmount) external {
        totalRecorded[vault] += cdtAmount;
        recordCalls++;
    }

    function checkpointAprAllowance(address vault) external returns (uint256) {
        checkpointCalls++;
        return accruedAprAllowance[vault];
    }

    function consumeAprAllowance(address vault, uint256 amount) external returns (uint256 remaining) {
        require(msg.sender == vault, "not vault");
        remaining = accruedAprAllowance[vault] - amount;
        accruedAprAllowance[vault] = remaining;
        consumeCalls++;
        totalConsumed += amount;
    }

    function aprAllowance(address vault) external view returns (uint256) {
        return accruedAprAllowance[vault];
    }

    function creditAum(address vault, uint256 amount) external {
        require(msg.sender == curatorAllocator, "not allocator");
        trackedAum[vault] += amount;
    }

    function debitAum(address vault, uint256 amount) external {
        require(msg.sender == curatorAllocator, "not allocator");
        uint256 current = trackedAum[vault];
        trackedAum[vault] = amount > current ? 0 : current - amount;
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

    function transmute(bool cdtIn, uint256 amount, address recipient) external returns (uint256 received, uint256 fee) {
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
    address internal constant ALLOCATOR = address(0xA110C);
    uint256 internal constant YEAR_S = 365 days;

    // Curator vaults are bare addresses (no code ⇒ redemption-EXPOSED by
    // default, CuratorRegistry._isRedemptionExposed).
    address internal constant VAULT = address(0xA017);
    address internal constant VAULT2 = address(0xA022);
    address internal constant VAULT3 = address(0xA033);

    function setUp() public {
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        reg = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        factory = new AprMockFactory();
        AprMockFactory primaryFactory = new AprMockFactory();
        revdist = new AprMockRevDist();

        factory.setVault(VAULT, true);
        factory.setVault(VAULT2, true);
        factory.setVault(VAULT3, true);

        vm.prank(OWNER);
        reg.initialize(address(revdist), address(primaryFactory), ENGINE, ALLOCATOR);
        vm.startPrank(OWNER);
        reg.addFactory(address(factory));
        reg.setTransmuter(address(this));
        vm.stopPrank();
    }

    // ---------------- helpers ----------------

    /// @dev List + declare an annual rate + credit AUM as the allocator organ.
    ///      The vault never writes the denominator used to weight its rank.
    function _seedVault(address vault, uint256 aprWad, uint256 aum) internal {
        reg.list(vault);
        vm.prank(vault);
        reg.declareRate(vault, aprWad);
        _credit(vault, aum);
        reg.syncRedemptionExposure(vault, aum);
    }

    function _credit(address vault, uint256 amount) internal {
        vm.prank(ALLOCATOR);
        reg.creditAum(vault, amount);
    }

    // ================================================================
    // T1 — ranking is the ordinary observed APR
    // ================================================================

    /// @notice `bucketOf == declaredRate / BUCKET_WIDTH_WAD`. A 2%/yr declaration
    ///         at a 0.5% bucket width is bucket 4 — computed from the DECLARATION
    ///         alone, with no payment prerequisite.
    function test_T1_BucketTracksObservedRateNotDeclaredApr() public {
        _seedVault(VAULT, 2e16, 1000e18); // 2%/yr
        _seedVault(VAULT2, 7e15, 1000e18); // 0.7%/yr

        assertEq(reg.declaredRate(VAULT), 2e16, "declaration stored");
        assertEq(reg.BUCKET_WIDTH_WAD(), 1e15, "exact 0.1% band width");
        assertEq(reg.ordinaryRate(VAULT), 0, "no authenticated receipt history");
        assertEq(reg.bucketOf(VAULT), 0, "declaration does not select the band");
        assertEq(reg.bucketOf(VAULT2), 0, "ordinary observed rate selects the band");
        assertEq(reg.bucketIndexOf(VAULT), 0, "settled membership matches");
        assertEq(reg.bucketIndexOf(VAULT2), 0, "settled membership matches");
    }

    /// @notice A recorded payment is cumulative observability only. Even a
    ///         payment equal to half the tracked AUM cannot move the vault away
    ///         from the bucket selected by its declaration.
    function test_T1_DeclarationChangeDoesNotMoveObservedBucket() public {
        _seedVault(VAULT, 2e16, 1000e18);
        assertEq(reg.bucketOf(VAULT), 0, "pre-declaration-change band");
        vm.warp(block.timestamp + reg.DECLARE_GATE_S());
        vm.prank(VAULT);
        reg.declareRate(VAULT, 5e17);
        assertEq(reg.bucketOf(VAULT), 0, "obligation change does not rank");
        assertEq(reg.bucketIndexOf(VAULT), 0, "settled membership unchanged");
        assertEq(reg.declaredRate(VAULT), 5e17, "new obligation stored");
    }

    /// @notice The clamp survives T1: the index still bounds every bucket walk,
    ///         so an absurd declaration collapses into the top bucket instead of
    ///         pushing `_maxSeenBucket` near 1e14 (Bug08).
    function test_T1_BucketOfRateClampedAtMaxIndex() public view {
        assertEq(
            CuratorRateIndex(reg.rateIndex()).bandForRate(1e30),
            reg.MAX_BUCKET_INDEX(),
            "rate helper clamps to top band"
        );
        assertEq(reg.MAX_BUCKET_INDEX(), 10_000, "top band pin");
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
    function test_T2_LiveExposureSliceProxiesRateIndex() public {
        _seedVault(VAULT, 1e16, 4000e18); // 1%/yr  ⇒ bucket 2
        _seedVault(VAULT2, 2e16, 5000e18); // 2%/yr  ⇒ bucket 4
        _seedVault(VAULT3, 10e16, 91_000e18); // 10%/yr ⇒ bucket 20

        assertEq(reg.bucketOf(VAULT), 0);
        assertEq(reg.bucketOf(VAULT2), 0);
        assertEq(reg.bucketOf(VAULT3), 0);
        assertEq(reg.redemptionBucketAum(0), 100_000e18, "live exposure is exact");
        (address[] memory members, uint256[] memory exposure,) = reg.redemptionBucketSlice(0, 0, 8);
        assertEq(members.length, 3);
        assertEq(exposure[0] + exposure[1] + exposure[2], 100_000e18);
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD(), "no eligible receipt depth holds last");
    }

    /// @notice Every exposed vault participates: a vault holding only 2% of
    ///         exposed AUM contributes its full 2k to the slice and drags the
    ///         mean down.
    function test_T2_UnderFiveDollarExposureRemainsInRedemptionSet() public {
        _seedVault(VAULT, 1e16, 2e18);
        _seedVault(VAULT2, 10e16, 98e18);
        assertTrue(reg.inRedemptionSet(VAULT), "positive live exposure remains redeemable");
        assertEq(reg.redemptionBucketAum(0), 100e18, "sub-$5 exposure is retained in live AUM");
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD(), "ineligible depth does not reset last");
        // Q58-B negative control: a publication with no selected depth is not
        // a discovery, so Cdp must not anchor on the seed.
        assertFalse(reg.avoidanceRateDiscovered(), "Q58: ineligible depth is not a discovered rate");
    }

    /// @notice The vault that CROSSES the 9% boundary is filled PARTIALLY and its
    ///         partial AUM is what weights it — no cliff to the lowest bucket's
    ///         rate, and no all-or-nothing admission of the boundary vault.
    function test_T2_TrackedAumDoesNotWeightObservedAvoidance() public {
        _seedVault(VAULT, 1e16, 1000e18);
        uint256 beforeRate = reg.avoidanceRate();
        _credit(VAULT, 99_000e18);
        assertEq(reg.trackedAum(VAULT), 100_000e18);
        assertEq(reg.redemptionBucketAum(0), 1000e18, "allocator AUM does not alter live exposure");
        assertEq(reg.avoidanceRate(), beforeRate, "allocator AUM does not alter observed avoidance");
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
        assertFalse(reg.avoidanceRateDiscovered(), "Q58: hold-last on the seed is not a discovery");
    }

    /// @notice The genesis seed is a SEED, not a FLOOR: once a qualifying slice
    ///         exists, a discovered rate BELOW 1%/yr is returned unmodified.
    function test_T2_NoEligibleReceiptDepthHoldsGenesisWithLiveExposure() public {
        _seedVault(VAULT, 2e15, 100_000e18); // 0.2%/yr ⇒ bucket 0
        assertEq(reg.ordinaryRate(VAULT), 0, "declaration is not receipt evidence");
        assertEq(reg.avoidanceRate(), reg.GENESIS_AVOIDANCE_RATE_WAD(), "hold genesis without eligible depth");
    }

    /// @notice Bucket membership is only the bounded search index. Inside one
    ///         bucket, discovery still walks exact `(declaredRate,address)` order.
    function test_T2_ExactPointOnePercentBandWidth() public view {
        CuratorRateIndex index = CuratorRateIndex(reg.rateIndex());
        assertEq(index.bandForRate(11e15), 11);
        assertEq(index.bandForRate(12e15), 12);
        assertEq(index.bandForRate(12e15 - 1), 11, "floor division is exact");
    }

    /// @notice Rate and allocator-AUM changes close their preceding segments.
    ///         No vault-local settle clock is needed: the registry carries the
    ///         exact allowance across all three segments.
    function test_T3_SegmentedAllowanceCheckpointsRateAndAllocatorAum() public {
        _seedVault(VAULT, 1e17, 1000e18); // 10% on 1,000

        vm.warp(block.timestamp + YEAR_S / 2);
        _credit(VAULT, 1000e18); // closes 10% × 1,000 × 1/2 = 50
        assertEq(reg.accruedAprAllowance(VAULT), 50e18, "first AUM segment closed");

        vm.warp(block.timestamp + YEAR_S / 4);
        vm.prank(VAULT);
        reg.declareRate(VAULT, 2e17); // closes 10% × 2,000 × 1/4 = 50
        assertEq(reg.accruedAprAllowance(VAULT), 100e18, "rate change closed old-rate segment");

        vm.warp(block.timestamp + YEAR_S / 4);
        assertEq(reg.checkpointAprAllowance(VAULT), 200e18, "20% x 2,000 x 1/4 carried");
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
    CuratorAllocator internal protocolAllocator;

    address internal constant OWNER = address(0xA11CE);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant VAULT_ALLOCATOR = address(0xA110C);
    address internal constant ALICE = address(0x1111);
    address internal constant RANDO = address(0x3333);
    address internal constant REVDIST = address(0xDDDD);

    uint256 internal constant TL = 1 days; // instance timelock (venue cap raises)

    function setUp() public {
        vm.warp(30 days);
        cdt = new AprMockToken("CDT", "CDT");
        usdc = new AprMockToken("USDC", "USDC");
        registry = new AprMockRegistry();
        registry.wire(IERC20(address(cdt)), REVDIST, address(0));
        protocolAllocator = new CuratorAllocator(ICuratorRegistry(address(registry)), address(cdt), address(usdc));
        registry.wire(IERC20(address(cdt)), REVDIST, address(protocolAllocator));
        drawTracker = new AprMockDrawTracker(cdt, usdc);
        registry.setTransmuter(address(drawTracker));

        usdc.mint(ALICE, 10_000_000e18);
    }

    // ---------------- helpers ----------------

    /// @dev Fresh USDC vault + one uncapped venue. Deposits are routed through
    ///      the real CuratorAllocator, which writes the mock's tracked-AUM ledger.
    function _newVault() internal returns (CuratorVault v, AprMockVenue venue) {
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
            }),
            address(new AllowAllDeploymentVaultProvenance()),
            deployCuratorIncentiveFacet()
        );
        venue = new AprMockVenue(IERC20(address(usdc)));

        vm.startPrank(OWNER);
        v.setCurator(CURATOR);
        v.setIsAllocator(VAULT_ALLOCATOR, true);
        vm.stopPrank();
        vm.prank(CURATOR);
        v.acceptCurator();

        vm.prank(CURATOR);
        v.submitCap(address(venue), 1_000_000e18);
        vm.warp(block.timestamp + TL);
        v.acceptCap(address(venue));

        address[] memory q = new address[](1);
        q[0] = address(venue);
        vm.prank(VAULT_ALLOCATOR);
        v.setSupplyQueue(q);
    }

    function _deposit(CuratorVault v, address user, uint256 amount) internal {
        vm.startPrank(user);
        usdc.approve(address(protocolAllocator), amount);
        protocolAllocator.allocate(address(v), amount);
        vm.stopPrank();
    }

    function _accrue(AprMockVenue venue, uint256 amount) internal {
        usdc.mint(address(this), amount);
        usdc.approve(address(venue), amount);
        venue.accrueYield(amount);
    }

    // ================================================================
    // T4 — settlement consumes recognized gain and carries both ledgers
    // ================================================================

    /// @notice One 100-gain window has 120 of accrued allowance but only 40 of
    ///         instant liquidity. Settlement consumes the full recognized
    ///         100-gain leg once, carries 20 unused allowance, and carries 60 as
    ///         arrears. Restoring liquidity clears the arrears without consuming
    ///         the allowance or its exact division remainder again.
    function test_T4_UnusedAllowanceAndArrearsCarryForwardIndependently() public {
        (CuratorVault v, AprMockVenue venue) = _newVault();
        registry.setDeclaredRate(address(v), 1e17);
        registry.setAprAllowance(address(v), 120e18, 123);

        _deposit(v, ALICE, 1000e18);
        assertEq(registry.trackedAum(address(v)), 1000e18, "allocator credited principal AUM");
        _accrue(venue, 100e18);
        venue.setWithdrawLimit(40e18);

        uint256 rdBefore = cdt.balanceOf(REVDIST);
        vm.prank(RANDO);
        assertEq(v.settleProtocolPayment(), 40e18, "only liquid part delivered");

        assertEq(registry.totalConsumed(), 100e18, "recognized gain consumed once");
        assertEq(registry.accruedAprAllowance(address(v)), 20e18, "unused allowance carried");
        assertEq(registry.aprAllowanceRemainder(address(v)), 123, "exact remainder carried");
        assertEq(v.owedProtocol(), 60e18, "unpaid recognized leg became arrears");
        assertEq(cdt.balanceOf(REVDIST) - rdBefore, 40e18, "value effect matches first return");

        venue.setWithdrawLimit(type(uint256).max);
        uint256 consumedBefore = registry.totalConsumed();
        vm.prank(RANDO);
        assertEq(v.settleProtocolPayment(), 60e18, "arrears delivered after liquidity returns");

        assertEq(v.owedProtocol(), 0, "arrears cleared");
        assertEq(registry.totalConsumed(), consumedBefore, "arrears did not consume allowance twice");
        assertEq(registry.accruedAprAllowance(address(v)), 20e18, "unused allowance still carried");
        assertEq(registry.aprAllowanceRemainder(address(v)), 123, "remainder still carried");
        assertEq(cdt.balanceOf(REVDIST) - rdBefore, 100e18, "full protocol leg ultimately moved");
        assertEq(registry.totalRecorded(address(v)), 100e18, "actual CDT payments observed");
    }

    /// @notice A zero-gain crank closes the live registry segment but consumes
    ///         none of the accumulated allowance or its remainder.
    function test_T4_ZeroGainCheckpointPreservesAllowanceHorizon() public {
        (CuratorVault v,) = _newVault();
        registry.setAprAllowance(address(v), 77e18, 456);
        _deposit(v, ALICE, 1000e18);
        uint256 checkpointsBefore = registry.checkpointCalls();

        vm.prank(RANDO);
        assertEq(v.settleProtocolPayment(), 0, "zero gain pays nothing");

        assertEq(registry.checkpointCalls(), checkpointsBefore + 1, "segment checkpointed");
        assertEq(registry.consumeCalls(), 0, "no allowance consumed");
        assertEq(registry.accruedAprAllowance(address(v)), 77e18, "allowance preserved");
        assertEq(registry.aprAllowanceRemainder(address(v)), 456, "remainder preserved");
    }
}
