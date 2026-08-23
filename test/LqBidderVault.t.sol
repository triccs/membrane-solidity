// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {TransmuterTest} from "./Transmuter.t.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {LqProfileRegistry} from "../contracts/LqProfileRegistry.sol";
import {TranchePotAdapter} from "../contracts/TranchePotAdapter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {LqBidderVault} from "../contracts/vaults/rulevaults/LqBidderVault.sol";
import {ICuratorRegistryLite} from "../contracts/vaults/rulevaults/LqBidderVault.sol";
import {UniswapV3SellWallRouter, ISwapRouter} from "../contracts/UniswapV3SellWallRouter.sol";
import {RuleVaultLens} from "../contracts/lens/RuleVaultLens.sol";

/// @dev Minimal listed-curator-registry stand-in for the payment surface the
///      LqBidderVault pushes to (isListed / recordPayment / setAum / declareRate).
contract MockLiteRegistry is ICuratorRegistryLite {
    mapping(address => bool) public listed;
    mapping(address => uint256) public recorded;
    mapping(address => uint256) public aum;
    mapping(address => uint256) public declared;

    function setListed(address v, bool b) external {
        listed[v] = b;
    }

    function isListed(address v) external view returns (bool) {
        return listed[v];
    }

    function recordPayment(address v, uint256 amt) external {
        require(listed[v], "not listed");
        recorded[v] += amt;
    }

    function setAum(uint256 a) external {
        aum[msg.sender] = a;
    }

    function declareRate(address v, uint256 r) external {
        declared[v] = r;
    }
}

/// @dev Settable price oracle implementing the router's `IOracleMin` slice.
contract MockOracleMin {
    mapping(bytes32 => uint256) public priceOf;
    mapping(bytes32 => bool) public unsafeOf;

    function set(bytes32 a, uint256 p) external {
        priceOf[a] = p;
    }

    function setUnsafe(bytes32 a, bool u) external {
        unsafeOf[a] = u;
    }

    function getPrice(bytes32 a) external view returns (uint256, uint256) {
        return (priceOf[a], block.timestamp);
    }

    function isPriceSafe(bytes32 a) external view returns (bool) {
        return !unsafeOf[a];
    }
}

/// @dev Settable-slippage Uniswap V3 double: returns `outBps` of `amountIn`
///      (prices are 1:1 in the fixture), reverting when below `amountOutMinimum`
///      exactly as the real router does ("STF").
contract MockV3Swap {
    MembraneToken internal cdtTok;
    uint256 public outBps = 10_000; // 100%

    constructor(MembraneToken c) {
        cdtTok = c;
    }

    function setOutBps(uint256 b) external {
        outBps = b;
    }

    function exactInput(ISwapRouter.ExactInputParams calldata p) external payable returns (uint256) {
        address tokenIn = address(bytes20(p.path[:20]));
        IERC20(tokenIn).transferFrom(msg.sender, address(this), p.amountIn);
        uint256 out = (p.amountIn * outBps) / 10_000;
        require(out >= p.amountOutMinimum, "STF");
        cdtTok.mint(p.recipient, out);
        return out;
    }
}

/// @dev Exposes `_attemptSale` so the premium loop can be driven directly,
///      against the REAL vault + REAL UniswapV3SellWallRouter (§7.2) — only the
///      V3 pool and the oracle are doubles, both external dependencies.
contract LqBidderVaultHarness is LqBidderVault {
    constructor(LqBidderVault.Params memory p) LqBidderVault(p) {}

    function attemptSale(uint256 amount) external returns (uint256) {
        return _attemptSale(amount);
    }
}

