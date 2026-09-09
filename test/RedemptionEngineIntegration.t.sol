// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";
import {CuratorRegistry, IRevDistRevenueRouter} from "../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {ITransmuterDrawTracker} from "../contracts/interfaces/ITransmuterDrawTracker.sol";

// =====================================================================
// G7 — real-vault redemption integration (NO engine/registry/vault/factory
// mocks). The only stand-ins are the EXTERNAL seams a redemption never
// touches on the USDC-serve path: the ERC20 tokens, the ERC-4626 venue
// "market", the Transmuter draw/transmute seam, and the RevenueDistributor
// slash sink. The RedemptionEngine, CuratorRegistry, CuratorVaultFactory and
// CuratorVault are the REAL production contracts, wired exactly as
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
///      Copied in shape from test/CuratorVault.t.sol's MockVenue. This is the
///      protocol-external DeploymentVault seam, NOT one of the contracts under
///      test — the real serveRedemption pulls from it via _pullForWithdraw.
contract Venue is ERC20 {
    IERC20 public immutable underlying;

    /// @dev Assets the venue has "lent out" (deployed): they still count toward
    ///      `totalAssets` (so the vault's NAV / reported AUM is unchanged) but
    ///      are NOT in the contract, so `maxWithdraw` (instant liquidity) drops.
    ///      Models a real ERC-4626 lending market under utilization — the ONLY
    ///      way a vault's AUM can legitimately exceed its instant USDC liquidity,
    ///      which is precisely what the redemption slash mechanism defends
    ///      against. Lending does not move `trackedAum` either (it is neither an
    ///      inflow nor an outflow of principal), so under-serve here is built
    ///      from real illiquidity — there is no AUM setter left to fake it with.
    uint256 public lentOut;
    address internal constant LEND_SINK = address(0x1E4D51);

    constructor(IERC20 u) ERC20("venue", "venue") {
        underlying = u;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function totalAssets() public view returns (uint256) {
        return underlying.balanceOf(address(this)) + lentOut;
    }

    /// @notice Simulate venue utilization: move `amount` underlying out of the
    ///         venue (reducing instant `maxWithdraw`) while keeping it in
    ///         `totalAssets` via `lentOut` — NAV/AUM unchanged, liquidity drops.
    function lend(uint256 amount) external {
        underlying.transfer(LEND_SINK, amount);
        lentOut += amount;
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
    CuratorAllocator internal allocator;
    RedemptionEngine internal engine;
    CuratorVaultFactory internal factory;
    CuratorVault internal vault;

    // ---- external seams ----
    Mintable internal cdt;
    Mintable internal usdc;
    Venue internal venue;
    DrawSeam internal draw;
    RevDistSink internal revdist;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CURATOR = address(0xC0FFEE);
    /// @dev The vault's OWN MetaMorpho-style reallocation role. Renamed from
    ///      `ALLOCATOR` so it cannot be read as the `CuratorAllocator` protocol
    ///      organ (`allocator` above) — unrelated concepts, same word.
    address internal constant VAULT_ALLOCATOR = address(0xA110C);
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
        factory = new CuratorVaultFactory();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        // Engine needs the registry; registry.initialize needs the engine.
        engine = new RedemptionEngine(address(registry), address(cdt), address(usdc), address(draw));
        // T3/R15: the tracked-AUM ledger's SOLE writer, deployed between the
        // registry and its initialize exactly as DeployFullSystem does.
        allocator = new CuratorAllocator(registry, address(cdt), address(usdc));
        vm.startPrank(OWNER);
        registry.initialize(
            address(revdist), address(factory), address(engine), address(allocator)
        );
        // Wire the served-asset denom the way DeployFullSystem._wireCurator does:
        // slash revenue keys on it (USDC == the engine's served asset), not the
        // old undeliverable bytes32("CDT") key.
        registry.setServedAssetDenom(bytes32("USDC"));
        vm.stopPrank();

        // --- real CuratorVault (USDC) via the factory, so list() recognizes it ---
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
        vault = CuratorVault(factory.createCuratorVault(p, bytes32("cv1")));

        // Vault roles + one enabled venue with a routed supply queue.
        venue = new Venue(IERC20(address(usdc)));
        vm.startPrank(OWNER);
        vault.setCurator(CURATOR);
        vault.setIsAllocator(VAULT_ALLOCATOR, true);
        vm.stopPrank();
        vm.prank(CURATOR);
        vault.acceptCurator();
        vm.prank(CURATOR);
        vault.submitCap(address(venue), 100_000_000e18); // raise 0 -> timelocked
        vm.warp(block.timestamp + TL);
        vault.acceptCap(address(venue));
        address[] memory q = new address[](1);
        q[0] = address(venue);
        vm.prank(VAULT_ALLOCATOR);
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

    /// @dev Route capital in through the ORGAN. Tracked AUM is written only by
    ///      `CuratorAllocator`, so this — not `vault.deposit` — is the funding
    ///      path that earns a vault a place on the redemption ladder. The
    ///      allocator ends up holding the shares (CuratorVault shares are
    ///      non-transferable), booking DEPOSITOR's claim in its own ledger.
    function _allocate(uint256 amount) internal returns (uint256 shares) {
        vm.startPrank(DEPOSITOR);
        usdc.approve(address(allocator), amount);
        shares = allocator.allocate(address(vault), amount);
        vm.stopPrank();
    }

    /// @dev A DIRECT deposit — deliberately bypassing the organ. Used only to
    ///      pin the containment rule (un-routed capital earns no tracked AUM).
    function _depositDirect(uint256 amount) internal returns (uint256 shares) {
        vm.startPrank(DEPOSITOR);
        usdc.approve(address(vault), amount);
        shares = vault.deposit(amount, DEPOSITOR);
        vm.stopPrank();
    }

    /// @dev Record a real protocol payment so the vault lands in a nonzero
    ///      realized-rate bucket: declare a rate, accrue venue yield, then crank
    ///      the vault's own settleProtocolPayment (which force-converts the
    ///      gain USDC->CDT via the draw seam and calls registry.recordPayment).
    function _recordRealPayment(uint256 yieldAmount, uint256 rateWad) internal {
        vm.prank(address(vault));
        registry.declareRate(address(vault), rateWad);
        skip(365 days); // accrue a real allowance segment before recognizing gain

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
        // Route 1,000 USDC in through the organ — on into the venue by the
        // supply walk.
        uint256 shares = _allocate(1_000e18);
        assertGt(shares, 0);
        // The ORGAN custodies the shares; DEPOSITOR's claim on them is the
        // allocator's book. Non-transferable shares make this forced, not a
        // choice.
        assertEq(vault.balanceOf(DEPOSITOR), shares);
        assertEq(allocator.shareOf(DEPOSITOR, address(vault)), shares);
        // Principal is credited to the tracked ledger by the allocator, in the
        // same transaction it moved the money (D3 + T3) — no manual admin call
        // anywhere.
        assertEq(registry.trackedAum(address(vault)), 1_000e18, "principal credited on allocation");

        // Land the vault in a real (nonzero) declared-APR bucket and record
        // the actual payment independently for observability.
        _recordRealPayment(200e18, 1e17 /*10%*/);
        assertGt(registry.totalPayments(address(vault)), 0, "payment recorded");
        assertGt(registry.bucketOf(address(vault)), 0, "vault sits in a nonzero bucket");
        // Refresh the settled bucket membership the walk reads.
        registry.pokeRank(address(vault));

        uint256 bufBefore = vault.cdtBufferLedger();
        uint256 totalSupplyBefore = vault.totalSupply();
        uint256 lenderUsdcBefore = usdc.balanceOf(LENDER);
        uint256 revenueCallsBefore = revdist.callCount();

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

        // Position NOT closed (HP-3, in-place swap): the depositor's claim is
        // intact (held by the organ), total supply unchanged.
        assertEq(vault.balanceOf(DEPOSITOR), shares, "depositor shares intact");
        assertEq(allocator.shareOf(DEPOSITOR, address(vault)), shares, "claim intact");
        assertEq(vault.totalSupply(), totalSupplyBefore, "no shares burned");

        // The _checkHeldLedgers tripwire held (redemption did not revert) — and a
        // fresh allocation still passes it, proving ledgers stayed consistent.
        _allocate(10e18);

        // The earlier protocol payment was attributed once; the full serve
        // itself routes no additional slash revenue.
        assertEq(revdist.callCount(), revenueCallsBefore, "no slash routed on a full serve");
    }

    // ================================================================
    // D3 — INSTANCE REGRESSION (bug-to-hardening N1), RE-AIMED BY THE ORGAN
    // RULE: a funded vault serves a real redemption with NO manual registry
    // call of any kind. Pre-fix (nothing ever touched the registry's AUM
    // surface) tracked AUM stays 0, RedemptionEngine._walk skips the vault
    // (`if (totalAum == 0) continue;`, RedemptionEngine.sol:245) and served==0
    // while the redeemer's CDT is still pulled into a claim — a silent no-op
    // that takes user funds.
    //
    // WHAT CHANGED, STATED PLAINLY. The original wording of this test was "the
    // VAULT must credit its own inflow on deposit". That is now false, and
    // deliberately so: a vault that authors its own denominator is the R15
    // defect, so `CuratorVault` reports nothing and a bare `vault.deposit()`
    // credits ZERO (pinned directly below in
    // `test_UnroutedDepositEarnsNoTrackedAum`). The D3 property that survives —
    // and it is the one D3 was actually about — is that funding the vault
    // through the PRODUCTION path files the flow with NO human in the loop.
    // There is still no admin AUM entrypoint to prank (T3 deleted the setter,
    // and the organ rule deleted the vault's push), so the fixture-side
    // mock-tautology that hid D3 from G7a stays permanently closed. The
    // load-bearing assertion is a REAL USDC balance delta for the redeemer.
    // ================================================================

    function test_D3_AllocationCreditsAum_RedemptionServesWithoutManualCall() public {
        uint256 lenderUsdcBefore = usdc.balanceOf(LENDER);

        // Fund the vault the production way — the allocator credits the tracked
        // ledger itself. No admin call, no _recordRealPayment.
        _allocate(1_000e18);

        // The allocation credited exactly the principal it pulled in.
        assertEq(
            registry.trackedAum(address(vault)),
            1_000e18,
            "allocation credited the principal it pulled in"
        );
        assertEq(registry.trackedInflow(address(vault)), 1_000e18, "gross inflow == allocation");
        assertEq(registry.trackedOutflow(address(vault)), 0, "nothing has left yet");
        // The D3 point that still holds: the walk can SEE this vault with no
        // manual intervention.
        assertGt(registry.trackedAum(address(vault)), 0, "tracked AUM nonzero after funding");

        // Refresh the settled bucket membership the walk reads (harmless).
        registry.pokeRank(address(vault));

        // Drive a REAL redemption of 400 CDT with minOut=0 so the tx completes
        // even pre-fix (served==0) — the balance delta is the discriminator.
        (uint256 served, uint256 claimId) = _redeem(400e18, 0);

        assertEq(served, 400e18, "redeem served 400 USDC");
        assertEq(
            usdc.balanceOf(LENDER) - lenderUsdcBefore,
            400e18,
            "redeemer received real USDC (pre-fix this delta is 0)"
        );
        assertEq(claimId, engine.noClaimSentinel(), "fully served -> no claim opened");
    }

    // ================================================================
    // THE CONTAINMENT RULE, pinned. Capital that did not enter through the
    // organ earns the vault NOTHING — not a partial credit, not an eventual
    // one. This is the deliberate cost of the organ design and the property
    // most likely to be "fixed" by a future contributor who reads a zero
    // denominator as a bug, so it gets its own test rather than a comment.
    //
    // The error direction is what makes it safe: un-routed capital UNDER-states
    // the denominator, and an under-stated denominator with no payments leaves
    // the vault at bucket 0 — redeemed FIRST. Unmeasured capital gets the worst
    // rung, never the best.
    // ================================================================

    function test_DirectDepositFailsClosed_NoUntrackedCoverage() public {
        vm.startPrank(DEPOSITOR);
        usdc.approve(address(vault), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                CuratorVault.DepositMustUseCuratorAllocator.selector, DEPOSITOR
            )
        );
        vault.deposit(1_000e18, DEPOSITOR);
        vm.stopPrank();

        assertEq(vault.balanceOf(DEPOSITOR), 0, "no shares minted outside allocator");
        assertEq(vault.coverageOf(DEPOSITOR), 0, "no untracked coverage admitted");
        assertEq(registry.trackedAum(address(vault)), 0, "no untracked AUM admitted");
    }

    // ================================================================
    // D3 — CLASS DETECTOR (bug-to-hardening N1), RE-AIMED BY T3/R15 AND AGAIN
    // BY THE ORGAN RULE.
    //
    // The ORIGINAL detector asserted `reportedAum == vault.totalAssets()` at
    // every mutation. That equality WAS the R15 defect: it made the ranking
    // denominator a function of `totalAssets()`, which sums VENUE MARKS.
    //
    // Its SUCCESSOR asserted that every vault money path files its own flow
    // (deposit credits, withdraw debits, settle debits). That is false now, and
    // the reason is the point of the rework: a vault does not write this ledger
    // at all. So the detector is re-aimed a second time, to the invariant the
    // organ ledger actually promises:
    //
    //   trackedAum == Σ principal the ALLOCATOR routed in
    //               − Σ principal the ALLOCATOR routed out,
    //   and NOTHING ELSE MOVES IT — not a venue mark, not a fee settlement,
    //   not a direct deposit, not a venue lending its book out.
    //
    // The breadth is unchanged: it still walks a mark-only path (venue yield)
    // and a real-outflow path (settleProtocolPayment). What changed is the
    // expected answer on the second one. A fee settlement genuinely moves
    // assets out of the vault and the ledger does NOT follow it — which
    // OVER-states tracked AUM by the fee. That direction is deliberate and
    // safe: a larger denominator LOWERS realizedRate, which moves the vault
    // toward being redeemed EARLIER, so the measurement error lands on the
    // vault's own cost side (the same discipline as the CS-1 coverage `min()`).
    // The opposite convention — debiting fee outflows — would let a vault
    // shrink its own denominator by settling, which is the R15 direction
    // re-entered through the fee path.
    //
    // This still catches the D3 class ("the ledger and the money can drift
    // apart"), just against the correct definition of the ledger: any path that
    // writes tracked AUM without the allocator having moved capital, or an
    // allocator route that fails to write it, breaks one of these assertions.
    // ================================================================

    function test_D3_TrackedAumTracksRoutedPrincipalOnly() public {
        // (1) allocate — principal routed in by the organ.
        _allocate(1_000e18);
        assertEq(registry.trackedAum(address(vault)), 1_000e18, "allocation credited");
        assertEq(registry.trackedInflow(address(vault)), 1_000e18, "gross inflow");
        assertEq(registry.trackedOutflow(address(vault)), 0, "no outflow yet");

        // (2) unwind ~30% — principal routed back out by the organ. The debit is
        //     read from the allocator's OWN principal book rather than hardcoded,
        //     so the assertion tests the mirror (ledger == routed principal)
        //     instead of re-deriving the pro-rata arithmetic that produced it.
        uint256 held = allocator.shareOf(DEPOSITOR, address(vault));
        vm.prank(DEPOSITOR);
        uint256 assetsOut = allocator.unwind(address(vault), (held * 3) / 10);

        uint256 principalLeft = allocator.principalOf(DEPOSITOR, address(vault));
        uint256 principalOut = 1_000e18 - principalLeft;
        assertGt(principalOut, 0, "unwind debited real principal");
        assertEq(registry.trackedAum(address(vault)), principalLeft, "unwind debited");
        assertEq(registry.trackedOutflow(address(vault)), principalOut, "gross outflow");
        assertEq(
            registry.trackedAum(address(vault)),
            allocator.principalOf(DEPOSITOR, address(vault)),
            "registry ledger mirrors the organ's routed-principal book"
        );
        // NAV fell by exactly what left. Tolerance of 2 wei, not 0: the exit is
        // now expressed in SHARES (the organ's unit) rather than in an exact
        // asset amount, so it carries one extra shares->assets conversion
        // through the venue. The claim being made is "only principal moved",
        // not "the ERC-4626 rounding is zero".
        assertApproxEqAbs(
            vault.totalAssets(), 1_000e18 - assetsOut, 2, "NAV agrees while only principal has moved"
        );

        uint256 aumAfterUnwind = registry.trackedAum(address(vault));
        uint256 navAfterUnwind = vault.totalAssets();

        // (3) VENUE YIELD ALONE — a MARK, not a flow. This is the R15 assertion:
        //     totalAssets rises, the ledger must not. Under the old
        //     `reportedAum == totalAssets` rule this step was impossible to
        //     express, because the mark WAS the reported number.
        vm.prank(address(vault));
        registry.declareRate(address(vault), 1e17 /*10%*/);
        skip(365 days); // allowance accrues on tracked principal, not the later mark
        usdc.mint(address(this), 200e18);
        usdc.approve(address(venue), 200e18);
        venue.accrueYield(200e18);

        assertApproxEqAbs(
            vault.totalAssets(), navAfterUnwind + 200e18, 2, "venue mark lifted NAV"
        );
        assertEq(
            registry.trackedAum(address(vault)), aumAfterUnwind, "yield did NOT move tracked AUM"
        );
        assertLt(
            registry.trackedAum(address(vault)),
            vault.totalAssets(),
            "tracked AUM is principal, not NAV - the two are DECOUPLED by design"
        );

        // (4) settleProtocolPayment — a real outflow of ASSETS that is NOT a
        //     routed-principal outflow. The protocol leg leaves as CDT via the
        //     transmute seam and the curator leg as the deposit asset; neither
        //     went through the allocator, so neither may touch the ledger.
        uint256 navBefore = vault.totalAssets();
        uint256 aumBefore = registry.trackedAum(address(vault));
        uint256 outflowBefore = registry.trackedOutflow(address(vault));

        vault.settleProtocolPayment();

        uint256 assetsThatLeft = navBefore - vault.totalAssets();
        assertGt(assetsThatLeft, 0, "settle actually paid something out");
        assertEq(
            registry.trackedOutflow(address(vault)),
            outflowBefore,
            "settle is not a routed outflow - the vault cannot debit the ledger"
        );
        assertEq(
            registry.trackedAum(address(vault)),
            aumBefore,
            "tracked AUM unmoved by a fee settlement (over-states, the SAFE direction)"
        );

        // The ledger identity holds across all four steps.
        assertEq(
            registry.trackedInflow(address(vault)) - registry.trackedOutflow(address(vault)),
            registry.trackedAum(address(vault)),
            "inflow - outflow == trackedAum"
        );
    }

    // ================================================================
    // G7b — under-serve => slash routed to the RevenueDistributor
    // ================================================================

    function test_RealRedemption_UnderServeSlashesToRevenueDistributor() public {
        // REAL under-serve: the vault genuinely has 1,000 of tracked principal
        // (routed in by the organ, credited on the same line the money moved)
        // but the venue lent out 800, so only 200 USDC is instantly serveable.
        // Lending is neither an inflow nor an outflow, so the ledger is
        // untouched — the shortfall is real illiquidity, and with the AUM setter
        // deleted and the vault's self-report deleted it CANNOT be faked.
        _allocate(1_000e18);
        venue.lend(800e18);
        assertEq(registry.trackedAum(address(vault)), 1_000e18, "AUM = real deposited capital");
        assertEq(vault.totalAssets(), 1_000e18, "NAV unchanged by venue utilization");
        assertEq(vault.instantLiquidity(), 200e18, "only 200 USDC instantly serveable");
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
        // Huge REAL AUM, tiny instant liquidity, tiny bond => the shortfall
        // dwarfs the 10% slash cap. Route 500,000 in through the organ
        // (credited on allocation) then lend out all but 1 USDC of instant
        // liquidity.
        _allocate(500_000e18);
        venue.lend(499_999e18); // 1 USDC serveable; setUp bond=100k => cap = 10k
        assertEq(registry.trackedAum(address(vault)), 500_000e18, "real 500k AUM");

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
