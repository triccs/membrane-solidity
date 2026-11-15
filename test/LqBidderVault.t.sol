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
import {RuleVaultLens} from "../contracts/lens/RuleVaultLens.sol";
import {UniswapV3SellWallRouter, ISwapRouter} from "../contracts/UniswapV3SellWallRouter.sol";

/// @dev Minimal listed-curator-registry stand-in for the surface the
///      LqBidderVault actually pushes to: isListed / recordPayment /
///      declareRate.
///
///      NO AUM SURFACE, DELIBERATELY (T3/R15). The mock used to carry an
///      `aum`/`inflow`/`outflow` flow ledger with `creditAum(uint256)` /
///      `debitAum(uint256)` entrypoints keyed on `msg.sender`, mirroring the
///      vault's self-report. That seam is GONE: the tracked-AUM ledger is
///      organ-written by `CuratorAllocator`, the registry rejects any caller
///      that is not that organ, and `ICuratorRegistryLite`
///      (contracts/vaults/rulevaults/LqBidderVault.sol) no longer declares
///      either function. Keeping the stubs would have compiled — they were
///      never interface members — while asserting, in a mock, that a vault may
///      still write its own denominator. That is exactly the claim the design
///      removed, so the stubs are removed with it.
contract MockLiteRegistry is ICuratorRegistryLite {
    mapping(address => bool) public listed;
    mapping(address => uint256) public recorded;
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

/// @dev Exposes `_attemptSale` so the sale floor can be driven directly, against
///      the REAL vault + REAL UniswapV3SellWallRouter (§7.2) — only the V3 pool
///      and the oracle are doubles, both external dependencies.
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
///         withdraw exits pro-rata; the STATIC tier ladder + DUAL-CRANK exit
///         (swap ∥ Dutch auction) shipped by owner ruling 2026-09-02
///         (docs/LQBIDDER-STATIC-TIER-DUAL-CRANK-DESIGN.md).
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
    RuleVaultLens internal rlens;
    /// @dev Second queue with a HIGHER premium ceiling (10 vs the fixture's 3)
    ///      so harnessed ladders have room above tier 3.
    LiqQueue internal q2;
    LiquidationEscrow internal esc2;

    uint256 internal constant PROTOCOL_RATE = 1e17; // 10%

    function setUp() public virtual override {
        super.setUp();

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
        q.addQueue(ASSET, 12, 1_000_000e18, IERC20(address(coll)));
        reg.initialize(address(adapter));
        reg.setLiquidator(address(q));
        reg.setVirtualSeeder(address(tr));
        tr.setLqRegistry(address(reg));
        tr.setLiquidationConsumer(address(q));
        q.setLqBackstop(address(reg), address(tr));
        vm.stopPrank();

        curReg = new MockLiteRegistry();

        // --- sale rig: oracle + V3 doubles behind the REAL router ---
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
        q2.addQueue(ASSET, 19, 1_000_000e18, IERC20(address(coll)));
        cdt.grantRole(cdt.MINTER_ROLE(), address(v3));
        coll.grantRole(coll.MINTER_ROLE(), OWNER);
        sellRouter.setSwapConfig(address(coll), ASSET, abi.encodePacked(address(coll), uint24(3000), address(cdt)));
        vm.stopPrank();

        rlens = new RuleVaultLens();

        // Tier ladder: 60% tier-1, 40% tier-2 (immutable at construction). Both
        // rungs sit within queue `q`'s maxPremium (3); lowest rung == 1.
        uint256[] memory tiers = new uint256[](2);
        uint256[] memory weights = new uint256[](2);
        tiers[0] = 10; // Q68 grid: slot 10 = 1 %
        tiers[1] = 11; // slot 11 = 2 %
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
                // Dutch-auction exit leg (owner ruling 2026-09-02): kick at
                // 1.3x the take-time oracle, decaying over 1 day to the sale floor.
                auctionStartMultWad: 13e17,
                auctionDuration: 1 days,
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

    /// @dev Mint fresh CDT to `who` (OWNER holds MembraneToken minter role).
    function _fundCdt(address who, uint256 amount) internal {
        vm.prank(OWNER);
        cdt.mint(who, amount);
    }

    // ================================================================
    // deposit → enterVault
    // ================================================================

    function test_deposit_entersTrancheAsTheUser() public {
        _deposit(ALICE, 1_000e18);

        // The wrapper holds the tranche stake (HP-49: the wrapper IS the user).
        assertEq(tr.userTranches(address(vault), ASSET, false), 1_000e18, "vault holds senior shares");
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
        assertEq(tr.userTranches(address(vault), ASSET, false), 1_000e18, "tranche position unchanged by transfers");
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
    // Static ladder — lens sale floor from the immutable lowest rung
    // ================================================================

    /// @notice The adaptive premium loop (EMA / ratchet / `effectiveTiers`) was
    ///         DELETED (owner ruling 2026-09-02, §1). The sale floor is now the
    ///         static `value·100/(100+lowestTier)` — re-served by the lens off
    ///         the vault's immutable `lowestTier` (the on-chain `_attemptSale`
    ///         re-derives the same formula inline). Fixture lowest rung == 1.
    function test_lens_saleFloorAndTrancheShares() public {
        _deposit(ALICE, 1_000e18);

        assertEq(vault.lowestTier(), 10, "lowest rung is tier 1");
        assertEq(
            rlens.saleFloorFor(address(vault), 1_000e18),
            (uint256(1_000e18) * 100) / 101,
            "static tier-1 sale floor via the lens"
        );
        // The lens re-serves the retired `trancheShares` view off the public
        // Transmuter mapping keyed by the vault's immutables.
        assertEq(
            rlens.trancheShares(address(vault)),
            tr.userTranches(address(vault), ASSET, false),
            "lens re-serves the tranche share balance"
        );
        assertEq(rlens.trancheShares(address(vault)), 1_000e18, "== the pooled stake");
    }

    // ================================================================
    // elect toggles the rule tier ladder (used AS-AUTHORED, no lift)
    // ================================================================

    function test_elect_togglesRuleLadder() public {
        _deposit(ALICE, 1_000e18);

        vault.elect(); // permissionless

        // 60/40 split of the pooled 1000 shares.
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 10), 600e18, "tier-1 = 60%");
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 11), 400e18, "tier-2 = 40%");
        // Aggregate virtual depth reached the LQ registry (F2).
        assertEq(reg.beliefOf(ASSET, 10), 600e18, "registry depth tier-1");
        assertEq(reg.beliefOf(ASSET, 11), 400e18, "registry depth tier-2");

        // A second deposit + re-elect tops the election up to the new stake.
        _deposit(ALICE, 1_000e18);
        vault.elect();
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 10), 1_200e18, "topped up");
        assertEq(tr.lqElected(address(vault), ASSET, false, ASSET, 11), 800e18);
    }

    function test_elect_revertsWhenLqRegistryUnwired() public {
        // Fresh transmuter with no LQ registry wired.
        Transmuter t2 = new Transmuter(OWNER, GOV, _defaultConfig(), cdt, paired);
        uint256[] memory tiers = new uint256[](1);
        uint256[] memory weights = new uint256[](1);
        tiers[0] = 10; // Q68 grid: slot 10 = 1 %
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
                auctionStartMultWad: 13e17,
                auctionDuration: 1 days,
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
    // Constructor rejections — static-ladder deploy check (§1)
    // ================================================================

    /// @dev A valid Params literal for construction tests: queue `q` (maxPremium
    ///      3), ladder {1,2}, lowest rung 1, auction curve 1.3x over 1 day.
    function _baseParams() internal view returns (LqBidderVault.Params memory p) {
        uint256[] memory t = new uint256[](2);
        uint256[] memory w = new uint256[](2);
        t[0] = 10; // Q68 grid: slot 10 = 1 %
        t[1] = 11; // slot 11 = 2 %
        w[0] = 6e17;
        w[1] = 4e17;
        p = LqBidderVault.Params({
            transmuter: address(tr),
            cdt: address(cdt),
            trancheAsset: ASSET,
            junior: false,
            registry: address(0),
            liqQueue: address(q),
            sellRouter: address(sellRouter),
            crankFeeBps: 300,
            auctionStartMultWad: 13e17,
            auctionDuration: 1 days,
            name: "x",
            symbol: "x",
            tiers: t,
            weights: w
        });
    }

    /// @notice A rung above the queue's per-asset `maxPremium` must fail at
    ///         DEPLOY. With no adaptive clamp the queue would silently reject it
    ///         forever, so the check moves to construction (§1 new check).
    function test_constructor_rejectsRungAboveQueueCeiling() public {
        LqBidderVault.Params memory p = _baseParams();
        p.tiers[1] = 13; // queue `q` caps maxPremium at slot 12
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        new LqBidderVault(p);
    }

    /// @notice A rung below MIN_PREMIUM (1) — tier 0 — is rejected at deploy.
    function test_constructor_rejectsZeroRung() public {
        LqBidderVault.Params memory p = _baseParams();
        p.tiers[0] = 0;
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        new LqBidderVault(p);
    }

    /// @notice The queue must EXIST for the trancheAsset: an unregistered asset
    ///         has no `maxPremium` to bound the ladder against.
    function test_constructor_rejectsNonexistentQueue() public {
        LqBidderVault.Params memory p = _baseParams();
        p.trancheAsset = bytes32("no-queue-here");
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        new LqBidderVault(p);
    }

    /// @notice `auctionStartMultWad` is CAP-bounded (WAD < m <= 2·WAD): a <=1x
    ///         start fills instantly at zero premium; too high stalls discovery.
    function test_constructor_rejectsBadAuctionStartMult() public {
        LqBidderVault.Params memory pLow = _baseParams();
        pLow.auctionStartMultWad = 1e18; // == WAD, not strictly above
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        new LqBidderVault(pLow);

        LqBidderVault.Params memory pHigh = _baseParams();
        pHigh.auctionStartMultWad = 2e18 + 1; // above 2·WAD
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        new LqBidderVault(pHigh);
    }

    /// @notice `auctionDuration` is CAP-bounded to [1 hours, 3 days]: too short
    ///         routes everything in-kind; too long locks collateral out of the
    ///         swap crank for a whole stress episode.
    function test_constructor_rejectsBadAuctionDuration() public {
        LqBidderVault.Params memory pShort = _baseParams();
        pShort.auctionDuration = 1 hours - 1;
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        new LqBidderVault(pShort);

        LqBidderVault.Params memory pLong = _baseParams();
        pLong.auctionDuration = 3 days + 1;
        vm.expectRevert(LqBidderVault.BadLadder.selector);
        new LqBidderVault(pLong);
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
        assertLt(tr.lqElected(address(vault), ASSET, false, ASSET, 10), 600e18, "election deflated");
    }

    // ================================================================
    // protocol % paid + recorded on realized gain — there is NONE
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
        // The static ladder + auction curve are fixed for the life of the
        // contract — no owner/guardian/setter exists to move them.
        assertEq(vault.lowestTier(), 10, "lowest rung anchors the sale floor");
        assertEq(vault.auctionStartMultWad(), 13e17, "kick multiplier immutable");
        assertEq(vault.auctionDuration(), 1 days, "decay window immutable");
    }

    // ================================================================
    // Swap crank (compound) + frozen-split claim roll
    // ================================================================

    /// @dev Harness on q2 (maxPremium 10) with ladder {1,2}; lowest rung 1. The
    ///      constructor seeds it with 1000e18 of "won" collateral to sell/auction.
    function _harness() internal returns (LqBidderVaultHarness h) {
        uint256[] memory t = new uint256[](2);
        uint256[] memory w = new uint256[](2);
        t[0] = 10; // Q68 grid: slot 10 = 1 %
        t[1] = 11; // slot 11 = 2 %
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
                auctionStartMultWad: 13e17,
                auctionDuration: 1 days,
                name: "h",
                symbol: "h",
                tiers: t,
                weights: w
            })
        );
        vm.prank(OWNER);
        coll.mint(address(h), 1_000e18);
    }

    function _harnessDeposit(LqBidderVaultHarness h, address u, uint256 amt) internal {
        vm.startPrank(u);
        cdt.approve(address(h), amt);
        h.deposit(amt, u);
        vm.stopPrank();
    }

    /// @dev Accrue the harness's free collateral to holders of record via the
    ///      NEW in-kind path: kick an auction into an unsellable market, let it
    ///      run its whole window unfilled, then hand the remainder to holders.
    ///      This replaces the deleted `noProfitableTier()`-triggered accrual.
    function _parkAndAccrue(LqBidderVaultHarness h) internal {
        v3.setOutBps(8_000); // 20% slippage: nobody clears the floor, no take lands
        h.kickAuction();
        skip(h.auctionDuration() + 1); // price walked start→floor with no fill
        h.distributeInKind();
    }

    /// @notice Swap crank SUCCESS: proceeds net of the gain-basis fee compound
    ///         into the tranche. Fee = out·L/(100+L)·bps — of the PREMIUM SHARE
    ///         at the LOWEST rung, never gross: at low tiers a gross-basis fee
    ///         exceeds the entire gain (fee on turnover), which the simulation
    ///         showed turns the vault NAV-negative.
    function test_compound_sellsAndCompoundsWithGainBasisFee() public {
        LqBidderVaultHarness h = _harness();
        _harnessDeposit(h, ALICE, 1_000e18);
        v3.setOutBps(9_950); // 0.5% slippage clears the tier-1 floor (100/101)
        uint256 stakeBefore = tr.userTranches(address(h), ASSET, false);
        uint256 navBefore = h.totalAssets();

        address cranker = address(0xC7A17);
        vm.prank(cranker);
        (uint256 compounded, uint256 fee) = h.compound();

        uint256 out = 995e18; // 1000 collateral at 0.5% slippage, 1:1 oracle
        uint256 wantFee = ((out * 1) / 101) * 300 / 10_000; // gain-basis, lowest rung 1
        assertEq(fee, wantFee, "fee = 3% of the premium share only");
        assertEq(cdt.balanceOf(cranker), wantFee, "cranker paid in CDT");
        assertEq(compounded, out - wantFee, "net proceeds compounded");
        assertEq(tr.userTranches(address(h), ASSET, false) - stakeBefore, out - wantFee, "net STAKED into the tranche");
        assertGt(h.totalAssets(), navBefore, "NAV grew - the fill round-trip closed");
        assertEq(coll.balanceOf(address(h)), 0, "collateral consumed");
    }

    /// @notice Swap crank HELD (sale fails below the floor): NO fee — else a bot
    ///         spam-cranks through a bad-liquidity window bleeding the vault —
    ///         and nothing accrues. With the ratchet deleted a failed sale has
    ///         ZERO state effect: the collateral is simply held for a later retry
    ///         (or the auction leg).
    function test_compound_holdsWithoutFeeOnFailedSale() public {
        LqBidderVaultHarness h = _harness();
        _harnessDeposit(h, ALICE, 1_000e18);
        v3.setOutBps(9_700); // 3% slippage < the tier-1 floor (100/101) → refused

        address cranker = address(0xC7A19);
        vm.prank(cranker);
        (uint256 compounded, uint256 fee) = h.compound();
        assertEq(compounded + fee, 0, "no value moved, no fee");
        assertEq(h.totalPendingCollateral(), 0, "nothing accrued on a bare failure");
        assertEq(coll.balanceOf(address(h)), 1_000e18, "collateral held, not dumped");
        assertEq(cdt.balanceOf(cranker), 0, "cranker earned nothing");
        // Spam: repeat cranks stay free.
        vm.prank(cranker);
        (, uint256 fee2) = h.compound();
        assertEq(fee2, 0, "spam cranking earns nothing");
    }

    /// @notice The yBOLD-#146 SIBLING REGRESSION. Auction-escrowed collateral
    ///         sits in the vault's balance while a take may land any block, so
    ///         `compound()` must NEVER re-sell it (double-sell). It sells ONLY
    ///         the free lot — `balanceOf − totalPendingCollateral − auctionAmount`.
    function test_compound_doesNotSellAuctionEscrowedCollateral_ybold146() public {
        _deposit(ALICE, 1_000e18); // establishes a tranche to compound into
        // Won lot X escrowed by a kick.
        vm.prank(OWNER);
        coll.mint(address(vault), 1_000e18);
        vault.kickAuction();
        assertEq(vault.auctionAmount(), 1_000e18, "X escrowed");

        // A second lot Y arrives AFTER the kick and is freely sellable.
        vm.prank(OWNER);
        coll.mint(address(vault), 400e18);
        uint256 balBefore = coll.balanceOf(address(vault)); // X + Y
        v3.setOutBps(9_950);

        vault.compound();

        assertEq(vault.auctionAmount(), 1_000e18, "auction escrow untouched (never double-sold)");
        assertEq(balBefore - coll.balanceOf(address(vault)), 400e18, "compound sold ONLY the free lot Y");
    }

    // ================================================================
    // Dutch-auction crank leg (owner ruling 2026-09-02, HP-A15)
    // ================================================================

    /// @notice KICK → TAKE happy path. Mint won collateral, kick, take the full
    ///         lot at mid-decay: the taker pays the quoted cost in CDT and gets
    ///         the collateral, the KICKER earns the crank fee in CDT, and the net
    ///         compounds straight into the tranche.
    function test_auction_kickTakeFullLotCompoundsNet() public {
        _deposit(ALICE, 1_000e18);
        vm.prank(OWNER);
        coll.mint(address(vault), 1_000e18);

        uint256 stakeBefore = tr.userTranches(address(vault), ASSET, false);
        address KICKER = address(0xC1C4);
        vm.prank(KICKER);
        vault.kickAuction();
        assertEq(vault.auctionAmount(), 1_000e18, "escrowed the full lot");
        assertEq(vault.auctionKicker(), KICKER, "kicker recorded");
        assertTrue(vault.auctionActive(), "auction is live");

        skip(12 hours); // mid-decay (duration 1 day)
        uint256 amount = 1_000e18;
        uint256 quote = vault.auctionQuote(amount);
        assertGt(quote, 0, "positive quote at mid-decay");
        uint256 kickerBefore = cdt.balanceOf(KICKER);

        address TAKER = address(0x7A4E);
        _fundCdt(TAKER, quote);
        vm.startPrank(TAKER);
        cdt.approve(address(vault), quote);
        uint256 cost = vault.takeAuction(amount, quote);
        vm.stopPrank();

        assertEq(cost, quote, "charged exactly the quoted price (oracle 1:1: value == amount)");
        assertEq(coll.balanceOf(TAKER), amount, "taker got the collateral");
        assertEq(cdt.balanceOf(TAKER), 0, "taker spent exactly the cost");

        uint256 wantFee = ((cost * 1) / 101) * 300 / 10_000; // lowest rung basis
        assertEq(cdt.balanceOf(KICKER) - kickerBefore, wantFee, "kicker earned the fee in CDT");
        assertEq(vault.auctionAmount(), 0, "lot fully taken");
        assertEq(
            tr.userTranches(address(vault), ASSET, false) - stakeBefore,
            cost - wantFee,
            "net entered the tranche"
        );
    }

    /// @notice PRICE DECAY. At t=0 the multiplier equals `auctionStartMultWad`;
    ///         it decays monotonically to the floor `100·WAD/(100+lowestTier)`
    ///         — the SAME solvency floor the swap leg enforces — reached at
    ///         expiry.
    function test_auction_priceDecaysFromStartToFloor() public {
        vm.prank(OWNER);
        coll.mint(address(vault), 1_000e18);
        vault.kickAuction();

        uint256 floorMult = (uint256(1e18) * 1e18) / (1e18 + vault.lowestPremium());
        assertEq(vault.auctionPriceMultWad(), vault.auctionStartMultWad(), "t=0 starts at startMult");

        skip(6 hours);
        uint256 m1 = vault.auctionPriceMultWad();
        skip(6 hours);
        uint256 m2 = vault.auctionPriceMultWad();
        assertLt(m1, vault.auctionStartMultWad(), "decayed below the start");
        assertLt(m2, m1, "monotone decreasing between two sampled points");
        assertGt(m2, floorMult, "still above the floor before expiry");

        skip(vault.auctionDuration()); // now past expiry
        assertEq(vault.auctionPriceMultWad(), floorMult, "at/after expiry the price IS the sale floor");
        assertEq(floorMult, (uint256(100e18)) / 101, "floor == 100*WAD/(100+lowestTier)");
    }

    /// @notice TAKE reverts: inactive before a kick, bad amounts, cost>maxCost,
    ///         and inactive again after expiry.
    function test_auction_takeReverts() public {
        address TAKER = address(0x7A4E);
        _fundCdt(TAKER, 10_000e18);
        vm.prank(TAKER);
        cdt.approve(address(vault), type(uint256).max);

        // Before any kick.
        vm.prank(TAKER);
        vm.expectRevert(LqBidderVault.AuctionInactive.selector);
        vault.takeAuction(1e18, type(uint256).max);

        vm.prank(OWNER);
        coll.mint(address(vault), 1_000e18);
        vault.kickAuction();

        // amount 0, and amount > auctionAmount.
        vm.prank(TAKER);
        vm.expectRevert(LqBidderVault.AuctionBadTake.selector);
        vault.takeAuction(0, type(uint256).max);
        vm.prank(TAKER);
        vm.expectRevert(LqBidderVault.AuctionBadTake.selector);
        vault.takeAuction(1_000e18 + 1, type(uint256).max);

        // cost > maxCost.
        uint256 quote = vault.auctionQuote(1_000e18);
        vm.prank(TAKER);
        vm.expectRevert(LqBidderVault.AuctionBadTake.selector);
        vault.takeAuction(1_000e18, quote - 1);

        // After expiry the auction is inactive.
        skip(vault.auctionDuration() + 1);
        vm.prank(TAKER);
        vm.expectRevert(LqBidderVault.AuctionInactive.selector);
        vault.takeAuction(1_000e18, type(uint256).max);
    }

    /// @notice KICK reverts: nothing free, a dust lot below the oracle-value
    ///         gate, and while an auction is already active.
    function test_auction_kickReverts() public {
        // No free collateral.
        vm.expectRevert(LqBidderVault.NothingToAuction.selector);
        vault.kickAuction();

        // Dust lot: 1e14 oracle value < MIN_KICK_VALUE (1e15).
        vm.prank(OWNER);
        coll.mint(address(vault), 1e14);
        vm.expectRevert(LqBidderVault.NothingToAuction.selector);
        vault.kickAuction();

        // A real lot kicks; a second kick while active reverts.
        vm.prank(OWNER);
        coll.mint(address(vault), 1_000e18);
        vault.kickAuction();
        vm.expectRevert(LqBidderVault.AuctionActive.selector);
        vault.kickAuction();
    }

    /// @notice The take fee goes to the KICKER, never the taker or caller (the
    ///         taker's profit is the fill itself — they need no incentive).
    function test_auction_feeGoesToKickerNotTaker() public {
        _deposit(ALICE, 1_000e18);
        vm.prank(OWNER);
        coll.mint(address(vault), 1_000e18);

        address KICKER = address(0xC1C4);
        vm.prank(KICKER);
        vault.kickAuction();

        skip(3 hours);
        uint256 amount = 1_000e18;
        uint256 quote = vault.auctionQuote(amount);

        address TAKER = address(0x7A4E);
        _fundCdt(TAKER, quote);
        uint256 takerBefore = cdt.balanceOf(TAKER);
        vm.startPrank(TAKER);
        cdt.approve(address(vault), quote);
        uint256 cost = vault.takeAuction(amount, quote);
        vm.stopPrank();

        uint256 wantFee = ((cost * 1) / 101) * 300 / 10_000;
        assertEq(cdt.balanceOf(KICKER), wantFee, "kicker (not taker) earns the crank fee");
        assertEq(takerBefore - cdt.balanceOf(TAKER), cost, "taker paid exactly cost, earned no fee");
    }

    /// @notice An EXPIRED, unfilled auction's lot returns to the free pool the
    ///         next time a crank touches it: `compound()` re-sells it. Once that
    ///         has swept the lot, `distributeInKind()` LOSES THE RACE (the lot is
    ///         gone) and reverts — the three post-expiry options compete honestly.
    function test_auction_expiredLotResoldByCompoundThenDistributeLosesRace() public {
        _deposit(ALICE, 1_000e18);
        vm.prank(OWNER);
        coll.mint(address(vault), 1_000e18);
        vault.kickAuction();
        skip(vault.auctionDuration() + 1); // expires unfilled

        v3.setOutBps(9_950); // now sellable
        uint256 stakeBefore = tr.userTranches(address(vault), ASSET, false);
        vault.compound(); // sweeps the expired lot to free, then sells + compounds it
        assertEq(vault.auctionAmount(), 0, "expired lot swept out of the auction");
        assertGt(tr.userTranches(address(vault), ASSET, false), stakeBefore, "resold + compounded");

        // The lot is gone: distributeInKind now reverts (lost the race).
        vm.expectRevert(LqBidderVault.AuctionInactive.selector);
        vault.distributeInKind();
    }

    /// @notice `distributeInKind` reverts while the auction is ACTIVE, and when
    ///         there is no auction at all (`auctionAmount == 0`). Fresh winnings
    ///         can never be forced in-kind — a full auction must run and fail.
    function test_distributeInKind_reverts() public {
        _deposit(ALICE, 1_000e18);

        // No auction at all.
        vm.expectRevert(LqBidderVault.AuctionInactive.selector);
        vault.distributeInKind();

        // Active auction.
        vm.prank(OWNER);
        coll.mint(address(vault), 1_000e18);
        vault.kickAuction();
        vm.expectRevert(LqBidderVault.AuctionActive.selector);
        vault.distributeInKind();
    }

    /// @notice PARTIAL take, then expiry, then `distributeInKind` of the leftover
    ///         accrues the remainder to holders of record at the frozen split;
    ///         the fee is paid to the caller in collateral on the LOWEST-rung
    ///         basis.
    function test_auction_partialTakeThenExpiryDistributesRemainder() public {
        _deposit(ALICE, 1_000e18);
        vm.prank(OWNER);
        coll.mint(address(vault), 1_000e18);
        vault.kickAuction();

        skip(6 hours);
        uint256 half = 500e18;
        uint256 quote = vault.auctionQuote(half);
        address TAKER = address(0x7A4E);
        _fundCdt(TAKER, quote);
        vm.startPrank(TAKER);
        cdt.approve(address(vault), quote);
        vault.takeAuction(half, quote);
        vm.stopPrank();
        assertEq(vault.auctionAmount(), 500e18, "half of the lot remains");

        skip(vault.auctionDuration()); // safely past expiry
        uint256 supply = vault.totalSupply();
        (uint256 amt, uint256 feePaid) = vault.distributeInKind();

        uint256 wantFee = ((uint256(500e18) * 1) / 101) * 300 / 10_000; // lowest rung basis
        assertEq(feePaid, wantFee, "fee on the remainder at the lowestTier basis");
        assertEq(amt, 500e18 - wantFee, "remainder accrued to holders");
        assertEq(vault.totalPendingCollateral(), amt, "earmarked for holders of record");
        assertEq(vault.accClaimPerShareWad(), (amt * 1e18) / supply, "frozen per-share split");
        assertEq(vault.auctionAmount(), 0, "auction closed");
    }

    /// @notice In-kind accrual on an EXPIRED-UNFILLED auction: the price walked
    ///         start→floor and nobody took (revealed-price evidence that even the
    ///         floor doesn't clear), so `distributeInKind()` hands the remainder
    ///         to the holders of record at a frozen split — cranker paid in
    ///         COLLATERAL, same gain basis. Replaces the deleted
    ///         `noProfitableTier()`-triggered accrual.
    function test_distributeInKind_accruesExpiredAuctionAtFrozenSplit() public {
        LqBidderVaultHarness h = _harness();
        _harnessDeposit(h, ALICE, 1_000e18);

        v3.setOutBps(8_000); // market can't clear the floor; the auction runs unfilled
        address cranker = address(0xC7A18);
        h.kickAuction();
        skip(h.auctionDuration() + 1);

        vm.prank(cranker);
        (uint256 amt, uint256 fee) = h.distributeInKind();

        // lowest rung == 1: fee = rem·L/(100+L) · crankFeeBps/10_000 = rem·1/101·300/10_000
        uint256 wantFee = ((uint256(1_000e18) * 1) / 101) * 300 / 10_000;
        assertEq(fee, wantFee, "collateral fee on accrual (lowestTier basis)");
        assertEq(coll.balanceOf(cranker), wantFee, "cranker paid in COLLATERAL");
        uint256 wantAmt = 1_000e18 - wantFee;
        assertEq(amt, wantAmt, "remainder accrued");
        assertEq(h.totalPendingCollateral(), wantAmt, "earmarked for holders");
        assertEq(h.accClaimPerShareWad(), (wantAmt * 1e18) / h.totalSupply(), "frozen per-share split");
        assertEq(h.auctionAmount(), 0, "auction closed");
    }

    // ================================================================
    // Frozen-split claim roll (accrual now sourced from the auction leg)
    // ================================================================

    /// @notice OVERCLAIM GUARD: a depositor arriving AFTER an accrual gets none
    ///         of it; the holder of record gets all of it. This is the property
    ///         the whole accumulator exists for.
    function test_claims_newDepositorCannotClaimPriorAccrual() public {
        LqBidderVaultHarness h = _harness();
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
    ///         follows whoever held at accrual — a transfer moves FUTURE accrual
    ///         to the receiver but never the past.
    function test_claims_transferDoesNotMoveEarnedAccrual() public {
        LqBidderVaultHarness h = _harness();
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
        LqBidderVaultHarness h = _harness();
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

        // While the market is bad again, a swap-roll REVERTS whole rather than
        // part-filling.
        v3.setOutBps(8_000);
        vm.prank(ALICE);
        vm.expectRevert(LqBidderVault.ClaimSwapFailed.selector);
        h.claimPending(true);
        vm.prank(ALICE);
        h.claimPending(false); // escape hatch always works
    }
}
