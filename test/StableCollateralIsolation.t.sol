// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";

import {RealWiringFixture} from "./RealWiringFixture.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {CdpInternal} from "../contracts/lib/CdpInternal.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {LiquidationEngine} from "../contracts/LiquidationEngine.sol";
import {LiqQueue} from "../contracts/LiqQueue.sol";
import {LiquidationEscrow} from "../contracts/LiquidationEscrow.sol";
import {CdpRouter} from "../contracts/periphery/CdpRouter.sol";
import {PositionCustody} from "../contracts/lib/PositionCustody.sol";
import {V3PoolSelector} from "../contracts/lib/V3PoolSelector.sol";

/// @title  Stable-collateral isolation + no-delay liquidation
///         (owner ruling 2026-09-17; CAPITAL_LOSS_SURFACE SCI-A1..A3).
/// @notice Drives the REAL Collateral / Cdp / LiquidationEngine / LiqQueue /
///         CdpRouter organs (RealWiringFixture mocks only the price feed), so
///         none of these assertions can pass against a mock that fails open.
///
///         Three properties, each asserted in BOTH directions (N10):
///           1. CAP    — `max_ltv_cap` is set at creation, immutable, clamps the
///                       Disco LTV, and (cap > 90%) implies a zero delay window.
///           2. ISOLATION — no path adds a stable denom to a volatile
///                       position or vice-versa; same-class adds still work.
///           3. NO DELAY — a stable-only position liquidates AT max LTV with no
///                       timer lane; an equally-configured VOLATILE position at
///                       the same LTV still gets its window (control).
contract StableCollateralIsolationTest is RealWiringFixture {
    // Two stable denoms + one extra volatile denom on top of the fixture's WETH.
    bytes32 internal constant USDS = bytes32("USDS");
    bytes32 internal constant DAI = bytes32("DAI");
    bytes32 internal constant WBTC = bytes32("WBTC");
    // Volatile control with the SAME max LTV as the stables — isolates the
    // delay regime as the only difference between the two liquidation runs.
    bytes32 internal constant VOL90 = bytes32("VOL90");

    uint256 internal constant STABLE_LTV = 90e16; // == MAX_LTV_HARD_CAP (temp_ltv of every test asset)
    uint256 internal constant WINDOW = 4e16;
    // The listing's ONE parameter (owner 2026-09-19): cap above the 90% hard cap
    // ⇒ NO-DELAY class; 0 ⇒ default 90% cap, DELAYED class.
    uint256 internal constant NO_DELAY_CAP = 96e16;
    uint256 internal constant DEFAULT_CAP = 0;

    address internal constant KEEPER = address(0x4444);
    address internal constant BIDDER = address(0x5555);

    MembraneToken internal usdsToken;
    MembraneToken internal daiToken;
    MembraneToken internal wbtcToken;
    MembraneToken internal vol90Token;
    LiqQueue internal queue;

    function setUp() public override {
        super.setUp();
        usdsToken = _listAsset(USDS, "USDS", STABLE_LTV, 0, NO_DELAY_CAP, 1e18);
        daiToken = _listAsset(DAI, "DAI", STABLE_LTV, 0, NO_DELAY_CAP, 1e18);
        wbtcToken = _listAsset(WBTC, "WBTC", 80e16, WINDOW, DEFAULT_CAP, 60_000e18);
        vol90Token = _listAsset(VOL90, "VOL90", STABLE_LTV, WINDOW, DEFAULT_CAP, 1e18);
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

    function _params(bytes32 denom, uint256 ltv, uint256 window, uint256 cap)
        internal
        view
        returns (Collateral.AssetParams memory p)
    {
        p.denom = denom;
        p.temp_ltv = ltv;
        p.max_threshold_to_delay = window;
        p.oracle_source = address(oracle);
        p.enabled = true;
        p.max_ltv_cap = cap;
    }

    function _listAsset(bytes32 denom, string memory sym, uint256 ltv, uint256 window, uint256 cap, uint256 price)
        internal
        returns (MembraneToken token)
    {
        token = new MembraneToken(sym, sym, OWNER);
        oracle.setPrice(denom, price);
        vm.startPrank(OWNER);
        // The token ctor grants only DEFAULT_ADMIN_ROLE; `mint` needs MINTER_ROLE
        // (RealWiringFixture.sol:288-291 does the same for its own tokens).
        token.grantRole(token.MINTER_ROLE(), OWNER);
        collateral.addAssetAtInstantiate(_params(denom, ltv, window, cap));
        cdp.registerSupplyCap(denom, type(uint128).max);
        cdp.setAssetToken(denom, address(token));
        token.mint(ALICE, 10_000_000e18);
        token.mint(BOB, 10_000_000e18);
        vm.stopPrank();
        vm.prank(ALICE);
        token.approve(address(cdp), type(uint256).max);
        vm.prank(BOB);
        token.approve(address(cdp), type(uint256).max);
    }

    function _funds2(bytes32 d0, uint256 a0, bytes32 d1, uint256 a1)
        internal
        pure
        returns (CdpInternal.Fund[] memory f)
    {
        f = new CdpInternal.Fund[](2);
        f[0] = CdpInternal.Fund({denom: d0, amount: a0});
        f[1] = CdpInternal.Fund({denom: d1, amount: a1});
    }

    function _mixedRevert(bytes32 existing, bytes32 added) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(Collateral.MixedDelayClassCollateral.selector, existing, added);
    }

    function _assets(uint256 pid, address owner_) internal view returns (bytes32[] memory a) {
        (a,,,,,,,,) = cdp.positionCollateral(pid, owner_);
    }

    /// @dev N10 two-sided oracle for the isolation property: every entry of
    ///      the position shares ONE class.
    function _assertSingleClass(uint256 pid, address owner_) internal view {
        bytes32[] memory a = _assets(pid, owner_);
        for (uint256 i = 1; i < a.length; ++i) {
            assertEq(
                collateral.noDelay(a[i]), collateral.noDelay(a[0]), "position mixes stable + volatile"
            );
        }
    }

    // =================================================================
    // 1. LABEL — set at creation, immutable, implies a zero window
    // =================================================================

    function test_Cap_SetAtCreation_AndReadable() public view {
        assertTrue(collateral.noDelay(USDS), "USDS labelled stable at creation");
        assertTrue(collateral.noDelay(DAI), "DAI labelled stable at creation");
        assertFalse(collateral.noDelay(WETH), "fixture genesis WETH defaults volatile");
        assertFalse(collateral.noDelay(WBTC), "WBTC volatile");
        (,, uint256 window,,,, uint256 cap) = collateral.assets(USDS);
        assertEq(cap, NO_DELAY_CAP, "stored cap");
        assertEq(collateral.ltvCap(WBTC), MembraneConstants.MAX_LTV_HARD_CAP, "0 at listing => default 90% cap");
        assertEq(window, 0, "no-delay => stored window is 0");
        assertEq(collateral.currentThresholdToDelay(USDS), 0, "stable => no delay band");
        assertEq(collateral.currentThresholdToDelay(WBTC), WINDOW, "volatile keeps its band");
    }

    function test_Cap_EmitsOnceAtRegistration() public {
        bytes32 newStable = bytes32("GHO");
        vm.expectEmit(true, false, false, true, address(collateral));
        emit Collateral.AssetLtvCapSet(newStable, NO_DELAY_CAP, true);
        vm.prank(OWNER);
        collateral.addAssetAtInstantiate(_params(newStable, STABLE_LTV, 0, NO_DELAY_CAP));
    }

    function test_Cap_GenesisConstructorPath() public {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](2);
        genesis[0] = _params(USDS, STABLE_LTV, 0, NO_DELAY_CAP);
        genesis[1] = _params(WETH, 80e16, WINDOW, DEFAULT_CAP);
        Collateral c = new Collateral(OWNER, GOV, genesis);
        assertTrue(c.noDelay(USDS));
        assertFalse(c.noDelay(WETH));

        // A stable genesis asset carrying a window is rejected at construction.
        genesis[0].max_threshold_to_delay = WINDOW;
        vm.expectRevert(
            abi.encodeWithSelector(Collateral.NoDelayAssetHasWindow.selector, USDS, WINDOW)
        );
        new Collateral(OWNER, GOV, genesis);
    }

    function test_Cap_StableWithWindow_RejectedAtCreation() public {
        bytes32 d = bytes32("FRAX");
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Collateral.NoDelayAssetHasWindow.selector, d, WINDOW));
        collateral.addAssetAtInstantiate(_params(d, STABLE_LTV, WINDOW, NO_DELAY_CAP));
    }

    /// @dev The cap is bounded above by the absolute ceiling, and the bootstrap
    ///      LTV by the cap (attacker/owner direction: list at 97%+, or start an
    ///      asset above its own cap).
    function test_Cap_OutOfRange_And_TempLtvAboveCap_Rejected() public {
        bytes32 d = bytes32("HOT");
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Collateral.LtvCapOutOfRange.selector, d, 97e16, 96e16));
        collateral.addAssetAtInstantiate(_params(d, STABLE_LTV, 0, 97e16));
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Collateral.LtvAboveHardCap.selector, 95e16, 9e17));
        collateral.addAssetAtInstantiate(_params(d, 95e16, WINDOW, DEFAULT_CAP));
        // ...but 95% bootstrap LTV under a 96% cap is accepted (the fixture's
        // Collateral has no Disco oracle, so this reads back `temp_ltv`; the
        // Disco clamp itself is covered by test_Cap_ClampsDiscoVotedLtv).
        vm.prank(OWNER);
        collateral.addAssetAtInstantiate(_params(d, 95e16, 0, NO_DELAY_CAP));
        assertEq(collateral.ltvCap(d), NO_DELAY_CAP);
        assertEq(collateral.currentMaxLTV(d), 95e16);
    }

    /// @dev The class predicate is a strict `>` on the 90% default: exactly 90%
    ///      is DELAYED, one wei above is NO-DELAY (and then needs window 0).
    ///      A cap BELOW 90% is legal: delayed class, and it clamps the Disco
    ///      vote LOWER than the default — a deliberate conservative listing.
    function test_Cap_Boundary_And_BelowDefault() public {
        Collateral c = new Collateral(OWNER, GOV, new Collateral.AssetParams[](0));
        vm.startPrank(OWNER);
        c.initialize(address(discoLtv), address(0));
        bytes32 at90 = bytes32("AT90");
        bytes32 above90 = bytes32("ABOVE90");
        bytes32 low = bytes32("LOW60");
        c.addAssetAtInstantiate(_params(at90, 80e16, WINDOW, MembraneConstants.MAX_LTV_HARD_CAP));
        // one wei above the default with a window is rejected...
        vm.expectRevert(
            abi.encodeWithSelector(Collateral.NoDelayAssetHasWindow.selector, above90, WINDOW)
        );
        c.addAssetAtInstantiate(_params(above90, 80e16, WINDOW, MembraneConstants.MAX_LTV_HARD_CAP + 1));
        // ...and accepted with window 0.
        c.addAssetAtInstantiate(_params(above90, 80e16, 0, MembraneConstants.MAX_LTV_HARD_CAP + 1));
        c.addAssetAtInstantiate(_params(low, 50e16, WINDOW, 60e16));
        vm.stopPrank();

        assertFalse(c.noDelay(at90), "exactly 90% is the delayed class");
        assertTrue(c.noDelay(above90), "90% + 1 wei is the no-delay class");
        assertFalse(c.noDelay(low), "a cap below the default is delayed");
        // Same-class pairs mix; cross-class does not.
        c.requireSameCollateralClass(at90, low);
        vm.expectRevert(abi.encodeWithSelector(Collateral.MixedDelayClassCollateral.selector, at90, above90));
        c.requireSameCollateralClass(at90, above90);
        // A below-default cap clamps the Disco vote lower than the default would.
        discoLtv.setLtv(low, 85e16);
        discoLtv.setLtv(at90, 85e16);
        // OWNER RULING 2026-09-22 (LTV change cap): the per-asset cap clamp
        // lives in `targetMaxLTV` and still binds on every read; the LIVE
        // `currentMaxLTV` glides toward it at 5 pp / 14 d, so it is the
        // TARGET that carries this test's semantics.
        assertEq(c.targetMaxLTV(low), 60e16, "clamped to the 60% cap");
        assertEq(c.targetMaxLTV(at90), 85e16, "under the 90% cap the vote rules");
        // And the clamp holds on the glided value too — it never overshoots.
        assertLe(c.currentMaxLTV(low), 60e16, "glided value stays under the cap");
    }

    /// @dev `currentMaxLTV` clamps the Disco-voted LTV to the ASSET's cap: a
    ///      96% segment may be voted up to 96; a default listing stays at 90.
    function test_Cap_ClampsDiscoVotedLtv() public {
        Collateral c = new Collateral(OWNER, GOV, new Collateral.AssetParams[](0));
        vm.startPrank(OWNER);
        c.initialize(address(discoLtv), address(0));
        c.addAssetAtInstantiate(_params(USDS, 80e16, 0, NO_DELAY_CAP));
        c.addAssetAtInstantiate(_params(WBTC, 80e16, WINDOW, DEFAULT_CAP));
        vm.stopPrank();
        discoLtv.setLtv(USDS, 99e16);
        discoLtv.setLtv(WBTC, 99e16);
        // OWNER RULING 2026-09-22 (LTV change cap): the per-asset cap clamp
        // lives in `targetMaxLTV` and still binds on every read; the LIVE
        // `currentMaxLTV` glides toward it at 5 pp / 14 d, so it is the
        // TARGET that carries this test's semantics.
        assertEq(c.targetMaxLTV(USDS), NO_DELAY_CAP, "no-delay segment clamps to ITS 96% cap");
        assertEq(c.targetMaxLTV(WBTC), MembraneConstants.MAX_LTV_HARD_CAP, "default listing clamps to 90%");
        discoLtv.setLtv(USDS, 93e16);
        assertEq(c.targetMaxLTV(USDS), 93e16, "below the cap the vote rules");
        assertLe(c.currentMaxLTV(USDS), NO_DELAY_CAP, "glided value stays under the cap");
    }

    /// @dev Attacker/owner direction (SCI-A1 c): flipping a LIVE label would
    ///      change open positions' liquidation regime retroactively. Both
    ///      directions must revert, and the stored label must not move.
    function test_Cap_Immutable_BothDirections() public {
        // raise 90 -> 96 (would strip WBTC borrowers of their window)
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(Collateral.LtvCapImmutable.selector, WBTC, NO_DELAY_CAP, MembraneConstants.MAX_LTV_HARD_CAP)
        );
        collateral.updateAsset(_params(WBTC, 80e16, 0, NO_DELAY_CAP));
        assertFalse(collateral.noDelay(WBTC), "cap unmoved");

        // lower 96 -> 90 (would hand a no-delay position a window and make
        // its >90% positions instantly liquidatable)
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(Collateral.LtvCapImmutable.selector, USDS, MembraneConstants.MAX_LTV_HARD_CAP, NO_DELAY_CAP)
        );
        collateral.updateAsset(_params(USDS, STABLE_LTV, WINDOW, MembraneConstants.MAX_LTV_HARD_CAP));
        assertTrue(collateral.noDelay(USDS), "cap unmoved");
    }

    function test_Cap_UpdateCannotGiveStableAWindow() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Collateral.NoDelayAssetHasWindow.selector, USDS, WINDOW));
        collateral.updateAsset(_params(USDS, STABLE_LTV, WINDOW, NO_DELAY_CAP));
        assertEq(collateral.currentThresholdToDelay(USDS), 0, "window still 0");

        // The mutable fields of a no-delay asset still update (cap 0 = unchanged).
        Collateral.AssetParams memory ok = _params(USDS, STABLE_LTV, 0, DEFAULT_CAP);
        ok.enabled = false;
        vm.prank(OWNER);
        collateral.updateAsset(ok);
        (,,,, bool enabled,, uint256 cap) = collateral.assets(USDS);
        assertFalse(enabled, "mutable field moved");
        assertEq(cap, NO_DELAY_CAP, "cap preserved");

        // ...and a delayed asset's window is still freely tunable.
        vm.prank(OWNER);
        collateral.updateAsset(_params(WBTC, 80e16, 2e16, DEFAULT_CAP));
        assertEq(collateral.currentThresholdToDelay(WBTC), 2e16, "volatile window retuned");
    }

    /// @dev The Disco-only autonomous path has NO owner/governance step, so it
    ///      can never mint a stable label — and the label is immutable, so an
    ///      autonomously onboarded asset is volatile-class forever.
    function test_Cap_AutonomousOnboarding_IsAlwaysVolatile() public {
        bytes32 d = bytes32("AUTO");
        V3PoolSelector.Route memory route;
        // Fresh registry with THIS test standing in as the Disco caller
        // (`initialize` is one-shot on the fixture's instance).
        Collateral c = new Collateral(OWNER, GOV, new Collateral.AssetParams[](0));
        vm.prank(OWNER);
        c.initialize(address(0), address(this));
        c.maybeOnboard(d, route, 40e16, uint64(block.timestamp + 90 days));
        assertFalse(c.noDelay(d), "autonomous path lists at the default cap: delayed class");
        assertEq(c.ltvCap(d), MembraneConstants.MAX_LTV_HARD_CAP, "default 90% cap");
        assertGt(c.currentThresholdToDelay(d), 0, "and keeps a delay window");

        Collateral.AssetParams memory flip = _params(d, 40e16, 0, NO_DELAY_CAP);
        flip.oracle_source = address(0);
        flip.onboarding_window_end = uint64(block.timestamp + 90 days);
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(Collateral.LtvCapImmutable.selector, d, NO_DELAY_CAP, MembraneConstants.MAX_LTV_HARD_CAP)
        );
        c.updateAsset(flip);
    }

    function test_Cap_UnregisteredAsset_Reverts() public {
        vm.expectRevert(abi.encodeWithSelector(Collateral.AssetNotRegistered.selector, GHOST));
        collateral.noDelay(GHOST);
        vm.expectRevert(abi.encodeWithSelector(Collateral.AssetNotRegistered.selector, GHOST));
        collateral.requireSameCollateralClass(WETH, GHOST);
    }

    function test_RequireSameClass_TruthTable() public {
        collateral.requireSameCollateralClass(USDS, DAI); // stable + stable
        collateral.requireSameCollateralClass(WETH, WBTC); // volatile + volatile
        vm.expectRevert(_mixedRevert(WETH, USDS));
        collateral.requireSameCollateralClass(WETH, USDS);
        vm.expectRevert(_mixedRevert(USDS, WETH));
        collateral.requireSameCollateralClass(USDS, WETH);
    }

    // =================================================================
    // 2. ISOLATION — every entry path, both directions
    // =================================================================

    function test_Mix_StableIntoVolatilePosition_Reverts() public {
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1e18));
        vm.expectRevert(_mixedRevert(WETH, USDS));
        cdp.deposit(pid, ALICE, _funds(USDS, 1_000e18));
        vm.stopPrank();
        assertEq(_assets(pid, ALICE).length, 1, "nothing added");
        assertEq(usdsToken.balanceOf(address(cdp)), 0, "no stable pulled into the CDP");
    }

    function test_Mix_VolatileIntoStablePosition_Reverts() public {
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDS, 1_000e18));
        uint256 wethBefore = wethToken.balanceOf(address(cdp));
        vm.expectRevert(_mixedRevert(USDS, WETH));
        cdp.deposit(pid, ALICE, _funds(WETH, 1e18));
        vm.stopPrank();
        assertEq(_assets(pid, ALICE).length, 1, "nothing added");
        assertEq(wethToken.balanceOf(address(cdp)), wethBefore, "no volatile pulled into the CDP");
    }

    /// @dev A NEW position created with several funds in one call — the check
    ///      runs per pushed entry, so order does not matter.
    function test_Mix_NewPositionMultiFund_Reverts_BothOrders() public {
        vm.startPrank(ALICE);
        vm.expectRevert(_mixedRevert(WETH, USDS));
        cdp.deposit(0, ALICE, _funds2(WETH, 1e18, USDS, 1_000e18));
        vm.expectRevert(_mixedRevert(USDS, WETH));
        cdp.deposit(0, ALICE, _funds2(USDS, 1_000e18, WETH, 1e18));
        vm.stopPrank();
    }

    /// @dev Existing position, multi-fund top-up where only the LAST fund is
    ///      cross-class: the whole call reverts (no partial credit).
    function test_Mix_ExistingPositionMultiFund_RevertsAtomically() public {
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDS, 1_000e18));
        vm.expectRevert(_mixedRevert(USDS, WBTC));
        cdp.deposit(pid, ALICE, _funds2(DAI, 500e18, WBTC, 1e18));
        vm.stopPrank();
        assertEq(_assets(pid, ALICE).length, 1, "same-class DAI leg rolled back with the revert");
        assertEq(daiToken.balanceOf(address(cdp)), 0, "DAI not retained");
    }

    /// @dev `deposit` is permissionless per position — a THIRD PARTY must not be
    ///      able to drag someone else's position across classes either.
    function test_Mix_ThirdPartyDepositor_Reverts() public {
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDS, 1_000e18));
        vm.prank(BOB);
        vm.expectRevert(_mixedRevert(USDS, WETH));
        cdp.deposit(pid, ALICE, _funds(WETH, 1));

        vm.prank(ALICE);
        uint256 vpid = cdp.deposit(0, ALICE, _funds(WETH, 1e18));
        vm.prank(BOB);
        vm.expectRevert(_mixedRevert(WETH, USDS));
        cdp.deposit(vpid, ALICE, _funds(USDS, 1));
    }

    /// @dev CdpRouter (the positionOperator periphery) funnels into the same
    ///      `Cdp.deposit`; both its new-position and existing-position forms
    ///      must reject a mix.
    function test_Mix_ViaCdpRouter_Reverts() public {
        CdpRouter router = new CdpRouter(address(cdp), address(cdt), address(0xA110CA7012)); // Q89 merge: curator-line ctor takes the allocator; unused on this path
        vm.startPrank(ALICE);
        wethToken.approve(address(router), type(uint256).max);
        usdsToken.approve(address(router), type(uint256).max);
        cdp.setPositionOperator(address(router), true);
        CdpRouter.PermitData[] memory none = new CdpRouter.PermitData[](0);

        // new position, mixed funds, with a borrow leg (operator path)
        vm.expectRevert(_mixedRevert(WETH, USDS));
        router.depositAndBorrow(0, _funds2(WETH, 1e18, USDS, 1_000e18), WETH, 100e18, none);

        // existing volatile position, stable top-up through the router
        uint256 pid = router.depositAndBorrow(0, _funds(WETH, 1e18), WETH, 100e18, none);
        vm.expectRevert(_mixedRevert(WETH, USDS));
        router.depositAndBorrow(pid, _funds(USDS, 1_000e18), WETH, 0, none);

        // existing stable position, volatile top-up through the router
        uint256 spid = router.depositAndBorrow(0, _funds(USDS, 1_000e18), USDS, 100e18, none);
        vm.expectRevert(_mixedRevert(USDS, WETH));
        router.depositAndBorrow(spid, _funds(WETH, 1e18), USDS, 0, none);
        vm.stopPrank();

        assertEq(wethToken.balanceOf(address(router)), 0, "router holds no residual");
        assertEq(usdsToken.balanceOf(address(router)), 0, "router holds no residual");
        _assertSingleClass(pid, ALICE);
        _assertSingleClass(spid, ALICE);
    }

    /// @dev Custody routing (per-position clone; default-on for every wired
    ///      denom since b8cb9c8e) shares the same push site. Covers BOTH pull
    ///      branches: pooled pull (no clone yet) and the clone `pullIn` branch
    ///      (position already isolated).
    function test_Mix_CustodiedStableDenom_Reverts_BothPullBranches() public {
        PositionCustody impl = new PositionCustody();
        vm.startPrank(OWNER);
        cdp.setUsdcCustodyImpl(address(impl));
        // custody is default-on for every wired denom (2026-09-19, b8cb9c8e) — no opt-in call
        vm.stopPrank();

        // (a) volatile position, custodied stable arrives via the POOLED pull.
        vm.startPrank(ALICE);
        uint256 vpid = cdp.deposit(0, ALICE, _funds(WETH, 1e18));
        vm.expectRevert(_mixedRevert(WETH, USDS));
        cdp.deposit(vpid, ALICE, _funds(USDS, 1_000e18));

        // (b) stable position already ISOLATED in a clone; a volatile add and a
        //     same-class add are told apart correctly.
        uint256 spid = cdp.deposit(0, ALICE, _funds(USDS, 1_000e18));
        address clone = cdp.custodyOf(spid);
        vm.stopPrank();
        if (clone != address(0)) {
            vm.startPrank(ALICE);
            usdsToken.approve(clone, type(uint256).max);
            cdp.deposit(spid, ALICE, _funds(USDS, 10e18)); // clone pullIn top-up still works
            vm.stopPrank();
        }
        vm.prank(ALICE);
        vm.expectRevert(_mixedRevert(USDS, WETH));
        cdp.deposit(spid, ALICE, _funds(WETH, 1e18));
        _assertSingleClass(spid, ALICE);
    }

    // ---- the OTHER side of the bound: legitimate adds are NOT rejected ----

    function test_SameClass_StablePlusStable_Allowed() public {
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds2(USDS, 1_000e18, DAI, 500e18));
        cdp.deposit(pid, ALICE, _funds(USDS, 100e18)); // top-up of an existing denom
        vm.stopPrank();
        assertEq(_assets(pid, ALICE).length, 2);
        (,,,,,, uint256 avgWindow,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(avgWindow, 0, "stable-only position: weighted window is EXACTLY 0");
    }

    function test_SameClass_VolatilePlusVolatile_Allowed_WindowUnchanged() public {
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(WETH, 1e18));
        cdp.deposit(pid, ALICE, _funds(WBTC, 1e18));
        vm.stopPrank();
        assertEq(_assets(pid, ALICE).length, 2);
        (,,,,,, uint256 avgWindow,,) = cdp.positionCollateral(pid, ALICE);
        // Value-weighted average floors per asset (`mulRatio`), so a two-asset
        // blend of identical 4e16 windows reads 4e16 − 1 wei. Never 0: only a
        // stable-only position is exactly 0 (every term is `mulRatio(0, …)`).
        assertApproxEqAbs(avgWindow, WINDOW, 2, "volatile positions keep the 4% window");
        assertGt(avgWindow, 0, "and rounding can never zero it (zero would mean the instant lane)");
    }

    /// @dev Class is a property of what the position HOLDS, not a sticky tag:
    ///      entries are spliced at zero, so a fully-withdrawn stable position
    ///      can be reused for volatile collateral (and is then volatile-class).
    function test_ClassFollowsHoldings_AfterFullWithdraw() public {
        vm.startPrank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(USDS, 1_000e18));
        cdp.withdraw(pid, _funds(USDS, 1_000e18));
        assertEq(_assets(pid, ALICE).length, 0, "entry spliced at zero");
        cdp.deposit(pid, ALICE, _funds(WETH, 1e18));
        vm.expectRevert(_mixedRevert(WETH, USDS));
        cdp.deposit(pid, ALICE, _funds(USDS, 1_000e18));
        vm.stopPrank();
    }

    /// @dev Fuzzed sequence over every (depositor, position, denom) choice.
    ///      TWO-SIDED (N10): an attacker (a borrower) wants a volatile sliver
    ///      inside a high-LTV stable position to buy back a weighted delay
    ///      window — so (i) no position may EVER mix; and, the other way,
    ///      (ii) a same-class or first deposit must ALWAYS succeed — a check
    ///      that simply reverted everything would satisfy (i) vacuously.
    function testFuzz_Isolation_TwoSided(uint256 seed) public {
        bytes32[4] memory denoms = [USDS, DAI, WETH, WBTC];
        uint256[3] memory pids; // 0 = not opened yet
        uint256 landed;
        for (uint256 step = 0; step < 24; ++step) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            bytes32 d = denoms[seed % 4];
            uint256 slot = (seed >> 8) % 3;
            address depositor = ((seed >> 16) & 1) == 0 ? ALICE : BOB;
            uint256 pid = pids[slot];

            bool expectOk = true;
            if (pid != 0) {
                bytes32[] memory held = _assets(pid, ALICE);
                if (held.length != 0) {
                    expectOk = collateral.noDelay(held[0]) == collateral.noDelay(d);
                }
            }

            vm.prank(depositor);
            try cdp.deposit(pid, ALICE, _funds(d, 1e18)) returns (uint256 got) {
                assertTrue(expectOk, "a cross-class deposit LANDED");
                pids[slot] = got;
                ++landed;
            } catch (bytes memory err) {
                assertFalse(expectOk, "a same-class deposit was REJECTED");
                assertEq(bytes4(err), Collateral.MixedDelayClassCollateral.selector, "wrong rejection reason");
            }
            if (pids[slot] != 0) _assertSingleClass(pids[slot], ALICE);
        }
        assertGt(landed, 0, "vacuity guard: deposits landed");
    }

    // =================================================================
    // 3. NO DELAY — stable-only liquidates AT max LTV, no timer lane
    // =================================================================

    function _wireRealEngine() internal {
        LiquidationEscrow esc = new LiquidationEscrow(IERC20(address(cdt)), address(this));
        LiqQueue.Config memory qcfg = LiqQueue.Config({
            positionsContract: address(0),
            osmosisProxyContract: address(0),
            waitingPeriod: 1 days,
            bidAsset: IERC20(address(0)),
            minimumBid: 1_000,
            maximumWaitingBids: 4
        });
        queue = new LiqQueue(OWNER, GOV, IERC20(address(cdt)), qcfg, address(esc));
        esc.setQueue(address(queue));

        vm.startPrank(OWNER);
        queue.initialize(address(engine));
        queue.addQueue(USDS, 3, 1_000_000e18, IERC20(address(usdsToken)));
        queue.addQueue(VOL90, 3, 1_000_000e18, IERC20(address(vol90Token)));
        engine.initialize(address(cdp), address(0), address(cdp), address(queue), address(cdp), OWNER, address(0));
        engine.setCdtToken(IERC20(address(cdt)));
        engine.setCollateralToken(USDS, IERC20(address(usdsToken)));
        engine.setCollateralToken(VOL90, IERC20(address(vol90Token)));
        cdt.grantRole(cdt.BURNER_ROLE(), address(queue));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        cdt.mint(BIDDER, 100_000e18);
        vm.stopPrank();

        vm.startPrank(BIDDER);
        cdt.approve(address(esc), 100_000e18);
        queue.submitBid(USDS, 1, 50_000e18, address(0));
        queue.submitBid(VOL90, 1, 50_000e18, address(0));
        vm.stopPrank();
    }

    function _open(bytes32 denom, uint256 amount, uint256 borrow) internal returns (uint256 pid) {
        vm.startPrank(ALICE);
        pid = cdp.deposit(0, ALICE, _funds(denom, amount));
        cdp.increaseDebt(pid, denom, borrow);
        vm.stopPrank();
    }

    function _countTimerLogs(Vm.Log[] memory logs) internal pure returns (uint256 n) {
        for (uint256 i = 0; i < logs.length; ++i) {
            bytes32 t0 = logs[i].topics[0];
            if (
                t0 == LiquidationEngine.LiquidationTimerStarted.selector
                    || t0 == LiquidationEngine.LiquidationSavedByDelay.selector
                    || t0 == LiquidationEngine.LiquidationTimerCleared.selector
            ) ++n;
        }
    }

    /// @notice THE ruling. 10,000 USDS @ $1, 90% max LTV, borrow 8,600 (86% <
    ///         87% borrow cap). USDS → $0.95 ⇒ LTV = 8600/9500 = 90.53%: past
    ///         max LTV, but INSIDE what would be the 4% band (90%, 93.6%].
    ///         Stable-only ⇒ seized in THIS call: no timer, no timer events.
    function test_StableOnly_LiquidatesImmediatelyAtMaxLtv_NoTimerLane() public {
        _wireRealEngine();
        uint256 pid = _open(USDS, 10_000e18, 8_600e18);
        (,,,, uint256 avgMaxLtv,, uint256 avgWindow,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(avgMaxLtv, STABLE_LTV);
        assertEq(avgWindow, 0, "stable-only: no window");

        oracle.setPrice(USDS, 95e16);
        (,,,,,,, uint256 ltv,) = cdp.positionCollateral(pid, ALICE);
        assertGt(ltv, STABLE_LTV, "past max LTV");
        assertLe(ltv, STABLE_LTV + STABLE_LTV * WINDOW / 1e18, "but inside what a 4% band would be");

        uint256 debtBefore = cdp.positionDebt(pid);
        uint256 cdpUsdsBefore = usdsToken.balanceOf(address(cdp));
        uint256 keeperBefore = usdsToken.balanceOf(KEEPER);

        vm.recordLogs();
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        assertEq(_countTimerLogs(vm.getRecordedLogs()), 0, "no TimerStarted / SavedByDelay / TimerCleared lane");

        assertFalse(engine.isTimerActive(pid, ALICE), "no timer");
        assertFalse(engine.hasArmedTimer(ALICE, pid), "no armed timer either");
        // BALANCE/STATE deltas, not emits: debt repaid, collateral physically left.
        uint256 debtAfter = cdp.positionDebt(pid);
        assertLt(debtAfter, debtBefore, "seized in the FIRST call");
        assertLt(usdsToken.balanceOf(address(cdp)), cdpUsdsBefore, "USDS physically left the CDP");
        assertGt(usdsToken.balanceOf(KEEPER), keeperBefore, "keeper paid its caller fee");
        // Unchanged downstream: PARTIAL liquidation back toward borrow LTV.
        assertGt(debtAfter, 0, "partial, not a full close");
        (,,,,, uint256 avgBorrowLtv,, uint256 ltvAfter,) = cdp.positionCollateral(pid, ALICE);
        assertLe(ltvAfter, STABLE_LTV, "restored under max LTV");
        assertApproxEqAbs(ltvAfter, avgBorrowLtv, 1e16, "restore target is the borrow LTV, as before");
    }

    /// @notice CONTROL — identical asset config EXCEPT the label/window, same
    ///         numbers, same LTV. The volatile position must still get its
    ///         timer and be untouched: proves the run above is the label's
    ///         doing and that volatile behaviour is unchanged.
    function test_Control_VolatileSameLtv_StillGetsItsWindow() public {
        _wireRealEngine();
        uint256 pid = _open(VOL90, 10_000e18, 8_600e18);
        oracle.setPrice(VOL90, 95e16);
        uint256 debtBefore = cdp.positionDebt(pid);

        vm.expectEmit(true, true, false, false, address(engine));
        emit LiquidationEngine.LiquidationTimerStarted(pid, ALICE, uint64(block.timestamp));
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);

        assertTrue(engine.isTimerActive(pid, ALICE), "volatile: delay timer armed");
        assertEq(cdp.positionDebt(pid), debtBefore, "volatile in-band: untouched");
        (, uint256[] memory amts,,,,,,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(amts[0], 10_000e18, "volatile in-band: collateral untouched");
    }

    /// @notice The caller fee is referenced to MAX LTV for a stable-only
    ///         position (the instant-mode base), so it is POSITIVE the moment
    ///         the line is crossed. The volatile control at the same LTV sits
    ///         inside its band and pays nothing until the window resolves.
    function test_StableOnly_FeeReferencedToMaxLtv() public {
        _wireRealEngine();
        uint256 pid = _open(USDS, 10_000e18, 8_600e18);
        oracle.setPrice(USDS, 95e16);
        (,,,, uint256 avgMaxLtv,, uint256 avgWindow,,) = cdp.positionCollateral(pid, ALICE);
        assertEq(engine.immediateThreshold(avgMaxLtv, avgWindow), avgMaxLtv, "zero window: threshold IS max LTV");
        assertFalse(engine.instantLiquidationMode(ALICE, pid), "not a borrower opt-in: derived from the window");
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        assertGt(usdsToken.balanceOf(KEEPER), 0, "fee > 0 measured over max LTV");
    }

    /// @notice A SOLVENT stable position can never have a timer armed against
    ///         it — not through the CDP gate, and not through the engine's
    ///         (Cdp-only, N12) entry either: the instant-mode guard is what
    ///         stops it there.
    function test_StableOnly_SolventCall_NeverArmsATimer() public {
        _wireRealEngine();
        uint256 pid = _open(USDS, 10_000e18, 8_600e18);

        vm.prank(KEEPER);
        vm.expectRevert(Cdp.InsolventAfterAction.selector); // CDP solvency gate (pre-existing)
        cdp.liquidate(pid, ALICE);

        // The engine entry is Cdp-only (N12) — a keeper is refused outright...
        vm.prank(KEEPER);
        vm.expectRevert(LiquidationEngine.NotCdp.selector);
        engine.liquidate(pid, ALICE, KEEPER);
        // ...and even the Cdp cannot arm a timer on a solvent zero-window
        // position: this is the assertion the `|| avgMaxThresholdToDelay == 0`
        // clause exists for (see also test/Stream4/VenueRecall_InstantLane.t.sol).
        vm.prank(address(cdp));
        vm.expectRevert(LiquidationEngine.InstantModeNotLiquidatable.selector);
        engine.liquidate(pid, ALICE, KEEPER);
        assertFalse(engine.hasArmedTimer(ALICE, pid), "no timer armed on a solvent stable position");
    }

    /// @notice Exactly AT max LTV is not liquidatable (strict `>`), one tick
    ///         past it is — no dead zone and no early seizure.
    function test_StableOnly_BoundaryIsStrictlyAboveMaxLtv() public {
        _wireRealEngine();
        // 10,000 USDS, debt 8,550 ⇒ LTV == 90% exactly at price 0.95.
        uint256 pid = _open(USDS, 10_000e18, 8_550e18);
        oracle.setPrice(USDS, 95e16);
        (,,,,,,, uint256 ltv,) = cdp.positionCollateral(pid, ALICE);
        assertEq(ltv, STABLE_LTV, "precondition: exactly at the line");
        vm.prank(KEEPER);
        vm.expectRevert(Cdp.InsolventAfterAction.selector);
        cdp.liquidate(pid, ALICE);

        oracle.setPrice(USDS, 9499e14); // one notch lower
        uint256 debtBefore = cdp.positionDebt(pid);
        vm.prank(KEEPER);
        cdp.liquidate(pid, ALICE);
        assertLt(cdp.positionDebt(pid), debtBefore, "one tick past the line: seized, no delay");
        assertFalse(engine.hasArmedTimer(ALICE, pid));
    }
}
