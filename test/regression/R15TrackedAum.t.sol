// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {CuratorRegistry} from "../../contracts/CuratorRegistry.sol";
import {CuratorVault} from "../../contracts/vaults/CuratorVault.sol";
import {CuratorVaultFactory} from "../../contracts/CuratorVaultFactory.sol";
import {RedemptionEngine} from "../../contracts/RedemptionEngine.sol";
import {Mintable, DrawSeam, RevDistSink} from "../RedemptionEngineIntegration.t.sol";

/// @dev Venue with a WRITE-DOWN knob. The sibling `Venue` in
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
///         BOTH tests below are written ONLY against surface that exists on both
///         sides of the fix (`realizedRate`, `bucketOf`, `MAX_BUCKET_INDEX`, and
///         the vault's own 4626 entrypoints) — deliberately, so they compile and
///         genuinely FAIL against the pre-fix contracts rather than failing to
///         build. `git stash` the contract changes and they go red.
contract R15TrackedAumTest is Test {
    CuratorRegistry internal registry;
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
    address internal constant ALLOCATOR = address(0xA110C);
    address internal constant BONDER = address(0xB0FDE);
    address internal constant DEPOSITOR = address(0xD3903);

    uint256 internal constant TL = 1 days;
    uint256 internal constant BOND = 100_000e18;
    uint256 internal constant PRINCIPAL = 1_000_000e18;
    uint256 internal constant YIELD = 100_000e18;
    uint256 internal constant DECLARED_RATE_WAD = 1e17; // 10%

    function setUp() public {
        vm.warp(30 days);
        cdt = new Mintable("CDT");
        usdc = new Mintable("USDC");
        revdist = new RevDistSink();
        draw = new DrawSeam(cdt, usdc);

        factory = new CuratorVaultFactory();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        engine = new RedemptionEngine(address(registry), address(cdt), address(usdc));
        vm.startPrank(OWNER);
        registry.initialize(address(revdist), address(factory), address(engine));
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
        vault.setIsAllocator(ALLOCATOR, true);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 100_000_000e18);
        vm.warp(block.timestamp + TL);
        vault.acceptCap(address(venue));
        address[] memory q = new address[](1);
        q[0] = address(venue);
        vm.prank(ALLOCATOR);
        vault.setSupplyQueue(q);

        registry.list(address(vault));
        cdt.mint(BONDER, BOND);
        vm.startPrank(BONDER);
        cdt.approve(address(registry), BOND);
        registry.postBond(address(vault), BOND);
        vm.stopPrank();

        usdc.mint(DEPOSITOR, 10_000_000e18);
    }

    function _deposit(uint256 amount) internal {
        vm.startPrank(DEPOSITOR);
        usdc.approve(address(vault), amount);
        vault.deposit(amount, DEPOSITOR);
        vm.stopPrank();
    }

    /// @dev Fund a real settled protocol payment, so the rate NUMERATOR is
    ///      non-zero and the vault sits in an honest, low bucket.
    function _settleOneHonestPayment() internal {
        vm.prank(address(vault));
        registry.declareRate(address(vault), DECLARED_RATE_WAD);
        usdc.mint(address(this), YIELD);
        usdc.approve(address(venue), YIELD);
        venue.accrueYield(YIELD);
        vault.settleProtocolPayment();
    }

    // =================================================================
    // R15-1 — a venue write-down must not move the vault up the ladder
    // =================================================================

    /// @notice The direct R15 repro. A vault with a real 1M book and one real
    ///         settled payment sits in a low bucket. It then marks its own venue
    ///         down 99.99% — moving no tokens, paying nothing, harming only its
    ///         own depositors' NAV — and re-syncs by making a dust deposit.
    ///
    ///         PRE-FIX: `reportedAum` follows `totalAssets()` down to ~0, the
    ///         `denom == 0 ⇒ denom = 1` clamp takes over, `realizedRate` blows up
    ///         and `bucketOf` pins at `MAX_BUCKET_INDEX` — the TOP of the ladder,
    ///         redeemed LAST, bought for free.
    ///
    ///         POST-FIX: tracked AUM is flow-accumulated from the actual 1M
    ///         deposit and never reads the venue mark, so the bucket does not
    ///         move at all.
    function test_R15_VenueMarkdownCannotBuyTopOfLadder() public {
        _deposit(PRINCIPAL);
        _settleOneHonestPayment();

        uint256 honestRate = registry.realizedRate(address(vault));
        uint256 honestBucket = registry.bucketOf(address(vault));
        assertGt(honestRate, 0, "precondition: vault must have a real trailing payment");
        assertLt(honestBucket, registry.MAX_BUCKET_INDEX(), "precondition: honest vault is not at the top");

        // The attack: mark the venue down to ~0.01% of book. No token moves.
        uint256 book = venue.totalAssets();
        venue.markDown((book * 9999) / 10_000);

        // Re-sync the registry through a normal money path (a dust deposit).
        _deposit(1e18);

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
        assertLe(
            registry.realizedRate(address(vault)),
            honestRate,
            "R15: rate rose without a single additional payment"
        );
    }

    // =================================================================
    // R15-2 — exiting the capital must not manufacture a rate
    // =================================================================

    /// @notice The slower route to the same place, and the reason the fix needs
    ///         a window HIGH-WATER rather than just a flow ledger. Settled
    ///         payments live in a 30-day trailing window. If the denominator
    ///         were the SPOT tracked balance, a vault could pay once, withdraw
    ///         everything, and divide a full window of payments by ~0 — the same
    ///         unbounded rate, using only honest operations.
    ///
    ///         The fix measures the numerator's payments against the LARGEST
    ///         capital base present in the same window, so the two age out
    ///         together and there is no interval where one outlives the other.
    function test_R15_ExitCannotManufactureRate() public {
        _deposit(PRINCIPAL);
        _settleOneHonestPayment();

        uint256 honestRate = registry.realizedRate(address(vault));
        uint256 honestBucket = registry.bucketOf(address(vault));
        assertGt(honestRate, 0, "precondition: vault must have a real trailing payment");
        assertLt(honestBucket, registry.MAX_BUCKET_INDEX(), "precondition: honest vault is not at the top");

        // Pull the capital back out. Entirely legitimate — that is the point.
        uint256 out = vault.maxWithdraw(DEPOSITOR);
        assertGt(out, PRINCIPAL / 2, "precondition: most of the book must be withdrawable");
        vm.prank(DEPOSITOR);
        vault.withdraw(out, DEPOSITOR, DEPOSITOR);

        assertLe(
            registry.bucketOf(address(vault)),
            honestBucket,
            "R15: withdrawing capital moved the vault UP the redemption ladder"
        );
        assertLe(
            registry.realizedRate(address(vault)),
            honestRate,
            "R15: rate rose because the denominator left while the payments stayed"
        );
    }

    // =================================================================
    // R15-3 — the inverted zero rule
    // =================================================================

    /// @notice A vault the protocol has observed NO capital entering must not be
    ///         rewarded for it. Pre-fix, zero AUM was clamped to `denom = 1`,
    ///         which is the single most valuable denominator in the system. The
    ///         fix returns rate 0 instead: bucket 0, redeemed FIRST.
    ///
    ///         Direction is the whole point — unmeasured capital gets the WORST
    ///         rung, never the best. Reachable pre-fix because a fresh listed
    ///         vault has `reportedAum == 0` until its first deposit.
    function test_R15_UntrackedVaultIsRedeemedFirstNotLast() public {
        // A payment recorded against a vault that never received a deposit.
        // (`settleProtocolPayment` cannot produce one with no assets, so this
        // drives the registry's own recording path directly — the same call the
        // vault makes, and one that exists on both sides of the fix.)
        vm.prank(address(vault));
        registry.recordPayment(address(vault), 1_000e18);

        assertEq(
            registry.bucketOf(address(vault)),
            0,
            "R15: a vault with no tracked capital landed above bucket 0 (redeemed later, for free)"
        );
        assertEq(
            registry.realizedRate(address(vault)),
            0,
            "R15: zero-denominator clamp manufactured a rate out of nothing"
        );
    }
}
