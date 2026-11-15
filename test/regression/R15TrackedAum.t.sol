// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {CuratorRegistry} from "../../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../../contracts/CuratorAllocator.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {CuratorVaultFactory} from "../../contracts/CuratorVaultFactory.sol";
import {RedemptionEngine} from "../../contracts/RedemptionEngine.sol";
import {Mintable, DrawSeam, RevDistSink} from "../RedemptionEngineIntegration.t.sol";
import {
    AllowAllCuratorVaultAdmission,
    AllowAllDeploymentVaultProvenance,
    deployCuratorVaultFactory
} from "../mocks/MockDeploymentVaultProvenance.sol";

/// @dev Historical R15 detector adapted after owner ruling T1 deleted the
///      trailing-payment rank. It now proves venue marks and payment records
///      cannot rewrite the canonical declared-APR rank or tracked-AUM flow.
///
///      Venue with a WRITE-DOWN knob. The sibling `Venue` in
///      RedemptionEngineIntegration.t.sol can only lend (liquidity down, NAV
///      flat) or accrue (NAV up); R15 is about NAV going DOWN, so this one adds
///      `markDown`. Everything else is the same honest 4626 shape.
///
///      This models the ONLY thing an attacker actually needs: a venue whose
///      `convertToAssets` they control. A curator chooses their own venues, so
///      this is not an exotic assumption — it is the normal case.
contract MarkableVenue is ERC20 {
    IERC20 public immutable underlying;
    uint256 public lentOut;
    uint256 public writeDown;

    constructor(IERC20 u) ERC20("venue", "venue") {
        underlying = u;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        uint256 gross = underlying.balanceOf(address(this)) + lentOut;
        return gross > writeDown ? gross - writeDown : 0;
    }

    /// @notice Mark the venue's book DOWN by `amount` without moving a token.
    ///         A hostile or simply broken venue; the vault cannot tell which.
    function markDown(uint256 amount) external {
        writeDown += amount;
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
        shares = convertToShares(assets);
        underlying.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, shares);
    }

    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares) {
        uint256 ta = totalAssets();
        shares = totalSupply() == 0 || ta == 0 ? assets : (assets * totalSupply() + ta - 1) / ta;
        if (shares > balanceOf(owner)) shares = balanceOf(owner);
        _burn(owner, shares);
        underlying.transfer(receiver, assets);
    }

    function accrueYield(uint256 amount) external {
        underlying.transferFrom(msg.sender, address(this), amount);
    }
}

