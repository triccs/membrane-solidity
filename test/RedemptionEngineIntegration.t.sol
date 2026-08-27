// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {CuratorRegistry, IRevDistRevenueRouter} from "../contracts/CuratorRegistry.sol";
import {VenueVault} from "../contracts/vaults/VenueVault.sol";
import {VenueVaultFactory} from "../contracts/VenueVaultFactory.sol";
import {ITransmuterDrawTracker} from "../contracts/interfaces/ITransmuterDrawTracker.sol";

// =====================================================================
// G7 — real-vault redemption integration (NO engine/registry/vault/factory
// mocks). The only stand-ins are the EXTERNAL seams a redemption never
// touches on the USDC-serve path: the ERC20 tokens, the ERC-4626 venue
// "market", the Transmuter draw/transmute seam, and the RevenueDistributor
// slash sink. The RedemptionEngine, CuratorRegistry, VenueVaultFactory and
// VenueVault are the REAL production contracts, wired exactly as
// script/DeployFullSystem.s.sol `_wireCurator` does.
// =====================================================================

/// @dev Plain mintable ERC20 (CDT / USDC).
contract Mintable is ERC20 {
    constructor(string memory n) ERC20(n, n) {}

    function mint(address to, uint256 v) external {
        _mint(to, v);
    }
}

