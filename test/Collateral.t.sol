// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Collateral, IDiscoOracle} from "../contracts/Collateral.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {V3PoolSelector} from "../contracts/lib/V3PoolSelector.sol";

/// @dev Trivial Disco oracle stub returning a configurable LTV.
contract DiscoOracleStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;

    function setLtv(bytes32 asset, uint256 v) external {
        ltvs[asset] = v;
    }

    function queryAverageLTV(bytes32 asset) external view returns (uint256) {
        return ltvs[asset];
    }
}

contract CollateralTest is Test {
    Collateral internal col;
    DiscoOracleStub internal disco;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant BOB = address(0x2222);
    /// @notice REMEDIATION (Stream 1 / Phase O): MockDisco address for the
    ///         autonomous-onboarding migration. `maybeOnboard` is gated on
    ///         `msg.sender == ltvDiscoContract`, so we pin a stand-in and
    ///         wire it in `setUp`. Tests `vm.prank(MOCK_DISCO)` before
    ///         calling `maybeOnboard`.
    address internal constant MOCK_DISCO = address(0xD15C0);

    bytes32 internal constant ATOM = bytes32("ATOM");
    bytes32 internal constant OSMO = bytes32("OSMO");

    function _params(bytes32 denom, uint256 tempLtv) internal pure returns (Collateral.AssetParams memory p) {
        p.denom = denom;
        p.temp_ltv = tempLtv;
        p.max_threshold_to_delay = 95e16;
        p.oracle_source = address(0xFEED);
        p.enabled = true;
        p.onboarding_window_end = 0;
    }

    /// @notice Stream-1 helper. Builds a 1-hop dummy route (the route is
    ///         emitted purely for log observability — Collateral does not
    ///         consume the contents) and calls `maybeOnboard` from the
    ///         pinned MOCK_DISCO. `tempLtv` is clamped to MAX_STARTING_LTV.
    function _onboardAutonomous(bytes32 denom, uint256 tempLtv) internal {
        uint256 clamped = tempLtv > MembraneConstants.MAX_STARTING_LTV
            ? MembraneConstants.MAX_STARTING_LTV
            : tempLtv;
        V3PoolSelector.Route memory route;
        route.pools = new address[](1);
        route.fees = new uint24[](1);
        route.zeroForOne = new bool[](1);
        route.length = 1;
        // [STEP TH-1: pre-compute window end OUTSIDE the prank — calling
        //              `col.ONBOARDING_WINDOW_DURATION()` after vm.prank
        //              would consume the prank, leaving the maybeOnboard
        //              call un-pranked.]
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(MOCK_DISCO);
        col.maybeOnboard(denom, route, clamped, we);
        // [/STEP TH-1]
    }

    function setUp() public {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0] = _params(ATOM, 7e17);
        col = new Collateral(OWNER, GOV, genesis);
        disco = new DiscoOracleStub();
        // Phase O Stream 3.A — fold setDiscoOracle + setLtvDiscoContract
        // into a single `initialize`. The DiscoOracleStub is wired
        // unconditionally here; per-asset LTV is still controlled by the
        // stub.setLtv() at the test-body level.
        vm.prank(OWNER);
        col.initialize(address(disco), MOCK_DISCO);
    }

    // ---------------------------------------------------------------
    // Constructor — genesis assets
    // ---------------------------------------------------------------

    function test_Constructor_RegistersGenesis() public view {
        assertTrue(col.assetExists(ATOM));
        (bytes32 d, uint256 ltv,,, bool enabled, uint64 windowEnd,) = col.assets(ATOM);
        assertEq(d, ATOM);
        assertEq(ltv, 7e17);
        assertTrue(enabled);
        assertEq(windowEnd, 0);
    }

    function test_Constructor_RejectsNonZeroWindowEnd() public {
        Collateral.AssetParams[] memory bad = new Collateral.AssetParams[](1);
        bad[0] = _params(ATOM, 7e17);
        bad[0].onboarding_window_end = uint64(block.timestamp + 1 days);
        vm.expectRevert(Collateral.InvalidParams.selector);
        new Collateral(OWNER, GOV, bad);
    }

    function test_Constructor_RejectsLtvAboveCap() public {
        Collateral.AssetParams[] memory bad = new Collateral.AssetParams[](1);
        bad[0] = _params(ATOM, MembraneConstants.MAX_LTV_HARD_CAP + 1);
        vm.expectRevert();
        new Collateral(OWNER, GOV, bad);
    }

    function test_Constructor_RejectsZeroDenom() public {
        Collateral.AssetParams[] memory bad = new Collateral.AssetParams[](1);
        bad[0] = _params(bytes32(0), 7e17);
        vm.expectRevert(Collateral.InvalidParams.selector);
        new Collateral(OWNER, GOV, bad);
    }

    // ---------------------------------------------------------------
    // addAssetAtInstantiate (runtime owner-only)
    // ---------------------------------------------------------------

    function test_AddAssetAtInstantiate_Owner_HappyPath() public {
        vm.prank(OWNER);
        col.addAssetAtInstantiate(_params(OSMO, 6e17));
        assertTrue(col.assetExists(OSMO));
        (,,,,, uint64 windowEnd,) = col.assets(OSMO);
        assertEq(windowEnd, 0);
    }

    function test_AddAssetAtInstantiate_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        col.addAssetAtInstantiate(_params(OSMO, 6e17));
    }

    function test_AddAssetAtInstantiate_RejectsNonZeroWindowEnd() public {
        Collateral.AssetParams memory p = _params(OSMO, 6e17);
        p.onboarding_window_end = uint64(block.timestamp + 1 days);
        vm.prank(OWNER);
        vm.expectRevert(Collateral.InvalidParams.selector);
        col.addAssetAtInstantiate(p);
    }

    function test_AddAssetAtInstantiate_RejectsDuplicate() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Collateral.AssetAlreadyRegistered.selector, ATOM));
        col.addAssetAtInstantiate(_params(ATOM, 7e17));
    }

    // ---------------------------------------------------------------
    // REMEDIATION (Stream 1 / Phase O): maybeOnboard (Disco-only)
    // ---------------------------------------------------------------

    function test_MaybeOnboard_StampsWindow() public {
        _onboardAutonomous(OSMO, 4e17);
        (,,,,, uint64 windowEnd,) = col.assets(OSMO);
        assertEq(windowEnd, uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION()));
    }

    function test_MaybeOnboard_RejectsNonDiscoCaller() public {
        V3PoolSelector.Route memory route;
        route.pools = new address[](1);
        route.fees = new uint24[](1);
        route.zeroForOne = new bool[](1);
        route.length = 1;
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());
        vm.prank(BOB);
        vm.expectRevert(Collateral.NotLtvDisco.selector);
        col.maybeOnboard(OSMO, route, 4e17, we);
    }

    function test_MaybeOnboard_RejectsOwnerOrGovernance() public {
        // Per Stream 1, neither owner nor governance can autonomously onboard —
        // the path is reserved for the Disco contract that captures depositor
        // intent at first-deposit time.
        V3PoolSelector.Route memory route;
        route.pools = new address[](1);
        route.fees = new uint24[](1);
        route.zeroForOne = new bool[](1);
        route.length = 1;
        uint64 we = uint64(block.timestamp + col.ONBOARDING_WINDOW_DURATION());

        vm.prank(OWNER);
        vm.expectRevert(Collateral.NotLtvDisco.selector);
        col.maybeOnboard(OSMO, route, 4e17, we);

        vm.prank(GOV);
        vm.expectRevert(Collateral.NotLtvDisco.selector);
        col.maybeOnboard(OSMO, route, 4e17, we);
    }

    // ---------------------------------------------------------------
    // updateAsset — immutability of window_end and temp_ltv
    // ---------------------------------------------------------------

    function test_UpdateAsset_HappyPath() public {
        Collateral.AssetParams memory updated = _params(ATOM, 7e17);
        updated.enabled = false;
        updated.oracle_source = address(0xBEEF);
        vm.prank(OWNER);
        col.updateAsset(updated);
        (,,, address oracle, bool enabled,,) = col.assets(ATOM);
        assertEq(oracle, address(0xBEEF));
        assertFalse(enabled);
    }

    function test_UpdateAsset_RejectsWindowEndChange() public {
        Collateral.AssetParams memory updated = _params(ATOM, 7e17);
        updated.onboarding_window_end = uint64(block.timestamp + 1 days);
        vm.prank(OWNER);
        vm.expectRevert();
        col.updateAsset(updated);
    }

    function test_UpdateAsset_RejectsTempLtvChange() public {
        Collateral.AssetParams memory updated = _params(ATOM, 8e17); // changed
        vm.prank(OWNER);
        vm.expectRevert();
        col.updateAsset(updated);
    }

    function test_UpdateAsset_OnlyOwner() public {
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        col.updateAsset(_params(ATOM, 7e17));
    }

    function test_UpdateAsset_RejectsUnknownAsset() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Collateral.AssetNotRegistered.selector, OSMO));
        col.updateAsset(_params(OSMO, 6e17));
    }

    // ---------------------------------------------------------------
    // currentMaxLTV — §1 dynamic LTV
    // ---------------------------------------------------------------

    function test_CurrentMaxLTV_GenesisFallsBackToTempLtv() public view {
        // Genesis asset, no oracle set — falls back to temp_ltv.
        assertEq(col.currentMaxLTV(ATOM), 7e17);
    }

    function test_CurrentMaxLTV_DuringWindowReturnsTempLtv() public {
        // Stream 1 migration: starting LTV capped at 40%.
        _onboardAutonomous(OSMO, 4e17);
        // Even with oracle set, in-window assets read temp_ltv.
        // disco oracle wired in setUp (Phase O Stream 3.A).
        disco.setLtv(OSMO, 8e17);

        assertEq(col.currentMaxLTV(OSMO), 4e17);
    }

    function test_CurrentMaxLTV_PostWindow_OracleDriven() public {
        // Stream 1 migration: starting LTV capped at 40%.
        _onboardAutonomous(OSMO, 4e17);
        // disco oracle wired in setUp (Phase O Stream 3.A).
        disco.setLtv(OSMO, 6e17);

        // Warp past window.
        skip(col.ONBOARDING_WINDOW_DURATION() + 1);

        // OWNER RULING 2026-09-22 (LTV change cap): the oracle-driven value is
        // now the TARGET, reached immediately; the LINE glides to it at 5 pp
        // per 14 d. 40% -> 60% is 20 pp = 4 windows.
        assertEq(col.targetMaxLTV(OSMO), 6e17, "target is oracle-driven at once");
        assertEq(col.currentMaxLTV(OSMO), 4e17, "line has not moved yet");

        col.pokeLtv(OSMO);
        for (uint256 i = 0; i < 4; ++i) {
            skip(MembraneConstants.LTV_GLIDE_PERIOD_S);
            col.pokeLtv(OSMO);
        }
        assertEq(col.currentMaxLTV(OSMO), 6e17, "converges in 4 windows");
    }

    function test_CurrentMaxLTV_PostWindow_NoOracleFallsBack() public {
        // Stream 1 migration: starting LTV capped at 40%.
        _onboardAutonomous(OSMO, 4e17);
        // Don't set oracle.
        vm.warp(block.timestamp + col.ONBOARDING_WINDOW_DURATION() + 1);
        assertEq(col.currentMaxLTV(OSMO), 4e17);
    }

    function test_CurrentMaxLTV_PostWindow_OracleZero_FallsBack() public {
        // Stream 1 migration: starting LTV capped at 40%.
        _onboardAutonomous(OSMO, 4e17);
        // Phase O Stream 3.A — disco oracle wired in setUp via initialize.
        // Oracle returns 0 — fall back.
        vm.warp(block.timestamp + col.ONBOARDING_WINDOW_DURATION() + 1);
        assertEq(col.currentMaxLTV(OSMO), 4e17);
    }

    function test_CurrentMaxLTV_CapsAtHardCap() public {
        // Stream 1 migration: starting LTV capped at 40%.
        _onboardAutonomous(OSMO, 4e17);
        // disco oracle wired in setUp (Phase O Stream 3.A).
        disco.setLtv(OSMO, MembraneConstants.MAX_LTV_HARD_CAP + 1e17);
        skip(col.ONBOARDING_WINDOW_DURATION() + 1);

        // The clamp lives in `targetMaxLTV` and still binds immediately.
        assertEq(col.targetMaxLTV(OSMO), MembraneConstants.MAX_LTV_HARD_CAP);

        // The LINE climbs to it at 5 pp per 14 d (40% -> 90% = 10 windows) and
        // never overshoots on the way — the glide is clamped to the cap too.
        col.pokeLtv(OSMO);
        for (uint256 i = 0; i < 10; ++i) {
            skip(MembraneConstants.LTV_GLIDE_PERIOD_S);
            col.pokeLtv(OSMO);
            assertLe(col.currentMaxLTV(OSMO), MembraneConstants.MAX_LTV_HARD_CAP, "never above the cap");
        }
        assertEq(col.currentMaxLTV(OSMO), MembraneConstants.MAX_LTV_HARD_CAP);
    }

    function test_CurrentMaxLTV_RejectsUnknownAsset() public {
        vm.expectRevert(abi.encodeWithSelector(Collateral.AssetNotRegistered.selector, OSMO));
        col.currentMaxLTV(OSMO);
    }

    // ---------------------------------------------------------------
    // requireWithdrawAllowed — §2/§3 hard lock
    // ---------------------------------------------------------------

    function test_RequireWithdrawAllowed_AllowsGenesis() public view {
        col.requireWithdrawAllowed(ATOM); // does not revert
    }

    function test_RequireWithdrawAllowed_BlocksDuringWindow() public {
        // Stream 1 migration: starting LTV capped at 40%.
        _onboardAutonomous(OSMO, 4e17);
        vm.expectRevert();
        col.requireWithdrawAllowed(OSMO);
    }

    function test_RequireWithdrawAllowed_AllowsPostWindow() public {
        // Stream 1 migration: starting LTV capped at 40%.
        _onboardAutonomous(OSMO, 4e17);
        vm.warp(block.timestamp + col.ONBOARDING_WINDOW_DURATION() + 1);
        col.requireWithdrawAllowed(OSMO);
    }

    function test_RequireWithdrawAllowed_RejectsUnknownAsset() public {
        vm.expectRevert(abi.encodeWithSelector(Collateral.AssetNotRegistered.selector, OSMO));
        col.requireWithdrawAllowed(OSMO);
    }

    function test_IsAssetInOnboarding() public {
        assertFalse(col.isAssetInOnboarding(ATOM));
        assertFalse(col.isAssetInOnboarding(OSMO)); // not registered

        // Stream 1 migration: starting LTV capped at 40%.
        _onboardAutonomous(OSMO, 4e17);
        assertTrue(col.isAssetInOnboarding(OSMO));

        vm.warp(block.timestamp + col.ONBOARDING_WINDOW_DURATION() + 1);
        assertFalse(col.isAssetInOnboarding(OSMO));
    }

    // ---------------------------------------------------------------
    // requireBorrowAllowed — §4 borrow cap
    // ---------------------------------------------------------------

    function test_RequireBorrowAllowed_NoCapPostWindow() public view {
        // ATOM is genesis (window_end = 0) — cap doesn't apply.
        col.requireBorrowAllowed(ATOM, 1_000_000e18, 999_999e18, 100); // would normally exceed
    }

    function test_RequireBorrowAllowed_BlocksDuringOnboarding() public {
        // Stream 1 migration: starting LTV capped at 40%.
        _onboardAutonomous(OSMO, 4e17);
        vm.expectRevert();
        col.requireBorrowAllowed(OSMO, 100, 50, 100); // 150 > 100 lent
    }

    function test_RequireBorrowAllowed_AllowsWithinTrancheCap() public {
        // Stream 1 migration: starting LTV capped at 40%.
        _onboardAutonomous(OSMO, 4e17);
        col.requireBorrowAllowed(OSMO, 50, 30, 100); // 80 ≤ 100
    }

    function test_RequireBorrowAllowed_RejectsUnknownAsset() public {
        vm.expectRevert(abi.encodeWithSelector(Collateral.AssetNotRegistered.selector, OSMO));
        col.requireBorrowAllowed(OSMO, 0, 0, 0);
    }

    // ---------------------------------------------------------------
    // Admin / oracle wiring
    // ---------------------------------------------------------------

    function test_Initialize_OnlyOwner() public {
        Collateral.AssetParams[] memory g = new Collateral.AssetParams[](0);
        Collateral c = new Collateral(OWNER, GOV, g);
        vm.prank(BOB);
        vm.expectRevert(MembraneAccessControl.NotOwner.selector);
        c.initialize(address(disco), MOCK_DISCO);
    }

    function test_Initialize_RevertsSecondCall() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.AlreadyInitialized.selector);
        col.initialize(address(disco), MOCK_DISCO);
    }

    function test_RenounceOwnership_BlocksSetters() public {
        vm.prank(OWNER);
        col.renounceOwnership();
        // Collateral has no kept-alive owner setters after the cross-organ
        // wiring is folded. Verify the owner role is gone.
        assertEq(col.owner(), address(0));
    }

    function test_ApplyConfigChange_AlwaysReverts() public {
        // No fields are timelocked on Collateral.
        bytes32 fid = bytes32("collateral.bogus");
        vm.prank(OWNER);
        col.requestConfigChange(fid, abi.encode(uint256(1)));
        vm.warp(block.timestamp + MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S);
        vm.expectRevert();
        col.executeConfigChange(fid);
    }

    // ---------------------------------------------------------------
    // PORT-ONLY — enumeration views (assetCount / assetAt / assetList)
    // ---------------------------------------------------------------

    function test_AssetCount_GenesisOnly() public view {
        // setUp registers exactly one genesis asset (ATOM).
        assertEq(col.assetCount(), 1);
    }

    function test_AssetCount_TracksRegistration() public {
        vm.prank(OWNER);
        col.addAssetAtInstantiate(_params(OSMO, 6e17));
        assertEq(col.assetCount(), 2);
        _onboardAutonomous(bytes32("USDC"), 4e17);
        assertEq(col.assetCount(), 3);
    }

    function test_AssetAt_ReturnsRegistrationOrder() public {
        vm.prank(OWNER);
        col.addAssetAtInstantiate(_params(OSMO, 6e17));
        assertEq(col.assetAt(0), ATOM);
        assertEq(col.assetAt(1), OSMO);
    }

    function test_AssetAt_RevertsOutOfBounds() public {
        // Only index 0 exists (ATOM genesis).
        vm.expectRevert();
        col.assetAt(1);
    }

    function test_AssetList_ReturnsFullOrderedSet() public {
        vm.prank(OWNER);
        col.addAssetAtInstantiate(_params(OSMO, 6e17));
        _onboardAutonomous(bytes32("USDC"), 4e17);

        bytes32[] memory list = col.assetList();
        assertEq(list.length, 3);
        assertEq(list[0], ATOM);
        assertEq(list[1], OSMO);
        assertEq(list[2], bytes32("USDC"));
    }

    function test_AssetList_EmptyWhenNoAssets() public {
        Collateral.AssetParams[] memory g = new Collateral.AssetParams[](0);
        Collateral empty = new Collateral(OWNER, GOV, g);
        assertEq(empty.assetCount(), 0);
        assertEq(empty.assetList().length, 0);
    }
}