/// @title  R15 — the ranking denominator must not be drivable toward zero
/// @notice INSTANCE REGRESSION for defect R15 (bug-to-hardening artifact 1 of 3;
///         the class detector is `test/invariants/CuratorRegistryInvariants.t.sol`
///         `invariant_rate_denominator_never_below_net_tracked_inflow` and
///         friends). Owner ruling T3: AUM is protocol-TRACKED, never
///         self-reported.
///
///         THE DEFECT. `realizedRate = trailing settled payments ÷ reportedAum`,
///         and `reportedAum` was whatever `CuratorVault._syncAum()` pushed —
///         namely `totalAssets()`, which sums `convertToAssets` over
///         CURATOR-CHOSEN venues. Drive that toward zero and the rate goes
///         toward infinity. The rate sets `bucketOf`, and `bucketOf` IS the
///         redemption ladder rung: the RedemptionEngine walks ASCENDING from the
///         lowest-paying bucket, so the TOP bucket is redeemed LAST. A vault
///         could therefore buy permanent redemption immunity by marking its own
///         venue down — paying nothing for the privilege.
///
///         This is the `assets ÷ shares` primitive with an attacker-controlled
///         denominator: dTRINITY (2026-03, Aave `liquidityIndex` inflated
///         6.2-million-fold and permanently), Cream/yUSD ($130M), Resupply
///         ($9.8M), Morpho PT-reUSD ($36.4M), Makina (2026-01).
///
///         The tests below assert ONLY against surface that exists on both sides
///         of the fix (`realizedRate`, `bucketOf`, `MAX_BUCKET_INDEX`) —
///         deliberately, so they genuinely FAIL against the pre-fix contracts
///         rather than failing to build.
///
///         CAPITAL IS ROUTED THROUGH THE ORGAN, NOT DEPOSITED DIRECTLY. Tracked
///         AUM is now written only by `CuratorAllocator`, so a bare
///         `vault.deposit()` credits NOTHING and every test here would trivially
///         run against a zero denominator — i.e. would stop testing R15 at all.
///         The funding path is therefore `allocator.allocate(vault, amount)`,
///         which is the real production path and still routes through the same
///         `CuratorVault._deposit` into the same curator-chosen venue. The
///         attacker's capability is unchanged: they still control
///         `convertToAssets` on their own venue. What changed is that the number
///         they control no longer reaches the ledger.
contract R15TrackedAumTest is Test {
    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    RedemptionEngine internal engine;
    CuratorVaultFactory internal factory;
    CuratorVault internal vault;

    Mintable internal cdt;
    Mintable internal usdc;
    MarkableVenue internal venue;
    DrawSeam internal draw;
    RevDistSink internal revdist;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CURATOR = address(0xC0FFEE);
    /// @dev The vault's OWN MetaMorpho-style reallocation role (`setIsAllocator`
    ///      / `setSupplyQueue`). Renamed from `ALLOCATOR` to keep it visibly
    ///      distinct from the `CuratorAllocator` protocol organ above — the two
    ///      are unrelated, and conflating them is exactly the confusion the
    ///      organ's NatSpec warns about.
    address internal constant VAULT_ALLOCATOR = address(0xA110C);
    address internal constant BONDER = address(0xB0FDE);
    address internal constant DEPOSITOR = address(0xD3903);

    uint256 internal constant TL = 1 days;
    uint256 internal constant BOND = 200_000e18;
    uint256 internal constant PRINCIPAL = 1_000_000e18;
    uint256 internal constant DECLARED_RATE_WAD = 1e17; // 10%

    function setUp() public {
        vm.warp(30 days);
        cdt = new Mintable("CDT");
        usdc = new Mintable("USDC");
        revdist = new RevDistSink();
        draw = new DrawSeam(cdt, usdc);

        factory = deployCuratorVaultFactory(address(new AllowAllDeploymentVaultProvenance()));
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        engine = new RedemptionEngine(address(registry), address(cdt), address(usdc), address(usdc));
        // T3/R15: the tracked-AUM ledger's SOLE writer. Deploy order is
        // registry -> allocator -> initialize; the allocator only needs the
        // registry's address, which exists as soon as its constructor returns.
        allocator = new CuratorAllocator(registry, address(cdt), address(usdc));
        vm.startPrank(OWNER);
        registry.initialize(
            address(revdist), address(new AllowAllCuratorVaultAdmission()), address(engine), address(allocator)
        );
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
        vault = CuratorVault(factory.createCuratorVault(p, bytes32("r15")));

        venue = new MarkableVenue(IERC20(address(usdc)));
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
        cdt.mint(BONDER, BOND);
        vm.startPrank(BONDER);
        cdt.approve(address(registry), BOND);
        registry.postBond(address(vault), BOND);
        vm.stopPrank();

        usdc.mint(DEPOSITOR, 10_000_000e18);
    }

    /// @dev Route `amount` into the vault THROUGH THE ORGAN — the only path that
    ///      earns tracked AUM. The predecessor helper called
    ///      `vault.deposit(amount, DEPOSITOR)` directly, which today lands the
    ///      capital in the venue but credits the ledger NOTHING, leaving every
    ///      test below dividing by zero and asserting nothing.
    ///
    ///      The vault mints nontransferable shares to DEPOSITOR; the allocator
    ///      mirrors those shares and routed principal in its own books.
    function _allocate(uint256 amount) internal {
        vm.startPrank(DEPOSITOR);
        usdc.approve(address(allocator), amount);
        allocator.allocate(address(vault), amount);
        vm.stopPrank();
    }

    /// @dev Declare the canonical rank key. Payment history is deliberately
    ///      absent from this helper because T1 deleted it from ranking.
    function _declareHonestRate() internal {
        vm.prank(address(vault));
        registry.declareRate(address(vault), DECLARED_RATE_WAD);
    }

    // =================================================================
    // R15-1 — a venue write-down must not move the vault up the ladder
    // =================================================================

    /// @notice The direct R15 repro. A vault with a real 1M book and a declared
    ///         APR sits in a low bucket. It then marks its own venue
    ///         down 99.99% — moving no tokens, paying nothing, harming only its
    ///         own depositors' NAV — and re-syncs by making a dust deposit.
    ///
    ///         PRE-FIX: `reportedAum` follows `totalAssets()` down to ~0, the
    ///         `denom == 0 ⇒ denom = 1` clamp took over, `realizedRate` blew up
    ///         and `bucketOf` pins at `MAX_BUCKET_INDEX` — the TOP of the ladder,
    ///         redeemed LAST, bought for free.
    ///
    ///         POST-FIX: declared APR is the canonical rank key and tracked AUM
    ///         is flow-accumulated by the ALLOCATOR from routed principal. AUM
    ///         weights redemption and APR allowance but cannot rewrite rank.
    ///         Note the dust re-sync below
    ///         goes through the organ too — the point is that even a fresh money
    ///         path taken AFTER the write-down cannot import the mark, because
    ///         what it credits is the ERC-20 the allocator just pulled, not
    ///         anything the venue says the book is worth.
    function test_R15_VenueMarkdownCannotBuyTopOfLadder() public {
        _allocate(PRINCIPAL);
        _declareHonestRate();

        uint256 honestRate = registry.declaredRate(address(vault));
        uint256 honestBucket = registry.bucketOf(address(vault));
        assertEq(honestRate, DECLARED_RATE_WAD, "precondition: declared APR is canonical");
        assertLt(honestBucket, registry.MAX_BUCKET_INDEX(), "precondition: honest vault is not at the top");

        // The attack: mark the venue down to ~0.01% of book. No token moves.
        uint256 book = venue.totalAssets();
        venue.markDown((book * 9999) / 10_000);

        // Re-sync the registry through a normal money path (a dust allocation).
        _allocate(1e18);

        assertLe(
            registry.bucketOf(address(vault)),
            honestBucket,
            "R15: a venue write-down moved the vault UP the redemption ladder"
        );
        assertLt(
            registry.bucketOf(address(vault)),
            registry.MAX_BUCKET_INDEX(),
            "R15: vault bought the TOP of the ladder (redeemed last) by marking its venue down"
        );
        assertLe(registry.declaredRate(address(vault)), honestRate, "R15: venue mark changed the declared rank key");
        assertEq(registry.trackedAum(address(vault)), PRINCIPAL + 1e18, "ledger records flows only");
    }

    // =================================================================
    // R15-2 — exiting the capital must not manufacture a rate
    // =================================================================

    /// @notice The slower historical route to the same place, using only honest
    ///         operations, was a trailing payment numerator divided by spot AUM.
    ///         T1 deletes that mixed-horizon ratio: exiting capital can reduce
    ///         redemption weight and future APR allowance, but cannot alter the
    ///         already-declared rank key.
    ///
    ///         WHAT HOLDS THE LINE NOW. The 30-day AUM high-water that used to
    ///         floor the denominator was deleted with the organ rework, so the
    ///         defense here is the R15 INVERSION plus declared-rate ranking: a
    ///         full exit debits at most pro-rata principal and actual returned
    ///         value, while the queue key stays exactly the declaration.
    function test_R15_ExitCannotManufactureRate() public {
        _allocate(PRINCIPAL);
        _declareHonestRate();

        uint256 honestRate = registry.declaredRate(address(vault));
        uint256 honestBucket = registry.bucketOf(address(vault));
        assertEq(honestRate, DECLARED_RATE_WAD, "precondition: declared APR is canonical");
        assertLt(honestBucket, registry.MAX_BUCKET_INDEX(), "precondition: honest vault is not at the top");

        // Pull the capital back out. Entirely legitimate — that is the point.
        // DEPOSITOR owns the nontransferable vault shares; the allocator mirrors
        // the claim in its `shareOf` book. Unwinding the WHOLE claim is the faithful translation of
        // the predecessor's `withdraw(maxWithdraw(DEPOSITOR))`: this vault's
        // book is fully liquid (no `lentOut`, zero buffer target), so max
        // withdrawable IS the whole position.
        uint256 out = vault.maxWithdraw(DEPOSITOR);
        assertGt(out, PRINCIPAL / 2, "precondition: most of the book must be withdrawable");
        uint256 claim = allocator.shareOf(DEPOSITOR, address(vault));
        vm.prank(DEPOSITOR);
        allocator.unwind(address(vault), claim);

        assertLe(
            registry.bucketOf(address(vault)),
            honestBucket,
            "R15: withdrawing capital moved the vault UP the redemption ladder"
        );
        assertLe(registry.declaredRate(address(vault)), honestRate, "R15: exit changed the declared rank key");
    }

    // =================================================================
    // R15-3 — actual payments cannot manufacture rank
    // =================================================================

    /// @notice T1 class detector: an arbitrarily large actual payment remains
    ///         observability only. With no declaration, it cannot create a
    ///         nonzero queue key even when tracked AUM is zero.
    function test_R15_RecordPaymentCannotManufactureRank() public {
        vm.prank(address(vault));
        registry.recordPayment(address(vault), 1000e18);

        assertEq(registry.bucketOf(address(vault)), 0, "R15: payment history manufactured a declared-rate bucket");
        assertEq(registry.declaredRate(address(vault)), 0, "R15: payment history manufactured a declared rate");
        assertEq(registry.totalPayments(address(vault)), 1000e18, "actual payment still observable");
    }
}
