// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {ICuratorRegistry} from "../contracts/interfaces/ICuratorRegistry.sol";
import {Mintable, Venue, DrawSeam, RevDistSink} from "./RedemptionEngineIntegration.t.sol";
import {
    MockDeploymentVaultProvenance,
    AllowAllDeploymentVaultProvenance,
    deployCuratorVaultFactory
} from "./mocks/MockDeploymentVaultProvenance.sol";

contract SingleHopFeeToken is ERC20 {
    address public taxedSender;
    uint256 public immutable feeWad;

    constructor(uint256 feeWad_) ERC20("Fee token", "FEE") {
        feeWad = feeWad_;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setTaxedSender(address sender) external {
        taxedSender = sender;
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        if (from != taxedSender) return super.transferFrom(from, to, value);
        _spendAllowance(from, _msgSender(), value);
        uint256 fee = Math.mulDiv(value, feeWad, 1e18);
        if (fee != 0) _transfer(from, address(0xFEE), fee);
        _transfer(from, to, value - fee);
        return true;
    }
}

contract MockCdpAllocatorWire {
    address public curatorAllocator;

    constructor(address allocator_) {
        curatorAllocator = allocator_;
    }
}

// =====================================================================
// CuratorAllocator — the routing ORGAN and the SOLE writer of the registry's
// tracked-AUM ledger (owner ruling T3, closes R15).
//
// The subject here is the LEDGER-vs-MONEY correspondence, so nothing on the
// path is mocked: a real CuratorVaultFactory mints a real CuratorVault over a
// real ERC-4626 venue, and the real CuratorRegistry is wired to a real
// allocator. The only stand-ins are the protocol-EXTERNAL seams (the ERC20s,
// the venue, the Transmuter draw seam, the RevenueDistributor sink) — the same
// boundary test/RedemptionEngineIntegration.t.sol draws, and its fixtures are
// reused rather than re-declared so the two files cannot drift apart.
//
// THE PROPERTY UNDER TEST, stated once: `trackedAum` equals the principal this
// contract routed in minus the principal it routed out, and the two numbers
// move on the same line of the same transaction. Every test below is one way
// of trying to pull them apart.
// =====================================================================

contract CuratorAllocatorTest is Test {
    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    CuratorVaultFactory internal factory;
    CuratorVault internal vault;

    Mintable internal cdt;
    Mintable internal usdc;
    Venue internal venue;
    DrawSeam internal draw;
    RevDistSink internal revdist;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CURATOR = address(0xC0FFEE);
    /// @dev The vault's OWN reallocation role — NOT the protocol organ.
    address internal constant VAULT_ALLOCATOR = address(0xA110C);
    address internal constant ENGINE = address(0xE491E);

    address internal constant MINTER_A = address(0xAAA1);
    address internal constant MINTER_B = address(0xBBB2);

    uint256 internal constant TL = 1 days;
    uint256 internal constant PRINCIPAL = 1000e18;

    function setUp() public {
        vm.warp(30 days);
        cdt = new Mintable("CDT");
        usdc = new Mintable("USDC");
        revdist = new RevDistSink();
        draw = new DrawSeam(cdt, usdc);

        // This suite isolates the allocator ledger. Factory lifecycle/provenance
        // is covered by CuratorVaultFactoryTest, so use an explicit test-only
        // admission seam and keep the allocator's pre-CDP convenience path.
        AllowAllDeploymentVaultProvenance admission = new AllowAllDeploymentVaultProvenance();
        MockDeploymentVaultProvenance primaryAdmission = new MockDeploymentVaultProvenance();
        factory = deployCuratorVaultFactory(address(admission));
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        // Deploy order is load-bearing and is the production order: the
        // allocator needs the registry's ADDRESS (available the instant the
        // constructor returns) and the registry authorizes the allocator at
        // `initialize`. Neither side has a setter, so this is the only order
        // that resolves the mutual reference.
        allocator = new CuratorAllocator(registry, address(cdt), address(usdc));
        vm.startPrank(OWNER);
        registry.initialize(address(revdist), address(primaryAdmission), ENGINE, address(allocator));
        registry.addFactory(address(admission));
        registry.setTransmuter(address(draw));
        registry.setServedAssetDenom(bytes32("USDC"));
        vm.stopPrank();

        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "cvUSDC",
            symbol: "cvUSDC",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(draw),
            revenueDistributor: address(revdist),
            timelock: TL,
            bufferTargetWad: 0
        });
        vault = CuratorVault(factory.createCuratorVault(p, bytes32("alloc")));

        venue = new Venue(IERC20(address(usdc)));
        vm.startPrank(OWNER);
        vault.setCurator(CURATOR);
        vault.setIsAllocator(VAULT_ALLOCATOR, true);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 100_000_000e18);
        vm.warp(block.timestamp + TL);
        vault.acceptCap(address(venue));
        address[] memory q = new address[](1);
        q[0] = address(venue);
        vm.prank(VAULT_ALLOCATOR);
        vault.setSupplyQueue(q);

        registry.list(address(vault));

        usdc.mint(MINTER_A, 10_000_000e18);
        usdc.mint(MINTER_B, 10_000_000e18);
    }

    // ---------------- helpers ----------------

    function _allocate(address who, uint256 amount) internal returns (uint256 shares) {
        vm.startPrank(who);
        usdc.approve(address(allocator), amount);
        shares = allocator.allocate(address(vault), amount);
        vm.stopPrank();
    }

    function _unwind(address who, uint256 shares) internal returns (uint256 assets) {
        vm.prank(who);
        assets = allocator.unwind(address(vault), shares);
    }

    function _assertInvalidWiring(address registry_, address cdt_, address revdist_, bytes32 salt) internal {
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "bad-wire",
            symbol: "bad-wire",
            cdt: cdt_,
            registry: registry_,
            drawTracker: address(draw),
            revenueDistributor: revdist_,
            timelock: TL,
            bufferTargetWad: 0
        });
        CuratorVault bad = CuratorVault(factory.createCuratorVault(p, salt));
        registry.list(address(bad));
        uint256 beforeBalance = usdc.balanceOf(MINTER_A);
        vm.startPrank(MINTER_A);
        usdc.approve(address(allocator), PRINCIPAL);
        vm.expectRevert(abi.encodeWithSelector(CuratorAllocator.InvalidVaultWiring.selector, address(bad)));
        allocator.allocate(address(bad), PRINCIPAL);
        vm.stopPrank();
        assertEq(usdc.balanceOf(MINTER_A), beforeBalance, "admission pulled no user funds");
        assertEq(registry.trackedAum(address(bad)), 0, "admission credited no AUM");
    }

    function test_Allocate_RejectsVaultWithForeignRegistryBeforeTransfer() public {
        _assertInvalidWiring(address(0xBEEF), address(cdt), address(revdist), bytes32("bad-reg"));
    }

    function test_Allocate_RejectsVaultWithForeignCdtBeforeTransfer() public {
        _assertInvalidWiring(address(registry), address(usdc), address(revdist), bytes32("bad-cdt"));
    }

    function test_Allocate_RejectsVaultWithForeignRevenueDistributorBeforeTransfer() public {
        _assertInvalidWiring(address(registry), address(cdt), address(0xBEEF), bytes32("bad-rev"));
    }

    function test_Allocate_RejectsVaultWithNonCanonicalDrawTrackerBeforeTransfer() public {
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "bad tracker",
            symbol: "bad-tracker",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(0xBAD7A),
            revenueDistributor: address(revdist),
            timelock: TL,
            bufferTargetWad: 0
        });
        CuratorVault bad = CuratorVault(factory.createCuratorVault(p, bytes32("bad-tracker")));
        registry.list(address(bad));

        uint256 beforeBalance = usdc.balanceOf(MINTER_A);
        vm.startPrank(MINTER_A);
        usdc.approve(address(allocator), PRINCIPAL);
        vm.expectRevert(abi.encodeWithSelector(CuratorAllocator.InvalidVaultWiring.selector, address(bad)));
        allocator.allocate(address(bad), PRINCIPAL);
        vm.stopPrank();
        assertEq(usdc.balanceOf(MINTER_A), beforeBalance, "admission pulled user funds");
        assertEq(registry.trackedAum(address(bad)), 0, "admission credited AUM");
    }

    /// @dev Book venue profit without routing anything: a donation the venue
    ///      marks as its own. This is the P&L that must reach the MINTER and
    ///      must NOT reach the LEDGER.
    function _accrueVenueYield(uint256 amount) internal {
        usdc.mint(address(this), amount);
        usdc.approve(address(venue), amount);
        venue.accrueYield(amount);
    }

    // ================================================================
    // allocate — the credit is the money, and only the money
    // ================================================================

    /// @notice `allocate` credits EXACTLY what it routed. Not the vault's
    ///         resulting `totalAssets()`, not the shares it received priced back
    ///         into assets — the ERC-20 amount that actually landed here. The
    ///         whole organ rule reduces to this line.
    function test_Allocate_CreditsExactlyTheRoutedAmount() public {
        uint256 aBefore = usdc.balanceOf(MINTER_A);

        uint256 shares = _allocate(MINTER_A, PRINCIPAL);

        assertGt(shares, 0, "allocation minted shares");
        assertEq(usdc.balanceOf(MINTER_A), aBefore - PRINCIPAL, "minter paid the principal");

        assertEq(registry.trackedAum(address(vault)), PRINCIPAL, "credited exactly the routed amount");
        assertEq(registry.trackedInflow(address(vault)), PRINCIPAL, "gross inflow == routed");
        assertEq(registry.trackedOutflow(address(vault)), 0, "nothing routed out");
        assertEq(
            registry.rateDenominator(address(vault)), PRINCIPAL, "the published denominator seam agrees with the ledger"
        );

        // The organ books the claim while the user owns the nontransferable shares.
        assertEq(vault.balanceOf(MINTER_A), shares, "user owns the shares");
        assertEq(allocator.shareOf(MINTER_A, address(vault)), shares, "claim booked");
        assertEq(allocator.totalShareOf(address(vault)), shares, "aggregate agrees");
        assertEq(allocator.principalOf(MINTER_A, address(vault)), PRINCIPAL, "principal booked");
    }

    function test_Allocate_CreditsActualReceivedWhenInputTokenChargesFee() public {
        SingleHopFeeToken feeAsset = new SingleHopFeeToken(0.1e18);
        AllowAllDeploymentVaultProvenance localAdmission = new AllowAllDeploymentVaultProvenance();
        MockDeploymentVaultProvenance localPrimaryAdmission = new MockDeploymentVaultProvenance();
        CuratorVaultFactory localFactory = deployCuratorVaultFactory(address(localAdmission));
        CuratorRegistry localRegistry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        CuratorAllocator localAllocator = new CuratorAllocator(localRegistry, address(cdt), address(feeAsset));
        vm.prank(OWNER);
        localRegistry.initialize(address(revdist), address(localPrimaryAdmission), ENGINE, address(localAllocator));
        vm.prank(OWNER);
        localRegistry.addFactory(address(localAdmission));
        vm.prank(OWNER);
        localRegistry.setTransmuter(address(draw));
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(feeAsset),
            name: "fee vault",
            symbol: "fee-vault",
            cdt: address(cdt),
            registry: address(localRegistry),
            drawTracker: address(draw),
            revenueDistributor: address(revdist),
            timelock: TL,
            bufferTargetWad: 0
        });
        CuratorVault feeVault = CuratorVault(localFactory.createCuratorVault(p, bytes32("actual-received")));
        localRegistry.list(address(feeVault));

        feeAsset.mint(MINTER_A, PRINCIPAL);
        feeAsset.setTaxedSender(MINTER_A);
        vm.startPrank(MINTER_A);
        feeAsset.approve(address(localAllocator), PRINCIPAL);
        localAllocator.allocate(address(feeVault), PRINCIPAL);
        vm.stopPrank();

        uint256 received = PRINCIPAL * 9 / 10;
        assertEq(localAllocator.principalOf(MINTER_A, address(feeVault)), received);
        assertEq(localRegistry.trackedAum(address(feeVault)), received);
        assertEq(feeVault.convertToAssets(feeVault.balanceOf(MINTER_A)), received);
    }

    /// @notice The ledger sums routed principal across minters — the registry
    ///         tracks the VAULT, the allocator tracks WHO.
    function test_Allocate_TwoMintersSumIntoOneVaultLedger() public {
        _allocate(MINTER_A, PRINCIPAL);
        _allocate(MINTER_B, 400e18);

        assertEq(registry.trackedAum(address(vault)), PRINCIPAL + 400e18, "ledger is the sum");
        assertEq(allocator.principalOf(MINTER_A, address(vault)), PRINCIPAL, "A's book");
        assertEq(allocator.principalOf(MINTER_B, address(vault)), 400e18, "B's book");
        assertEq(
            allocator.totalShareOf(address(vault)),
            vault.balanceOf(MINTER_A) + vault.balanceOf(MINTER_B),
            "aggregate share book matches user-owned shares"
        );
    }

    function test_Allocate_ExactBaseCapSucceeds() public {
        uint256 cap = registry.aumCap(address(vault));
        _allocate(MINTER_A, cap);

        assertEq(registry.trackedAum(address(vault)), cap, "exact cap credited");
        assertEq(registry.trackedInflow(address(vault)), cap, "exact cap inflow");
        assertEq(allocator.principalOf(MINTER_A, address(vault)), cap, "exact cap principal");
        assertGt(vault.balanceOf(MINTER_A), 0, "exact cap shares minted");
    }

    function test_Allocate_CapPlusOneRollsBackEveryBookAndTokenMove() public {
        uint256 cap = registry.aumCap(address(vault));
        uint256 amount = cap + 1;
        uint256 userBalance = usdc.balanceOf(MINTER_A);
        uint256 vaultAssets = vault.totalAssets();
        uint256 vaultSupply = vault.totalSupply();

        vm.startPrank(MINTER_A);
        usdc.approve(address(allocator), amount);
        vm.expectRevert(abi.encodeWithSelector(CuratorRegistry.AumExceedsCap.selector, amount, cap));
        allocator.allocate(address(vault), amount);
        vm.stopPrank();

        assertEq(usdc.balanceOf(MINTER_A), userBalance, "user token rollback");
        assertEq(vault.totalAssets(), vaultAssets, "vault assets rollback");
        assertEq(vault.totalSupply(), vaultSupply, "vault shares rollback");
        assertEq(vault.balanceOf(MINTER_A), 0, "user shares rollback");
        assertEq(allocator.shareOf(MINTER_A, address(vault)), 0, "allocator shares rollback");
        assertEq(allocator.principalOf(MINTER_A, address(vault)), 0, "principal rollback");
        assertEq(allocator.totalShareOf(address(vault)), 0, "aggregate shares rollback");
        assertEq(registry.trackedAum(address(vault)), 0, "AUM rollback");
        assertEq(registry.trackedInflow(address(vault)), 0, "inflow rollback");
    }

    function test_Allocate_BondExpandsIncrementalCapacity() public {
        uint256 bond = 1000e18;
        cdt.mint(MINTER_A, bond);
        vm.startPrank(MINTER_A);
        cdt.approve(address(registry), bond);
        registry.postBond(address(vault), bond);
        vm.stopPrank();

        uint256 expandedCap = registry.aumCap(address(vault));
        assertEq(expandedCap, registry.BASE_CAP() + 5000e18, "ramp-zero bonded cap");
        _allocate(MINTER_A, expandedCap);
        assertEq(registry.trackedAum(address(vault)), expandedCap, "bonded capacity credited");
    }

    function test_Allocate_RejectsUnlistedVault() public {
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "cvUSDC2",
            symbol: "cvUSDC2",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(draw),
            revenueDistributor: address(revdist),
            timelock: TL,
            bufferTargetWad: 0
        });
        CuratorVault unlisted = CuratorVault(factory.createCuratorVault(p, bytes32("nope")));

        vm.startPrank(MINTER_A);
        usdc.approve(address(allocator), PRINCIPAL);
        vm.expectRevert(abi.encodeWithSelector(CuratorAllocator.VaultNotListed.selector, address(unlisted)));
        allocator.allocate(address(unlisted), PRINCIPAL);
        vm.stopPrank();
    }

    function test_Allocate_RejectsFactoryVaultWithNonCanonicalAssetBeforeTransfer() public {
        Mintable fake = new Mintable("FAKE");
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(fake),
            name: "fake",
            symbol: "fake",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(draw),
            revenueDistributor: address(revdist),
            timelock: TL,
            bufferTargetWad: 0
        });
        CuratorVault fakeVault = CuratorVault(factory.createCuratorVault(p, bytes32("fake-asset")));
        registry.list(address(fakeVault));
        fake.mint(MINTER_A, PRINCIPAL);
        vm.startPrank(MINTER_A);
        fake.approve(address(allocator), PRINCIPAL);
        vm.expectRevert(abi.encodeWithSelector(CuratorAllocator.UnsupportedAsset.selector, address(fake)));
        allocator.allocate(address(fakeVault), PRINCIPAL);
        vm.stopPrank();
        assertEq(fake.balanceOf(MINTER_A), PRINCIPAL);
        assertEq(registry.trackedAum(address(fakeVault)), 0);
    }

    function test_Allocate_RejectsZeroAmount() public {
        vm.prank(MINTER_A);
        vm.expectRevert(CuratorAllocator.ZeroAmount.selector);
        allocator.allocate(address(vault), 0);
    }

    // ================================================================
    // unwind — the debit is PRINCIPAL, pro-rata, rounded toward the charge side
    // ================================================================

    /// @notice A partial unwind debits the caller's routed principal pro-rata
    ///         over the caller's OWN book, rounded up. The ceiling direction is
    ///         asserted explicitly: leaving fractional principal behind after
    ///         its shares burn would preserve unbacked redemption/APR weight.
    function test_Unwind_DebitsPrincipalProRata() public {
        _allocate(MINTER_A, PRINCIPAL);
        usdc.mint(address(this), 1e18);
        usdc.approve(address(venue), 1e18);
        venue.accrueYield(1e18);
        _allocate(MINTER_A, 1e18);

        uint256 shares = allocator.shareOf(MINTER_A, address(vault));
        uint256 principal = allocator.principalOf(MINTER_A, address(vault));
        uint256 sharesToBurn = shares / 3;
        if (mulmod(principal, sharesToBurn, shares) == 0) sharesToBurn++;
        uint256 floorDebit = Math.mulDiv(principal, sharesToBurn, shares);
        uint256 expectedDebit = Math.mulDiv(principal, sharesToBurn, shares, Math.Rounding.Ceil);

        _unwind(MINTER_A, sharesToBurn);

        uint256 debited = principal - allocator.principalOf(MINTER_A, address(vault));

        assertGt(expectedDebit, floorDebit, "precondition: exercise must distinguish ceil from floor");
        assertEq(debited, expectedDebit, "pro-rata debit must round toward the charge side");

        assertEq(registry.trackedAum(address(vault)), principal - debited, "ledger followed the debit");
        assertEq(registry.trackedOutflow(address(vault)), debited, "gross outflow == debited");
        assertEq(
            registry.trackedAum(address(vault)),
            allocator.principalOf(MINTER_A, address(vault)),
            "ledger mirrors the organ's principal book exactly"
        );

        // Shares moved with the principal.
        assertEq(allocator.shareOf(MINTER_A, address(vault)), shares - sharesToBurn, "claim reduced");
        assertEq(allocator.totalShareOf(address(vault)), shares - sharesToBurn, "aggregate reduced");
        assertEq(vault.balanceOf(MINTER_A), shares - sharesToBurn, "user shares reduced");
    }

    function test_DirectUserRedeem_AtomicallyDebitsAllocatorAndRegistry() public {
        uint256 shares = _allocate(MINTER_A, PRINCIPAL);
        vm.prank(MINTER_A);
        vault.redeem(shares / 4, MINTER_A, MINTER_A);

        assertEq(vault.balanceOf(MINTER_A), shares - shares / 4);
        assertEq(allocator.shareOf(MINTER_A, address(vault)), shares - shares / 4);
        assertEq(allocator.principalOf(MINTER_A, address(vault)), 750e18);
        assertEq(registry.trackedAum(address(vault)), 750e18);
        assertTrue(registry.rankDirty(address(vault)));
        registry.pokeRank(address(vault));
        assertFalse(registry.rankDirty(address(vault)));
    }

    function test_ZeroWithdrawAndRedeemRemainNoOps() public {
        uint256 shares = _allocate(MINTER_A, PRINCIPAL);
        vm.startPrank(MINTER_A);
        vault.withdraw(0, MINTER_A, MINTER_A);
        vault.redeem(0, MINTER_A, MINTER_A);
        vm.stopPrank();
        assertEq(vault.balanceOf(MINTER_A), shares);
        assertEq(allocator.principalOf(MINTER_A, address(vault)), PRINCIPAL);
        assertEq(registry.trackedAum(address(vault)), PRINCIPAL);
    }

    /// @notice A full share exit retires the full principal claim exactly.
    ///         Exit value is telemetry; using it as the debit basis strands
    ///         phantom AUM after loss and keeps redemption/APR weight alive
    ///         without any shares or capital behind it.
    function test_Unwind_FullExitSettlesClaimAndLeavesOnlyDust() public {
        uint256 shares = _allocate(MINTER_A, PRINCIPAL);

        // Three awkward partial exits first, so the floor-dust is real.
        _unwind(MINTER_A, shares / 3);
        _unwind(MINTER_A, shares / 7);
        _unwind(MINTER_A, shares / 11);
        assertGt(registry.trackedAum(address(vault)), 0, "precondition: principal still routed");

        _unwind(MINTER_A, allocator.shareOf(MINTER_A, address(vault)));

        // The share claim settles EXACTLY — there is nothing left to redeem.
        assertEq(allocator.shareOf(MINTER_A, address(vault)), 0, "no claim left");
        assertEq(allocator.totalShareOf(address(vault)), 0, "no aggregate left");

        uint256 residue = registry.trackedAum(address(vault));
        assertEq(residue, 0, "full exit must clear tracked AUM");
        assertEq(allocator.principalOf(MINTER_A, address(vault)), 0, "full exit must clear principal");
        assertEq(
            registry.trackedInflow(address(vault)) - registry.trackedOutflow(address(vault)),
            residue,
            "gross legs reconcile to the residue"
        );

        assertEq(registry.rateDenominator(address(vault)), 0, "empty vault has no APR denominator");
        assertEq(registry.declaredRate(address(vault)), 0, "no APR declared, so rate 0");
        assertEq(registry.bucketOf(address(vault)), 0, "undeclared vault sits in bucket 0");
    }

    /// @notice THE asymmetry that makes the ledger a ledger. A profitable exit
    ///         pays the minter MORE than they routed in, and debits the registry
    ///         EXACTLY what they routed in — never a wei more. Debiting the
    ///         marked exit value instead would let venue yield subtract capital
    ///         that was never added, driving `trackedAum` below the principal
    ///         actually routed: the R15 direction, entered through the credit
    ///         side rather than the mark side, and with a venue mark back on the
    ///         rate path through the redeem quote.
    function test_Unwind_ProfitableExitDebitsPrincipalNotProceeds() public {
        uint256 shares = _allocate(MINTER_A, PRINCIPAL);

        // The venue earns. NAV rises; nothing was routed.
        _accrueVenueYield(300e18);
        assertGt(vault.totalAssets(), PRINCIPAL, "precondition: the book is in profit");
        assertEq(registry.trackedAum(address(vault)), PRINCIPAL, "yield is a mark, not a flow");

        uint256 before = usdc.balanceOf(MINTER_A);
        uint256 assets = _unwind(MINTER_A, shares);

        // The minter takes the profit.
        assertGt(assets, PRINCIPAL, "profitable exit paid out more than principal");
        assertEq(usdc.balanceOf(MINTER_A) - before, assets, "proceeds forwarded to the minter");

        // The ledger takes only the principal.
        assertEq(
            registry.trackedOutflow(address(vault)), PRINCIPAL, "debited routed principal, NOT the marked proceeds"
        );
        assertEq(registry.trackedAum(address(vault)), 0, "ledger back to zero, not below it");
        assertLe(
            registry.trackedOutflow(address(vault)),
            registry.trackedInflow(address(vault)),
            "a profitable exit can never subtract more than was ever added"
        );
    }

    /// @notice Venue ILLIQUIDITY does not desynchronize the ledger. Lending
    ///         moves no principal in or out, so it must not touch tracked AUM at
    ///         all; a partial exit taken under illiquidity must still debit
    ///         exactly the pro-rata principal and leave the registry mirroring
    ///         the organ's book. This is the shape the redemption slash path
    ///         depends on — the shortfall it slashes for has to be REAL
    ///         illiquidity measured against a denominator illiquidity cannot
    ///         move.
    function test_Unwind_IlliquidVenueDoesNotDesyncTheLedger() public {
        uint256 shares = _allocate(MINTER_A, PRINCIPAL);

        // The venue lends out a third — instant liquidity drops but NAV holds.
        venue.lend(300e18);
        assertEq(registry.trackedAum(address(vault)), PRINCIPAL, "lending moved no principal");

        uint256 exitable = vault.maxWithdraw(MINTER_A);
        assertLt(exitable, PRINCIPAL, "precondition: the position is not fully liquid");

        // Exit 60% — inside the surviving liquidity, so this is an honest exit
        // under utilization rather than a forced failure.
        uint256 partShares = (shares * 6) / 10;
        assertGe(exitable, vault.previewRedeem(partShares), "planned exit is liquid");
        _unwind(MINTER_A, partShares);
        uint256 debited = PRINCIPAL - allocator.principalOf(MINTER_A, address(vault));
        assertGt(debited, 0, "partial exit debited principal");
        assertLe(debited, (PRINCIPAL * 6) / 10, "debit is the floored pro-rata share");
        assertEq(
            registry.trackedAum(address(vault)),
            allocator.principalOf(MINTER_A, address(vault)),
            "ledger still mirrors the organ's book under illiquidity"
        );
        assertLe(
            registry.trackedOutflow(address(vault)),
            registry.trackedInflow(address(vault)),
            "outflow never exceeds inflow"
        );
    }

    // ================================================================
    // unwind — claim boundaries
    // ================================================================

    /// @notice A caller cannot unwind shares it does not have. This is the
    ///         guard that makes `shareOf` a real claim book rather than a hint:
    ///         MINTER_B has a live position in the same vault, so the shares
    ///         genuinely EXIST and MINTER_B genuinely owns them — the
    ///         revert has to come from the per-minter book, not from a balance
    ///         check that would happen to pass.
    function test_Unwind_RevertsWhenCallerLacksTheShares() public {
        uint256 bShares = _allocate(MINTER_B, PRINCIPAL);
        assertEq(vault.balanceOf(MINTER_B), bShares, "the minter owns these shares");

        vm.prank(MINTER_A);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorAllocator.InsufficientShares.selector, address(vault), 0, bShares)
        );
        allocator.unwind(address(vault), bShares);

        // B's position is untouched, and so is the ledger.
        assertEq(allocator.shareOf(MINTER_B, address(vault)), bShares, "B's claim intact");
        assertEq(registry.trackedAum(address(vault)), PRINCIPAL, "ledger untouched");
    }

    /// @notice Over-unwinding your OWN position fails the same way — the book is
    ///         checked against the caller's balance, not merely against zero.
    function test_Unwind_RevertsOnOverUnwindOfOwnPosition() public {
        uint256 shares = _allocate(MINTER_A, PRINCIPAL);

        vm.prank(MINTER_A);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorAllocator.InsufficientShares.selector, address(vault), shares, shares + 1)
        );
        allocator.unwind(address(vault), shares + 1);
    }

    function test_Unwind_RejectsZeroShares() public {
        _allocate(MINTER_A, PRINCIPAL);
        vm.prank(MINTER_A);
        vm.expectRevert(CuratorAllocator.ZeroAmount.selector);
        allocator.unwind(address(vault), 0);
    }

    // ================================================================
    // wiring
    // ================================================================

    /// @notice The organ points at exactly one registry, immutably, and that
    ///         registry authorizes exactly this organ. A settable registry here
    ///         would be a back door into the ledger, since the registry
    ///         authorizes on `msg.sender == curatorAllocator`.
    function test_Wiring_IsMutualAndImmutable() public view {
        assertEq(address(allocator.registry()), address(registry), "organ -> registry");
        assertEq(registry.curatorAllocator(), address(allocator), "registry -> organ");
    }

    function test_Constructor_RejectsZeroRegistry() public {
        vm.expectRevert(CuratorAllocator.ZeroAddress.selector);
        new CuratorAllocator(ICuratorRegistry(address(0)), address(cdt), address(usdc));
    }

    function test_SetCdp_RequiresExactReciprocalAllocatorWire() public {
        MockCdpAllocatorWire unwired = new MockCdpAllocatorWire(address(0));
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorAllocator.InvalidCdpWiring.selector, address(unwired), address(0))
        );
        allocator.setCdp(address(unwired));

        MockCdpAllocatorWire foreign = new MockCdpAllocatorWire(address(0xBAD));
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(CuratorAllocator.InvalidCdpWiring.selector, address(foreign), address(0xBAD))
        );
        allocator.setCdp(address(foreign));

        MockCdpAllocatorWire exact = new MockCdpAllocatorWire(address(allocator));
        vm.prank(OWNER);
        allocator.setCdp(address(exact));
        assertEq(allocator.cdp(), address(exact), "exact reciprocal wire rejected");

        vm.prank(OWNER);
        vm.expectRevert(CuratorAllocator.CdpAlreadyWired.selector);
        allocator.setCdp(address(exact));
    }
}