/// @dev Minimal honest ERC-4626 venue wrapper (the vault's external "market").
///      Copied in shape from test/VenueVault.t.sol's MockVenue. This is the
///      protocol-external DeploymentVault seam, NOT one of the contracts under
///      test — the real serveRedemption pulls from it via _pullForWithdraw.
contract Venue is ERC20 {
    IERC20 public immutable underlying;

    constructor(IERC20 u) ERC20("venue", "venue") {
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

/// @dev Transmuter draw/transmute seam (external to the curator layer). CDT↔USDC
///      1:1. `transmute(false,...)` = USDC→CDT (the settleProtocolPayment
///      direction on a non-CDT vault). Not exercised on the USDC-serve
///      redemption path — only when we record a protocol payment.
contract DrawSeam is ITransmuterDrawTracker {
    Mintable public immutable cdt;
    Mintable public immutable usdc;

    constructor(Mintable c, Mintable u) {
        cdt = c;
        usdc = u;
    }

    function drawForVault(uint256 cdtIn) external override returns (uint256 usdcOut) {
        cdt.transferFrom(msg.sender, address(this), cdtIn);
        usdcOut = cdtIn;
        usdc.mint(msg.sender, usdcOut);
    }

    function retireForVault(uint256 usdcIn) external override returns (uint256 cdtOut) {
        usdc.transferFrom(msg.sender, address(this), usdcIn);
        cdtOut = usdcIn;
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

    function drawnOf(address) external pure override returns (uint256) {
        return 0;
    }

    function retiredOf(address) external pure override returns (uint256) {
        return 0;
    }

    function currentUtilizationFeeWad() external pure override returns (uint256) {
        return 0;
    }
}

/// @dev Faithful RevenueDistributor slash sink — implements the exact
///      IRevDistRevenueRouter interface the real registry routes slashed bond
///      CDT through, recording the routing so the test can assert it fired.
contract RevDistSink is IRevDistRevenueRouter {
    bytes32 public lastAsset;
    uint256 public totalRecorded;
    uint256 public callCount;

    function recordRevenue(bytes32 asset, uint256 amount) external override {
        lastAsset = asset;
        totalRecorded += amount;
        callCount++;
    }
}

contract RedemptionEngineIntegrationTest is Test {
    // ---- real contracts under test ----
    CuratorRegistry internal registry;
    RedemptionEngine internal engine;
    VenueVaultFactory internal factory;
    VenueVault internal vault;

    // ---- external seams ----
    Mintable internal cdt;
    Mintable internal usdc;
    Venue internal venue;
    DrawSeam internal draw;
    RevDistSink internal revdist;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CURATOR = address(0xC0FFEE);
    address internal constant ALLOCATOR = address(0xA110C);
    address internal constant BONDER = address(0xB0FDE);
    address internal constant DEPOSITOR = address(0xD3903);
    address internal constant LENDER = address(0x1E4DE2);

    uint256 internal constant TL = 1 days;
    uint256 internal constant BOND = 100_000e18;

    function setUp() public {
        vm.warp(30 days);
        cdt = new Mintable("CDT");
        usdc = new Mintable("USDC");
        revdist = new RevDistSink();
        draw = new DrawSeam(cdt, usdc);

        // --- _wireCurator ordering (script/DeployFullSystem.s.sol:571-599) ---
        factory = new VenueVaultFactory();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        // Engine needs the registry; registry.initialize needs the engine.
        engine = new RedemptionEngine(address(registry), address(cdt), address(usdc));
        vm.startPrank(OWNER);
        registry.initialize(address(revdist), address(factory), address(engine));
        // Wire the served-asset denom the way DeployFullSystem._wireCurator does:
        // slash revenue keys on it (USDC == the engine's served asset), not the
        // old undeliverable bytes32("CDT") key.
        registry.setServedAssetDenom(bytes32("USDC"));
        vm.stopPrank();

        // --- real VenueVault (USDC) via the factory, so list() recognizes it ---
        VenueVault.CoreParams memory p = VenueVault.CoreParams({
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
        vault = VenueVault(factory.createVenueVault(p, bytes32("cv1")));

        // Vault roles + one enabled venue with a routed supply queue.
        venue = new Venue(IERC20(address(usdc)));
        vm.startPrank(OWNER);
        vault.setCurator(CURATOR);
        vault.setIsAllocator(ALLOCATOR, true);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 100_000_000e18); // raise 0 -> timelocked
        vm.warp(block.timestamp + TL);
        vault.acceptCap(address(venue));
        address[] memory q = new address[](1);
        q[0] = address(venue);
        vm.prank(ALLOCATOR);
        vault.setSupplyQueue(q);

        // List + bond the vault in the real registry (permissionless list;
        // bond gives the slash path something to bite).
        registry.list(address(vault));
        cdt.mint(BONDER, BOND);
        vm.startPrank(BONDER);
        cdt.approve(address(registry), BOND);
        registry.postBond(address(vault), BOND);
        vm.stopPrank();

        // Fund actors.
        usdc.mint(DEPOSITOR, 10_000_000e18);
        cdt.mint(LENDER, 10_000_000e18);
    }

    // ---------------- helpers ----------------

    function _deposit(uint256 amount) internal returns (uint256 shares) {
        vm.startPrank(DEPOSITOR);
        usdc.approve(address(vault), amount);
        shares = vault.deposit(amount, DEPOSITOR);
        vm.stopPrank();
    }

    /// @dev The vault reports its own AUM (msg.sender == vault).
    function _setAum(uint256 aum) internal {
        vm.prank(address(vault));
        registry.setAum(aum);
    }

    /// @dev Record a real protocol payment so the vault lands in a nonzero
    ///      realized-rate bucket: declare a rate, accrue venue yield, then crank
    ///      the vault's own settleProtocolPayment (which force-converts the
    ///      gain USDC->CDT via the draw seam and calls registry.recordPayment).
    function _recordRealPayment(uint256 yieldAmount, uint256 rateWad) internal {
        vm.prank(address(vault));
        registry.declareRate(address(vault), rateWad);

        // Donate yield into the venue so totalAssets rises above the baseline.
        usdc.mint(address(this), yieldAmount);
        usdc.approve(address(venue), yieldAmount);
        venue.accrueYield(yieldAmount);

        vault.settleProtocolPayment(); // permissionless crank -> recordPayment
    }

    function _redeem(uint256 cdtAmount, uint256 minOut)
        internal
        returns (uint256 served, uint256 claimId)
    {
        vm.startPrank(LENDER);
        cdt.approve(address(engine), cdtAmount);
        (served, claimId) = engine.redeem(cdtAmount, minOut, 8);
        vm.stopPrank();
    }

    // ================================================================
    // G7a — a REAL redemption served end-to-end (buffer + G2 + not-closed)
    // ================================================================

    function test_RealRedemption_ServesUsdcAndBuffersCdt() public {
        // Deposit 1,000 USDC — routed into the venue by the supply walk.
        uint256 shares = _deposit(1_000e18);
        assertGt(shares, 0);
        assertEq(vault.balanceOf(DEPOSITOR), shares);
        _setAum(1_000e18);

        // Land the vault in a real (nonzero) realized-payment bucket.
        _recordRealPayment(200e18, 1e17 /*10%*/);
        assertGt(registry.trailingPayments(address(vault)), 0, "payment recorded");
        assertGt(registry.bucketOf(address(vault)), 0, "vault sits in a nonzero bucket");
        // Refresh the settled bucket membership the walk reads.
        registry.pokeRank(address(vault));

        uint256 bufBefore = vault.cdtBufferLedger();
        uint256 totalSupplyBefore = vault.totalSupply();
        uint256 lenderUsdcBefore = usdc.balanceOf(LENDER);
        // The settle above already routed ONE recordRevenue (a07f8a8: protocol
        // payments are attributed at the distributor, same sink as slashes).
        // Snapshot it so the no-slash assertion below measures the REDEMPTION.
        uint256 revdistCallsBefore = revdist.callCount();

        // Drive a REAL redemption of 400 CDT.
        (uint256 served, uint256 claimId) = _redeem(400e18, 400e18);

        // USDC delivered to the lender.
        assertEq(served, 400e18, "served 400 USDC");
        assertEq(usdc.balanceOf(LENDER) - lenderUsdcBefore, 400e18, "lender received USDC");
        assertEq(claimId, engine.noClaimSentinel(), "fully served -> no claim opened");

        // G2: CDT consumed exactly 1:1 — the engine kept NO leftover (the vault
        // pulled only the CDT it served). No leak.
        assertEq(cdt.balanceOf(address(engine)), 0, "engine holds no CDT (no leak)");

        // The vault's CDT buffer was credited by exactly the served amount.
        assertEq(vault.cdtBufferLedger() - bufBefore, 400e18, "cdtBufferLedger credited 1:1");
        assertEq(cdt.balanceOf(address(vault)), vault.cdtBufferLedger(), "real CDT backs the buffer ledger");

        // Position NOT closed (HP-3, in-place swap): depositor shares intact,
        // total supply unchanged.
        assertEq(vault.balanceOf(DEPOSITOR), shares, "depositor shares intact");
        assertEq(vault.totalSupply(), totalSupplyBefore, "no shares burned");

        // The _checkHeldLedgers tripwire held (redemption did not revert) — and a
        // fresh deposit still passes it, proving ledgers stayed consistent.
        _deposit(10e18);

        // No slash on a full serve (the redemption itself routed nothing; the
        // pre-redemption settle's payment attribution is snapshotted out).
        assertEq(revdist.callCount(), revdistCallsBefore, "no slash routed on a full serve");
    }

    // ================================================================
    // G7b — under-serve => slash routed to the RevenueDistributor
    // ================================================================

    function test_RealRedemption_UnderServeSlashesToRevenueDistributor() public {
        // Report a large AUM (1,000) but only fund 200 USDC of instant
        // liquidity, so the pro-rata allocation exceeds what the vault can serve.
        _setAum(1_000e18);
        _deposit(200e18);
        assertEq(vault.instantLiquidity(), 200e18, "only 200 USDC serveable");
        registry.pokeRank(address(vault));

        uint256 bondBefore = registry.bondOf(address(vault));

        // Redeem 500 CDT: allocation = min(500, aum 1000, 500) = 500; the vault
        // serves only 200, so the 300 shortfall is slashed.
        (uint256 served, uint256 claimId) = _redeem(500e18, 0);

        assertEq(served, 200e18, "served only its instant liquidity");
        assertEq(usdc.balanceOf(LENDER), 200e18, "lender got 200 USDC");

        // 300 CDT unserved => a seniority claim opens for the remainder.
        assertEq(claimId, 0, "claim opened for the 300 shortfall");
        (, uint256 cdtRemaining,) = engine.claims(0);
        assertEq(cdtRemaining, 300e18, "300 CDT backs the open claim");

        // G2: the vault kept only the 200 CDT it served; the engine still holds
        // the 300 backing the claim (no leak to the under-serving vault).
        assertEq(vault.cdtBufferLedger(), 200e18, "buffer credited only for served");
        assertEq(cdt.balanceOf(address(engine)), 300e18, "engine holds exactly the claim CDT");

        // Slash: shortfall = 300; slashed = min(300, bond/10) = 300 (bond=100k).
        assertEq(revdist.callCount(), 1, "slash routed once");
        assertEq(revdist.totalRecorded(), 300e18, "shortfall routed to RevenueDistributor");
        // INVERTED: the old pin asserted `bytes32("CDT")` — the undeliverable
        // canonical key that stranded slash revenue permanently in the held*
        // ledgers. Slash revenue now keys on the configured served-asset denom.
        assertEq(revdist.lastAsset(), bytes32("USDC"), "routed under the served-asset denom");
        assertEq(bondBefore - registry.bondOf(address(vault)), 300e18, "bond debited by the slash");
        assertEq(cdt.balanceOf(address(revdist)), 300e18, "slashed CDT physically at the sink");
    }

    // ================================================================
    // G7c — slash is capped at 10% of bond per incident (HP-8)
    // ================================================================

    function test_RealRedemption_SlashCappedAtTenPercentOfBond() public {
        // Huge reported AUM, tiny instant liquidity, tiny bond => the shortfall
        // dwarfs the 10% slash cap.
        _setAum(1_000_000e18);
        _deposit(1e18); // 1 USDC serveable; setUp bond=100k => cap = 10k

        registry.pokeRank(address(vault));
        uint256 bondBefore = registry.bondOf(address(vault));
        uint256 cap = bondBefore / 10;

        // Redeem 50k CDT; served ~1, shortfall ~49_999 >> cap (10k).
        (uint256 served,) = _redeem(50_000e18, 0);
        assertEq(served, 1e18);
        assertEq(revdist.callCount(), 1, "slash fired");
        assertEq(revdist.totalRecorded(), cap, "slash capped at 10% of bond");
        assertEq(bondBefore - registry.bondOf(address(vault)), cap, "bond debited by the cap only");
    }
}