/// @title  LqBidderVault (W7 Template 2) — tranche/LQ auto-compounder
/// @notice Rides the FROZEN Transmuter: the wrapper IS the depositing user
///         (HP-49). Tests: deposit → enterVault; elect toggles the rule tier
///         ladder; addRevenue share-rate appreciation flows to depositor NAV;
///         withdraw exits pro-rata; protocol % paid + recorded.
contract LqBidderVaultTest is TransmuterTest {
    LqProfileRegistry internal reg;
    TranchePotAdapter internal adapter;
    MockLiteRegistry internal curReg;
    LqBidderVault internal vault;
    LiqQueue internal q;
    LiquidationEscrow internal esc;
    MembraneToken internal coll;
    MockOracleMin internal orc;
    MockV3Swap internal v3;
    UniswapV3SellWallRouter internal sellRouter;
    /// @dev Second queue with a HIGHER premium ceiling (10 vs the fixture's 3)
    ///      so ratchet-escape walks have room to climb past tier 3.
    LiqQueue internal q2;
    LiquidationEscrow internal esc2;

    uint256 internal constant PROTOCOL_RATE = 1e17; // 10%

    RuleVaultLens internal rlens;

    function setUp() public override {
        super.setUp();
        rlens = new RuleVaultLens();

        // Wire the transmuter's LQ registry AND the real LiqQueue the wrapper's
        // own bids live in — both are required before `toggleLqBid` works.
        reg = new LqProfileRegistry(OWNER, GOV);
        adapter = new TranchePotAdapter(address(cdt), address(tr));
        coll = new MembraneToken("ETHC", "ETHC", OWNER);

        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(q));

        vm.startPrank(OWNER);
        q.initialize(address(0xF0F0));
        q.addQueue(ASSET, 3, 1_000_000e18, IERC20(address(coll)));
        reg.initialize(address(adapter));
        reg.setLiquidator(address(q));
        reg.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(reg));
        tr.setLiquidationConsumer(address(q));
        q.setLqBackstop(address(reg), address(tr));
        vm.stopPrank();

        curReg = new MockLiteRegistry();

        // --- premium-loop rig: oracle + V3 doubles behind the REAL router ---
        orc = new MockOracleMin();
        orc.set(ASSET, 1e18);
        orc.set(bytes32("CDT"), 1e18); // 1:1 → expectedCdt == collateral amount
        v3 = new MockV3Swap(cdt);
        sellRouter =
            new UniswapV3SellWallRouter(OWNER, GOV, CDP, address(orc), address(v3), bytes32("CDT"), address(cdt));

        LiqQueue.Config memory qcfg2 = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        esc2 = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        q2 = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg2, address(esc2));
        esc2.setQueue(address(q2));

        vm.startPrank(OWNER);
        q2.initialize(address(0xF0F1));
        q2.addQueue(ASSET, 10, 1_000_000e18, IERC20(address(coll)));
        cdt.grantRole(cdt.MINTER_ROLE(), address(v3));
        coll.grantRole(coll.MINTER_ROLE(), OWNER);
        sellRouter.setSwapConfig(address(coll), ASSET, abi.encodePacked(address(coll), uint24(3000), address(cdt)));
        vm.stopPrank();

        // Tier ladder: 60% tier-1, 40% tier-2 (immutable at construction).
        uint256[] memory tiers = new uint256[](2);
        uint256[] memory weights = new uint256[](2);
        tiers[0] = 1;
        tiers[1] = 2;
        weights[0] = 6e17;
        weights[1] = 4e17;

        vault = new LqBidderVault(
            LqBidderVault.Params({
                transmuter: address(tr),
                cdt: address(cdt),
                trancheAsset: ASSET, // "eth", a registered collateral; SENIOR side
                junior: false,
                registry: address(curReg),
                liqQueue: address(q),
                sellRouter: address(sellRouter),
                crankFeeBps: 300,
                slippageBootstrapWad: 2e15,
                slippageAlphaWad: 2e17,
                slippageMarginWad: 5e15,
                name: "lqbCDT",
                symbol: "lqbCDT",
                tiers: tiers,
                weights: weights
            })
        );
        curReg.setListed(address(vault), true);

        // Fund the test contract (for addRevenue) + depositors already funded
        // by TransmuterTest.setUp (ALICE/BOB have 1e24 CDT each).
        vm.prank(OWNER);
        cdt.mint(address(this), 1_000_000e18);
    }

    function _deposit(address user, uint256 amount) internal {
        vm.startPrank(user);
        cdt.approve(address(vault), amount);
        vault.deposit(amount, user);
        vm.stopPrank();
    }

    function _addRevenue(uint256 amount) internal {
        cdt.approve(address(tr), amount);
        tr.addRevenue(ASSET, false, amount);
    }

    // ================================================================
    // deposit → enterVault
    // ================================================================

    function test_deposit_entersTrancheAsTheUser() public {
        _deposit(ALICE, 1_000e18);

        // The wrapper holds the tranche stake (HP-49: the wrapper IS the user).
        assertEq(rlens.trancheShares(address(vault)), 1_000e18, "vault holds senior shares");
        assertEq(tr.userTranches(address(vault), ASSET, false), 1_000e18);
        // NAV == staked value at the (1:1) share rate.
        assertApproxEqAbs(vault.totalAssets(), 1_000e18, 1, "NAV == deposit");
        assertGt(vault.balanceOf(ALICE), 0, "depositor got shares");
    }

    // ================================================================
    // Share transferability
    // ================================================================

    /// @notice Shares ARE transferable. This was a hard rule enforced on three
    ///         separate paths (`_update`, `approve`, `transferFrom`) with its
    ///         own dedicated error — and NOT ONE TEST covered it. Lifting it
    ///         broke nothing, which is exactly why the new behaviour gets pinned
    ///         here rather than left equally uncovered.
    ///
    ///         It is a real property, not a formality: `maxWithdraw` clamps to
    ///         liquid assets, so without transfer a depositor is stranded
    ///         whenever the tranche cannot be exited. Secondary transfer is the
    ///         escape hatch.
    function test_shares_areTransferable() public {
        _deposit(ALICE, 1_000e18);
        uint256 aliceShares = vault.balanceOf(ALICE);
        assertGt(aliceShares, 0, "ALICE holds shares");
        assertEq(vault.balanceOf(BOB), 0, "BOB starts empty");

        // Direct transfer.
        vm.prank(ALICE);
        vault.transfer(BOB, aliceShares);
        assertEq(vault.balanceOf(ALICE), 0, "ALICE transferred out");
        assertEq(vault.balanceOf(BOB), aliceShares, "BOB received the shares");

        // approve + transferFrom (both previously reverted unconditionally).
        vm.prank(BOB);
        vault.approve(CAROL, aliceShares);
        assertEq(vault.allowance(BOB, CAROL), aliceShares, "allowance recorded");

        vm.prank(CAROL);
        vault.transferFrom(BOB, CAROL, aliceShares);
        assertEq(vault.balanceOf(BOB), 0, "BOB spent");
        assertEq(vault.balanceOf(CAROL), aliceShares, "CAROL received via transferFrom");

        // The vault's own position is untouched by who holds the 4626 shares —
        // elections size off TOTAL tranche shares, never per-holder.
        assertEq(rlens.trancheShares(address(vault)), 1_000e18, "tranche position unchanged by transfers");
        assertApproxEqAbs(vault.totalAssets(), 1_000e18, 1, "NAV unchanged by transfers");
    }

    /// @notice Withdrawal authority is SHARE OWNERSHIP. Transferable shares are
    ///         only useful to other protocols if the holder can actually redeem
    ///         them, but that must not become "anyone can redeem anyone's".
    ///         The rule is the ERC4626 allowance rule, enforced by OZ's
    ///         `_withdraw`: owner redeems freely, a third party only up to what
    ///         the owner approved, and an unapproved third party not at all.
    function test_withdraw_isGatedToShareOwnership() public {
        _deposit(ALICE, 1_000e18);
        uint256 shares = vault.balanceOf(ALICE);

        // 1. An UNAPPROVED third party cannot touch ALICE's shares.
        vm.prank(BOB);
        vm.expectRevert();
        vault.redeem(shares, BOB, ALICE);
        assertEq(vault.balanceOf(ALICE), shares, "ALICE's shares untouched by the failed attempt");

        // 2. The owner may withdraw to a DIFFERENT receiver (needed for
        //    composability; the old gate forbade even this).
        uint256 half = shares / 2;
        uint256 bobBefore = cdt.balanceOf(BOB);
        vm.prank(ALICE);
        vault.redeem(half, BOB, ALICE);
        assertGt(cdt.balanceOf(BOB) - bobBefore, 0, "owner redeemed to a third-party receiver");

        // 3. An APPROVED spender may redeem exactly the approved amount.
        uint256 rest = vault.balanceOf(ALICE);
        vm.prank(ALICE);
        vault.approve(CAROL, rest);
        uint256 carolBefore = cdt.balanceOf(CAROL);
        vm.prank(CAROL);
        vault.redeem(rest, CAROL, ALICE);
        assertGt(cdt.balanceOf(CAROL) - carolBefore, 0, "approved spender redeemed on behalf");
        assertEq(vault.balanceOf(ALICE), 0, "ALICE fully redeemed");
        assertEq(vault.allowance(ALICE, CAROL), 0, "allowance was consumed, not reusable");
    }

    // ================================================================
    // Non-standard redeem — take the composition the pool actually holds
    // ================================================================

    /// @notice With ample CDT, `redeemAsComposition` is just `redeem`: the whole
    ///         claim settles in CDT and the paired leg is zero. Establishes that
    ///         the escape hatch does no harm on the ordinary path.
    function test_redeemAsComposition_paysAllCdtWhenPoolIsHealthy() public {
        _deposit(ALICE, 1_000e18);
        uint256 shares = vault.balanceOf(ALICE);

        uint256 cdtBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        (uint256 cdtOut, uint256 pairedOut) = vault.redeemAsComposition(shares, ALICE, ALICE);

        assertEq(pairedOut, 0, "healthy pool settles entirely in CDT");
        assertGt(cdtOut, 0, "claim paid");
        assertEq(cdt.balanceOf(ALICE) - cdtBefore, cdtOut, "ALICE received exactly cdtOut");
        assertEq(vault.balanceOf(ALICE), 0, "shares burned");
    }

    /// @notice THE CASE THIS EXISTS FOR. A CDT-thin, paired-heavy pool makes a
    ///         standard `redeem` impossible — it must settle in `asset()` (CDT)
    ///         and there isn't any. The liquidity is not missing, it is in the
    ///         other leg. `redeemAsComposition` pays it out instead of trapping
    ///         the depositor.
    function test_redeemAsComposition_paysPairedWhenCdtIsGone() public {
        _deposit(ALICE, 1_000e18);
        uint256 shares = vault.balanceOf(ALICE);

        // BOB funds the pool almost entirely in PAIRED, then most of the CDT
        // leg is burned away — the pool is solvent, just not in CDT.
        _enterMixed(BOB, 0, 2_000e18);
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), OWNER);
        cdt.burn(address(tr), 900e18);
        vm.stopPrank();
        assertLt(cdt.balanceOf(address(tr)), 1_000e18, "pool CDT cannot cover the claim");
        assertGe(paired.balanceOf(address(tr)), 1_000e18, "pool paired can");

        // Standard redeem cannot settle in CDT and must revert.
        vm.prank(ALICE);
        vm.expectRevert();
        vault.redeem(shares, ALICE, ALICE);
        assertEq(vault.balanceOf(ALICE), shares, "failed redeem left the position intact");

        // The escape hatch pays the same claim in kind.
        uint256 pairedBefore = paired.balanceOf(ALICE);
        vm.prank(ALICE);
        (uint256 cdtOut, uint256 pairedOut) = vault.redeemAsComposition(shares, ALICE, ALICE);

        assertGt(pairedOut, 0, "paid out of the leg the pool actually holds");
        assertEq(paired.balanceOf(ALICE) - pairedBefore, pairedOut, "ALICE received the paired leg");
        assertEq(vault.balanceOf(ALICE), 0, "shares burned");
        assertGt(cdtOut + pairedOut, 0, "claim honoured rather than halted");
    }

    /// @notice The hatch honours the SAME ownership rule as `redeem` — it must
    ///         not become a way around the allowance gate.
    function test_redeemAsComposition_isGatedToShareOwnership() public {
        _deposit(ALICE, 1_000e18);
        uint256 shares = vault.balanceOf(ALICE);

        vm.prank(BOB);
        vm.expectRevert();
        vault.redeemAsComposition(shares, BOB, ALICE);
        assertEq(vault.balanceOf(ALICE), shares, "unapproved caller got nothing");

        vm.prank(ALICE);
        vault.approve(BOB, shares);
        vm.prank(BOB);
        vault.redeemAsComposition(shares, BOB, ALICE);
        assertEq(vault.balanceOf(ALICE), 0, "approved spender redeemed on behalf");
        assertEq(vault.allowance(ALICE, BOB), 0, "allowance consumed");
    }

    // ================================================================
    // Premium management — the tier must clear execution cost
    // ================================================================

    /// @dev Build a vault with a custom slippage bootstrap, everything else
    ///      identical to the fixture. Real Transmuter + real LiqQueue (§7.2).
    function _vaultWithBootstrap(uint256 bootstrapWad) internal returns (LqBidderVault v) {
        uint256[] memory t = new uint256[](2);
        uint256[] memory w = new uint256[](2);
        t[0] = 1;
        t[1] = 2;
        w[0] = 6e17;
        w[1] = 4e17;
        v = new LqBidderVault(
            LqBidderVault.Params({
                transmuter: address(tr),
                cdt: address(cdt),
                trancheAsset: ASSET,
                junior: false,
                registry: address(0),
                liqQueue: address(q),
                sellRouter: address(sellRouter),
                crankFeeBps: 300,
                slippageBootstrapWad: bootstrapWad,
                slippageAlphaWad: 2e17,
                slippageMarginWad: 5e15,
                name: "x",
                symbol: "x",
                tiers: t,
                weights: w
            })
        );
    }

    /// @notice Break-even math. A fill spends C and returns collateral worth
    ///         C*(1+P), sold for C*(1+P)*(1-S). Break-even is P >= S/(1-S), and
    ///         the queue only takes integer percents, so round UP.
    ///
    ///         This is the assertion that stops the vault bidding a tier that
    ///         loses money on every single fill: at 2% slippage a tier-1 bid
    ///         burns ~1.02% of principal per fill, more than the premium earns.
    function test_minProfitableTier_breakEvenMath() public view {
        assertEq(vault.minProfitableTier(0), 1, "clamped to MIN_PREMIUM");
        assertEq(vault.minProfitableTier(5e15), 1, "0.5% -> tier 1 (0.503 -> ceil 1)");
        assertEq(vault.minProfitableTier(1e16), 2, "1.0% -> tier 2 (1.010 -> ceil 2)");
        assertEq(vault.minProfitableTier(2e16), 3, "2.0% -> tier 3 (2.041 -> ceil 3)");
        assertEq(vault.minProfitableTier(5e16), 6, "5.0% -> tier 6 (5.263 -> ceil 6)");
        assertEq(vault.minProfitableTier(9e17), 50, "90% -> clamped to MAX_PREMIUM");

        // The returned tier must actually be profitable: (1+P)(1-S) > 1.
        uint256[3] memory sl = [uint256(5e15), 1e16, 2e16];
        for (uint256 i = 0; i < sl.length; i++) {
            uint256 P = vault.minProfitableTier(sl[i]);
            // (1+P/100) * (1-S) in WAD
            uint256 lhs = ((100 + P) * (1e18 - sl[i])) / 100;
            assertGt(lhs, 1e18, "chosen tier must clear break-even");
        }
    }

    /// @notice The ladder's SHAPE is immutable but its FLOOR moves: a vault that
    ///         expects 2% slippage refuses to bid tiers 1-2 and lifts both rungs
    ///         to the first profitable tier. This is what lets ONE template be
    ///         instantiated across collaterals with different execution costs.
    function test_effectiveTiers_liftsLadderToProfitableFloor() public {
        // Cheap execution: ladder untouched.
        LqBidderVault cheap = _vaultWithBootstrap(2e15); // 0.2% + 0.5% margin
        uint256[] memory e1 = cheap.effectiveTiers();
        assertEq(e1[0], 1, "cheap: rung 0 stays at 1");
        assertEq(e1[1], 2, "cheap: rung 1 stays at 2");
        assertEq(cheap.currentTierFloor(), 1, "cheap: floor is tier 1");

        // Expensive execution: both rungs lift to the profitable floor.
        LqBidderVault pricey = _vaultWithBootstrap(2e16); // 2% + 0.5% margin = 2.5%
        assertEq(pricey.currentTierFloor(), 3, "pricey: floor is tier 3");
        uint256[] memory e2 = pricey.effectiveTiers();
        assertEq(e2[0], 3, "pricey: rung 0 lifted 1 -> 3");
        assertEq(e2[1], 3, "pricey: rung 1 lifted 2 -> 3");
    }

    /// @notice When NO tier the queue accepts is profitable, the vault holds no
    ///         bids — it does not bid unprofitably, and crucially it does not
    ///         REVERT. `elect` is a permissionless crank; bricking it while
    ///         execution is expensive would trap the vault's bids exactly when
    ///         it most needs to withdraw them.
    ///
    ///         The fixture queue caps `maxPremium` at 3, so a 10% slippage
    ///         expectation (floor tier 12) has nowhere profitable to sit.
    function test_noProfitableTier_holdsNoBidsAndDoesNotRevert() public {
        LqBidderVault dead = _vaultWithBootstrap(1e17); // 10% + margin -> tier 12
        assertEq(dead.currentTierFloor(), 12, "floor above the queue ceiling");
        assertTrue(dead.noProfitableTier(), "flagged as unprofitable");

        uint256[] memory e = dead.effectiveTiers();
        assertEq(e[0], 0, "rung 0 disabled");
        assertEq(e[1], 0, "rung 1 disabled");

        vm.startPrank(ALICE);
        cdt.approve(address(dead), 1_000e18);
        dead.deposit(1_000e18, ALICE);
        vm.stopPrank();

        dead.elect(); // must NOT revert

        assertEq(tr.lqElected(address(dead), ASSET, false, ASSET, 1), 0, "no tier-1 bid");
        assertEq(tr.lqElected(address(dead), ASSET, false, ASSET, 2), 0, "no tier-2 bid");
        assertEq(tr.lqElected(address(dead), ASSET, false, ASSET, 3), 0, "no tier-3 bid");
        assertEq(rlens.trancheShares(address(dead)), 1_000e18, "capital still staked, just not bid");
    }

    /// @notice The sale floor is what makes losses structurally impossible:
    ///         the vault refuses to sell won collateral below `value/(1+P)` for
    ///         the LOWEST tier it bids. Priced off the lowest tier because
    ///         `claimLiquidations` returns an AGGREGATE with no tier attribution,
    ///         so a per-lot break-even is not recoverable — and erring low can
    ///         only refuse a marginal sale, never permit a losing one.
    function test_saleFloorFor_refusesBelowBreakEven() public {
        LqBidderVault cheap = _vaultWithBootstrap(2e15); // lowest effective tier = 1
        // 1000 CDT of oracle value at tier 1 -> floor 1000 * 100/101
        assertEq(rlens.saleFloorFor(address(cheap), 1_000e18), (uint256(1_000e18) * 100) / 101, "tier-1 floor");

        LqBidderVault pricey = _vaultWithBootstrap(2e16); // lowest effective tier = 3
        assertEq(rlens.saleFloorFor(address(pricey), 1_000e18), (uint256(1_000e18) * 100) / 103, "tier-3 floor");

        // A higher floor tier tolerates MORE slippage before refusing.
        assertLt(rlens.saleFloorFor(address(pricey), 1_000e18), rlens.saleFloorFor(address(cheap), 1_000e18),
            "cheaper-tier vault demands a tighter sale price");
    }

    /// @dev Wave-1 lens parity (docs/LENS-MIGRATION-MAP.md): the lens must
    ///      report EXACTLY what the on-vault views report — across tier
    ///      floors and the tranche-share balance — before the on-vault views
    ///      are retired.
    function test_lens_saleFloorAndTrancheShares() public {
        // Floors derived from the public effectiveTiers() ladder. (Exact
        // parity vs the retired on-vault views was proven pre-removal.)
        LqBidderVault cheap = _vaultWithBootstrap(2e15); // lowest effective tier = 1
        assertEq(
            rlens.saleFloorFor(address(cheap), 1_000e18),
            (uint256(1_000e18) * 100) / 101,
            "tier-1 floor"
        );
        LqBidderVault pricey = _vaultWithBootstrap(2e16); // lowest effective tier = 3
        assertEq(
            rlens.saleFloorFor(address(pricey), 1_000e18),
            (uint256(1_000e18) * 100) / 103,
            "tier-3 floor"
        );

        assertEq(rlens.trancheShares(address(vault)), 0, "empty tranche");
        _deposit(ALICE, 1_000e18);
        assertEq(
            rlens.trancheShares(address(vault)),
            tr.userTranches(address(vault), ASSET, false),
            "trancheShares == Transmuter.userTranches"
        );
        assertEq(rlens.trancheShares(address(vault)), 1_000e18, "vault holds senior shares");
    }



    // ================================================================
    // Frozen-split accumulator + compound crank + claim roll
    // ================================================================

    function _harnessDeposit(LqBidderVaultHarness h, address u, uint256 amt) internal {
        vm.startPrank(u);
        cdt.approve(address(h), amt);
        h.deposit(amt, u);
        vm.stopPrank();
    }

    /// @dev Park the harness (floor > q2 ceiling) with unsellable execution,
    ///      then crank once: the free collateral accrues at a frozen split.
    function _parkAndAccrue(LqBidderVaultHarness h) internal {
        v3.setOutBps(8_000); // 20% slippage: even tier 10 (90.9% floor) fails
        h.compound();
    }

    /// @notice Crank SUCCESS: proceeds net of the gain-basis fee compound into
    ///         the tranche. Fee = out·P/(100+P)·bps — of the PREMIUM SHARE,
    ///         never gross: at low tiers a gross-basis fee exceeds the entire
    ///         gain (fee on turnover), which the simulation showed turns the
    ///         vault NAV-negative.
    function test_compound_sellsAndCompoundsWithGainBasisFee() public {
        LqBidderVaultHarness h = _harness(2e15); // floor tier 1
        _harnessDeposit(h, ALICE, 1_000e18);
        v3.setOutBps(9_950); // 0.5% slippage clears the tier-1 floor
        uint256 stakeBefore = rlens.trancheShares(address(h));
        uint256 navBefore = h.totalAssets();

        address cranker = address(0xC7A17);
        vm.prank(cranker);
        (uint256 compounded, uint256 fee) = h.compound();

        uint256 out = 995e18; // 1000 collateral at 0.5% slippage, 1:1 oracle
        uint256 wantFee = ((out * 1) / 101) * 300 / 10_000; // gain-basis, tier 1
        assertEq(fee, wantFee, "fee = 3% of the premium share only");
        assertEq(cdt.balanceOf(cranker), wantFee, "cranker paid in CDT");
        assertEq(compounded, out - wantFee, "net proceeds compounded");
        assertEq(rlens.trancheShares(address(h)) - stakeBefore, out - wantFee, "net STAKED into the tranche");
        assertGt(h.totalAssets(), navBefore, "NAV grew - the fill round-trip closed");
        assertEq(coll.balanceOf(address(h)), 0, "collateral consumed");
    }

    /// @notice Crank PARKED: nothing profitable at any queue tier, so the
    ///         collateral accrues to holders of record; cranker is paid in
    ///         collateral ("pay even if it fails" - accrual is real work).
    function test_compound_accruesAtFrozenSplitWhenParked() public {
        LqBidderVaultHarness h = _harness(1e17); // 10%+margin -> floor 12 > ceiling 10
        _harnessDeposit(h, ALICE, 1_000e18);
        assertTrue(h.noProfitableTier(), "parked from bootstrap");

        address cranker = address(0xC7A18);
        v3.setOutBps(8_000);
        vm.prank(cranker);
        (, uint256 fee) = h.compound();

        uint256 wantFee = ((uint256(1_000e18) * 10) / 110) * 300 / 10_000; // ceiling-tier gain basis
        assertEq(fee, wantFee, "collateral fee on accrual");
        assertEq(coll.balanceOf(cranker), wantFee, "cranker paid in COLLATERAL");
        uint256 amt = 1_000e18 - wantFee;
        assertEq(h.totalPendingCollateral(), amt, "earmarked for holders");
        assertEq(h.accClaimPerShareWad(), (amt * 1e18) / h.totalSupply(), "frozen per-share split");
    }

    /// @notice Crank HELD (failure but profitable tiers remain): NO fee — else
    ///         a bot spam-cranks through a bad-liquidity window bleeding the
    ///         vault — and the ratchet does the adapting.
    function test_compound_holdsWithoutFeeWhileTiersRemain() public {
        LqBidderVaultHarness h = _harness(2e15);
        _harnessDeposit(h, ALICE, 1_000e18);
        v3.setOutBps(9_700); // fails tier-1 floor, but tiers 2..10 remain

        address cranker = address(0xC7A19);
        vm.prank(cranker);
        (uint256 compounded, uint256 fee) = h.compound();
        assertEq(compounded + fee, 0, "no value moved, no fee");
        assertEq(h.tierFloorRatchet(), 2, "failure still taught the ratchet");
        assertEq(h.totalPendingCollateral(), 0, "nothing accrued");
        // Spam: repeat cranks stay free.
        vm.prank(cranker);
        (, uint256 fee2) = h.compound();
        assertEq(fee2, 0, "spam cranking earns nothing");
    }

    /// @notice OVERCLAIM GUARD: a depositor arriving AFTER an accrual gets
    ///         none of it; the holder of record gets all of it. This is the
    ///         property the whole accumulator exists for.
    function test_claims_newDepositorCannotClaimPriorAccrual() public {
        LqBidderVaultHarness h = _harness(1e17);
        _harnessDeposit(h, ALICE, 1_000e18);
        _parkAndAccrue(h); // accrues to ALICE alone
        uint256 amt = h.totalPendingCollateral();

        _harnessDeposit(h, BOB, 1_000e18); // BOB arrives AFTER

        vm.prank(BOB);
        vm.expectRevert(LqBidderVault.NothingToClaim.selector);
        h.claimPending(false);

        vm.prank(ALICE);
        (uint256 got,) = h.claimPending(false);
        // Settlement floors at 1e9-wei granularity (supply 1e27 vs WAD scaling);
        // dust stays earmarked forever — never overpaid.
        assertLe(got, amt, "never overpays");
        assertApproxEqAbs(got, amt, 1e9 + 1, "holder of record takes the whole accrual");
        assertEq(coll.balanceOf(ALICE), got, "raw collateral delivered");
    }

    /// @notice TRANSFER-SAFETY: settling inside `_update` means entitlement
    ///         follows whoever held at accrual — a transfer moves FUTURE
    ///         accrual to the receiver but never the past.
    function test_claims_transferDoesNotMoveEarnedAccrual() public {
        LqBidderVaultHarness h = _harness(1e17);
        _harnessDeposit(h, ALICE, 1_000e18);
        _parkAndAccrue(h);
        uint256 epoch1 = h.totalPendingCollateral();

        // NB: cache the balance BEFORE the prank — `h.balanceOf` in the arg
        // list is itself a call and would consume the prank.
        uint256 aliceBal = h.balanceOf(ALICE);
        vm.prank(ALICE);
        h.transfer(BOB, aliceBal); // settles BOTH sides first

        vm.prank(OWNER);
        coll.mint(address(h), 1_000e18); // second lot arrives
        _parkAndAccrue(h);
        uint256 epoch2 = h.totalPendingCollateral() - epoch1;

        vm.prank(ALICE);
        (uint256 aGot,) = h.claimPending(false);
        vm.prank(BOB);
        (uint256 bGot,) = h.claimPending(false);
        assertApproxEqAbs(aGot, epoch1, 1e9 + 1, "ALICE keeps what accrued while SHE held");
        assertApproxEqAbs(bGot, epoch2, 1e9 + 1, "BOB gets only what accrued after the transfer");
        assertLe(aGot + bGot, epoch1 + epoch2, "conservation: floor dust never overpays");
    }

    /// @notice CLAIM-AS-SHARES: the claimant's slice sells through the floored
    ///         path and mints shares at the PRE-deposit rate — compounding
    ///         recovered for them personally, zero dilution for anyone else.
    function test_claims_rollIntoSharesWithoutDilutingOthers() public {
        LqBidderVaultHarness h = _harness(1e17);
        _harnessDeposit(h, ALICE, 1_000e18);
        _harnessDeposit(h, BOB, 1_000e18);
        _parkAndAccrue(h);

        // Conditions recover; BOB rolls his half into shares.
        v3.setOutBps(9_950);
        uint256 bobSharesBefore = h.balanceOf(BOB);
        uint256 aliceValueBefore = h.previewRedeem(h.balanceOf(ALICE));
        vm.prank(BOB);
        (, uint256 minted) = h.claimPending(true);
        assertGt(minted, 0, "shares minted for the claimant");
        assertEq(h.balanceOf(BOB) - bobSharesBefore, minted, "minted to BOB");
        assertGe(h.previewRedeem(h.balanceOf(ALICE)), aliceValueBefore, "ALICE not diluted");

        // While parked-bad, a swap-roll REVERTS whole rather than part-filling.
        v3.setOutBps(8_000);
        vm.prank(ALICE);
        vm.expectRevert(LqBidderVault.ClaimSwapFailed.selector);
        h.claimPending(true);
        vm.prank(ALICE);
        h.claimPending(false); // escape hatch always works
    }

    // ================================================================
    // Premium loop CLOSED — failures ratchet the tier, successes teach
    // ================================================================

    /// @dev Harness on q2 (maxPremium 10) with a chosen bootstrap; ladder {1,2}.
    function _harness(uint256 bootstrapWad) internal returns (LqBidderVaultHarness h) {
        uint256[] memory t = new uint256[](2);
        uint256[] memory w = new uint256[](2);
        t[0] = 1;
        t[1] = 2;
        w[0] = 6e17;
        w[1] = 4e17;
        h = new LqBidderVaultHarness(
            LqBidderVault.Params({
                transmuter: address(tr),
                cdt: address(cdt),
                trancheAsset: ASSET,
                junior: false,
                registry: address(0),
                liqQueue: address(q2),
                sellRouter: address(sellRouter),
                crankFeeBps: 300,
                slippageBootstrapWad: bootstrapWad,
                slippageAlphaWad: 2e17,
                slippageMarginWad: 5e15,
                name: "h",
                symbol: "h",
                tiers: t,
                weights: w
            })
        );
        vm.prank(OWNER);
        coll.mint(address(h), 1_000e18);
    }

    /// @notice DEADLOCK REGRESSION — the reason the failure path exists.
    ///
    ///         Before it, the EMA learned only from SUCCESSFUL sales while the
    ///         sale floor was derived from the EMA: bootstrap too optimistic ⇒
    ///         every sale reverts at the floor ⇒ no success ⇒ the estimate
    ///         never moves ⇒ locked forever, in a contract with NO owner and NO
    ///         setter. The vault never lost money — it just never compounded
    ///         again.
    ///
    ///         A failed sale is an exact fact, not a noisy estimate: reverting
    ///         at tier L's break-even PROVES the minimum profitable tier is
    ///         ≥ L+1. So each failure lifts the floor one tier until a sale
    ///         clears, then the ratchet releases and realized observations
    ///         drive the EMA.
    ///
    ///         Walk (bootstrap 0.2%, margin 0.5% ⇒ floor tier 1; true
    ///         slippage 3% ⇒ V3 returns 97%):
    ///           t1: floor 100/101 = 99.01% > 97% → fail → ratchet 2
    ///           t2: floor 100/102 = 98.04% > 97% → fail → ratchet 3
    ///           t3: floor 100/103 = 97.09% > 97% → fail → ratchet 4
    ///           t4: floor 100/104 = 96.15% ≤ 97% → SUCCESS
    function test_premiumLoop_ratchetEscapesBootstrapDeadlock() public {
        LqBidderVaultHarness h = _harness(2e15);
        v3.setOutBps(9_700); // true slippage 3%
        assertEq(h.currentTierFloor(), 1, "bootstrap floor is tier 1");

        // Three failures, each ratcheting exactly one tier.
        for (uint256 want = 2; want <= 4; want++) {
            uint256 out = h.attemptSale(1_000e18);
            assertEq(out, 0, "unprofitable sale refused");
            assertEq(h.tierFloorRatchet(), want, "ratchet stepped one tier");
            assertEq(coll.balanceOf(address(h)), 1_000e18, "collateral held, not dumped");
            assertEq(coll.allowance(address(h), address(sellRouter)), 0, "no approve residue");
        }
        assertEq(cdt.balanceOf(address(h)), 0, "no CDT yet");

        // Fourth attempt clears at tier 4's floor.
        uint256 sold = h.attemptSale(1_000e18);
        assertEq(sold, 970e18, "sold at the real 3% slippage");
        assertEq(cdt.balanceOf(address(h)), 970e18, "CDT actually received");
        assertEq(coll.balanceOf(address(h)), 0, "collateral consumed");
        assertEq(h.tierFloorRatchet(), 0, "ratchet released on success");
        // EMA absorbed the realized 3%: 0.002*0.8 + 0.03*0.2 = 0.0076.
        assertEq(h.slippageEmaWad(), 76e14, "EMA fed by the REAL observation");
        assertEq(h.currentTierFloor(), 2, "floor now EMA-driven (1.26% -> tier 2)");
    }

    /// @notice The loop CONVERGES: after enough sales the EMA reaches the true
    ///         cost and the floor stabilises at the correct tier — later
    ///         attempts succeed first try, no oscillation left.
    function test_premiumLoop_convergesToTrueSlippage() public {
        LqBidderVaultHarness h = _harness(2e15);
        v3.setOutBps(9_700); // true slippage 3% -> correct floor is tier 4

        uint256 successes;
        uint256 lateFailures;
        for (uint256 round = 0; round < 30; round++) {
            if (coll.balanceOf(address(h)) == 0) {
                vm.prank(OWNER);
                coll.mint(address(h), 1_000e18);
            }
            uint256 out = h.attemptSale(1_000e18);
            if (out > 0) successes++;
            if (round >= 25 && out == 0) lateFailures++;
        }
        assertGt(successes, 15, "loop is productive, not thrashing");
        assertEq(lateFailures, 0, "converged: late attempts all clear");
        assertEq(h.currentTierFloor(), 4, "settled at the correct tier for 3%");
        assertApproxEqAbs(h.slippageEmaWad(), 3e16, 5e15, "EMA near the true 3%");
    }

    /// @notice An oracle-unsafe quote says NOTHING about slippage: no sale, no
    ///         ratchet, no EMA movement. Treating it as a slippage failure
    ///         would let a stale oracle walk the tier to the ceiling.
    function test_premiumLoop_oracleUnsafeIsNotASlippageObservation() public {
        LqBidderVaultHarness h = _harness(2e15);
        orc.setUnsafe(ASSET, true);

        uint256 out = h.attemptSale(1_000e18);
        assertEq(out, 0, "no sale at an unknown price");
        assertEq(h.tierFloorRatchet(), 0, "ratchet untouched");
        assertEq(h.slippageEmaWad(), 2e15, "EMA untouched");
        assertEq(coll.balanceOf(address(h)), 1_000e18, "collateral held");
    }

    /// @notice When even the queue's top tier cannot clear execution cost, the
    ///         ratchet parks one past the ceiling and the vault HOLDS — no
    ///         further ratcheting, no dumping, no revert. Self-heals because a
    ///         later successful sale (conditions improved) releases the ratchet.
    function test_premiumLoop_ratchetCapsAtQueueCeilingAndHolds() public {
        LqBidderVaultHarness h = _harness(2e15);
        v3.setOutBps(0); // catastrophic: every sale fails

        // Ratchet climbs 2..11 (one past q2's maxPremium 10), then parks.
        for (uint256 i = 0; i < 10; i++) h.attemptSale(1_000e18);
        assertEq(h.tierFloorRatchet(), 11, "parked one past the ceiling");
        assertTrue(h.noProfitableTier(), "correctly reads as nothing-profitable");

        uint256 before = h.tierFloorRatchet();
        assertEq(h.attemptSale(1_000e18), 0, "held, not sold");
        assertEq(h.tierFloorRatchet(), before, "park is a fixed point, not a climb");
        assertEq(coll.balanceOf(address(h)), 1_000e18, "collateral retained throughout");

        // Conditions improve -> a sale clears at the (clamped) ceiling floor
        // and the ratchet releases: the parked state is not a dead end.
        v3.setOutBps(9_950);
        uint256 out = h.attemptSale(1_000e18);
        assertEq(out, 995e18, "recovered sale clears");
        assertEq(h.tierFloorRatchet(), 0, "ratchet released - self-healed");
    }


    /// @notice DUST-DONATION KILL REGRESSION. `expected = 1 wei` makes the sale
    ///         floor round to 0, the V3 swap output 0, and `0 >= 0` "succeed" —
    ///         so without a floor on observation size, `_observeSlippage`
    ///         records 100% slippage, the EMA spikes past the queue ceiling,
    ///         the vault stops bidding, wins nothing, and — with nothing left
    ///         to sell — has NO future observation to ever recover. One donated
    ///         wei would brick an ownerless vault FOREVER.
    ///
    ///         Below `MIN_EMA_SAMPLE` a sale still disposes of the wei but is
    ///         premium-loop-inert: no EMA update, no ratchet release.
    function test_premiumLoop_dustDonationCannotPoisonTheLoop() public {
        LqBidderVaultHarness h = _harness(2e15);
        v3.setOutBps(9_700);

        // Burn the fixture's collateral so ONLY the donated dust is held.
        vm.startPrank(OWNER);
        coll.grantRole(coll.BURNER_ROLE(), OWNER);
        coll.burn(address(h), 1_000e18);
        coll.mint(address(h), 1); // the attack: one donated wei
        vm.stopPrank();

        uint256 emaBefore = h.slippageEmaWad();
        h.attemptSale(1);
        assertEq(h.slippageEmaWad(), emaBefore, "dust sale observed NOTHING");
        assertEq(h.currentTierFloor(), 1, "floor unmoved - vault still bids");

        // Dust FAILURES are equally inert: a sub-sample lot reverting below
        // its floor is not evidence about execution cost, so it must not
        // ratchet. Without this, an attacker donates 1e14-wei lots during a
        // bad-liquidity window and walks the ratchet up for near-zero cost.
        v3.setOutBps(0);
        h.attemptSale(1e14); // dust lot, swap reverts below floor
        assertEq(h.tierFloorRatchet(), 0, "dust failure cannot ratchet");
        v3.setOutBps(9_700);

        // And the mirror image: dust cannot RELEASE a legitimate ratchet either
        // (else a wei donation un-parks a vault that parked for good reason).
        vm.prank(OWNER);
        coll.mint(address(h), 1_000e18);
        v3.setOutBps(0);
        h.attemptSale(1_000e18); // real failure -> ratchet 2
        assertEq(h.tierFloorRatchet(), 2, "legitimate ratchet in place");
        v3.setOutBps(10_000);
        h.attemptSale(1); // dust "success"
        assertEq(h.tierFloorRatchet(), 2, "dust cannot release the ratchet");
    }

    /// @notice Gas-shaping guard: an attempt without enough gas for any
    ///         plausible swap must revert OUTRIGHT, not run — otherwise a
    ///         caller could make the inner swap OOG (swallowed by try/catch)
    ///         while the outer frame survives, forging a fake "slippage
    ///         failure" and ratcheting the tier for free.
    function test_premiumLoop_gasShapingCannotForgeFailures() public {
        LqBidderVaultHarness h = _harness(2e15);
        vm.expectRevert(LqBidderVault.InsufficientGasForSale.selector);
        h.attemptSale{gas: 450_000}(1_000e18);
        assertEq(h.tierFloorRatchet(), 0, "no forged ratchet");
    }

    /// @notice A sub-0.1% slippage margin is rejected at construction. The
    ///         margin is the vault's MINIMUM PROFIT PER FILL (the lowest rung
    ///         bids ceil(breakEven+margin)), the guarantee that the failure
    ///         ratchet makes strict progress, and the damper on tier-boundary
    ///         oscillation — a dust value defeats all three, permanently, in a
    ///         contract with no owner.
    function test_constructor_rejectsDustMargin() public {
        uint256[] memory t = new uint256[](1);
        uint256[] memory w = new uint256[](1);
        t[0] = 1;
        w[0] = 1e18;
        LqBidderVault.Params memory p = LqBidderVault.Params({
            transmuter: address(tr),
            cdt: address(cdt),
            trancheAsset: ASSET,
            junior: false,
            registry: address(0),
            liqQueue: address(q2),
            sellRouter: address(sellRouter),
            crankFeeBps: 300,
            slippageBootstrapWad: 2e15,
            slippageAlphaWad: 2e17,
            slippageMarginWad: 9e14, // below the 1e15 floor
            name: "x",
            symbol: "x",
            tiers: t,
            weights: w
        });
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        new LqBidderVault(p);
    }

    // ================================================================
    // elect toggles the rule tier ladder
    // ================================================================

    function test_elect_togglesRuleLadder() public {
        _deposit(ALICE, 1_000e18);

        vault.elect(); // permissionless

        // 60/40 split of the pooled 1000 shares.
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 1), 600e18, "tier-1 = 60%");
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 2), 400e18, "tier-2 = 40%");
        // Aggregate virtual depth reached the LQ registry (F2).
        assertEq(reg.beliefOf(ASSET, 1), 600e18, "registry depth tier-1");
        assertEq(reg.beliefOf(ASSET, 2), 400e18, "registry depth tier-2");

        // A second deposit + re-elect tops the election up to the new stake.
        _deposit(ALICE, 1_000e18);
        vault.elect();
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 1), 1_200e18, "topped up");
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 2), 800e18);
    }

    function test_elect_revertsWhenLqRegistryUnwired() public {
        // Fresh transmuter with no LQ registry wired.
        Transmuter t2 = new Transmuter(OWNER, GOV, _defaultConfig(), cdt, paired);
        uint256[] memory tiers = new uint256[](1);
        uint256[] memory weights = new uint256[](1);
        tiers[0] = 1;
        weights[0] = 1e18;
        LqBidderVault v2 = new LqBidderVault(
            LqBidderVault.Params({
                transmuter: address(t2),
                cdt: address(cdt),
                trancheAsset: ASSET,
                junior: false,
                registry: address(0),
                liqQueue: address(q),
                sellRouter: address(sellRouter),
                crankFeeBps: 300,
                slippageBootstrapWad: 2e16,
                slippageAlphaWad: 2e17,
                slippageMarginWad: 5e15,
                name: "x",
                symbol: "x",
                tiers: tiers,
                weights: weights
            })
        );
        vm.expectRevert(LqBidderVault.LqRegistryNotWired.selector);
        v2.elect();
    }

    // ================================================================
    // share-rate appreciation flows to depositor NAV
    // ================================================================

    function test_shareRateAppreciation_flowsToNav() public {
        _deposit(ALICE, 1_000e18);
        uint256 navBefore = vault.totalAssets();

        // Liquidation premium arrives as addRevenue → total_staked rises → the
        // tranche share rate rises → the wrapper's NAV rises AUTOMATICALLY.
        _addRevenue(100e18);

        assertApproxEqAbs(vault.totalAssets(), navBefore + 100e18, 1, "NAV += premium");
        // The share rate rose: ALICE's shares now redeem for more CDT.
        assertGt(vault.convertToAssets(vault.balanceOf(ALICE)), navBefore, "per-share NAV up");
    }

    // ================================================================
    // withdraw exits pro-rata (at appreciated NAV)
    // ================================================================

    function test_withdraw_exitsProRataAtAppreciatedNav() public {
        _deposit(ALICE, 1_000e18);
        vault.elect();
        _addRevenue(100e18); // NAV → ~1100

        uint256 claim = vault.maxWithdraw(ALICE);
        assertApproxEqAbs(claim, 1_100e18, 2, "full claim == appreciated NAV");

        uint256 balBefore = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        vault.withdraw(550e18, ALICE, ALICE); // withdraw half the value

        assertApproxEqAbs(cdt.balanceOf(ALICE) - balBefore, 550e18, 2, "served in CDT");
        // Tranche position halved; LQ election deflated pro-rata.
        assertApproxEqAbs(vault.totalAssets(), 550e18, 3, "half remains");
        assertLt(tr.lqElected(address(vault), ASSET, false, ASSET, 1), 600e18, "election deflated");
    }

    // ================================================================
    // protocol % paid + recorded on realized gain
    // ================================================================

    /// @notice An LQ bidder takes NO protocol fee — `settleProtocolPayment` was
    ///         removed, so nothing is ever paid or recorded. Fees belong on the
    ///         deployment-venue wrapper, which is a separate contract.
    ///
    ///         Share-rate gains still accrue to depositors in full; this asserts
    ///         the gain lands in NAV and that no slice of it is skimmed.
    function test_noProtocolFeeIsTaken() public {
        _deposit(ALICE, 1_000e18);
        uint256 navBefore = vault.totalAssets();
        uint256 rdBefore = cdt.balanceOf(REVDIST);

        _addRevenue(100e18);

        assertApproxEqAbs(vault.totalAssets() - navBefore, 100e18, 2, "the whole gain is depositors'");
        assertEq(cdt.balanceOf(REVDIST), rdBefore, "revdist received nothing");
        assertEq(curReg.recorded(address(vault)), 0, "no payment recorded");
    }

    /// @notice The vault declares a ZERO rate to the registry, so it does not
    ///         misrank against curator vaults that genuinely charge.
    function test_syncDeclaredRate_declaresZero() public {
        vault.syncDeclaredRate();
        assertEq(curReg.declared(address(vault)), 0, "declared rate is zero");
    }

    // ================================================================
    // zero discretion
    // ================================================================

    function test_ruleParamsImmutable() public view {
        assertEq(vault.trancheAsset(), ASSET);
        assertEq(vault.junior(), false);
        assertEq(vault.totalWeight(), 1e18);
        // No owner/guardian/setter exists — the ladder and tranche are fixed
        // for the life of the contract.
    }
}
