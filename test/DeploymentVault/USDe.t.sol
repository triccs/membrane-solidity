// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DVFixture} from "./DVFixture.sol";
import {ERC4626Upgradeable} from
    "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";

import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVaultUSDe} from "../../contracts/vaults/DeploymentVaultUSDe.sol";
import {MockStakedUsde} from "./MockStakedUsde.sol";
import {VaultLens} from "../../contracts/lens/VaultLens.sol";

/// @notice sUSDe variant battery: venue-asset conformance at init, 4626
///         share-rate valuation, the COOLDOWN regime (venue reads illiquid,
///         recall/withdraw degrade to buffer-only) and the two cooldown
///         cranks (`startCooldown` / `claimUnstake`) including their access
///         rules and value conservation.
contract DeploymentVaultUSDeTest is DVFixture {
    MockStakedUsde internal sUsde; // asset == CDT (the fixture's "USDe")
    DeploymentVaultUSDe internal implUsde;
    DeploymentVaultUSDe internal vaultUsde;

    uint256 internal constant SEED = 10_000e18; // factory probe seed
    uint256 internal constant DEAD = 5_000e18; // half the seed stays forever
    uint24 internal constant COOLDOWN = 7 days;

    // Cold-account measurements on 2026-09-09 with Solc 0.8.28 / `forge test
    // --offline --threads 1`: start 115,081; claim 39,231; sum 154,321 gas.
    // The round ceilings leave 20-27% codegen headroom while still catching
    // a new storage-heavy branch. They imply no keeper reimbursement policy.
    uint256 internal constant START_COOLDOWN_GAS_CEILING = 140_000;
    uint256 internal constant CLAIM_UNSTAKE_GAS_CEILING = 50_000;
    uint256 internal constant COOLDOWN_LIFECYCLE_GAS_CEILING = 185_000;

    VaultLens internal lens;

    function setUp() public override {
        super.setUp();
        lens = new VaultLens();
        implUsde = new DeploymentVaultUSDe();
        vm.prank(OWNER);
        factory.registerImplementation(bytes32("susde"), address(implUsde));

        sUsde = new MockStakedUsde(IERC20(address(cdt)));
        vm.startPrank(CREATOR);
        cdt.approve(address(factory), type(uint256).max);
        vaultUsde = DeploymentVaultUSDe(
            factory.createVault(
                bytes32("susde"), address(cdt), "dvSUSDE", "dvSUSDE", abi.encode(address(sUsde)), SEED
            )
        );
        vm.stopPrank();
    }

    function _useMutableVault() internal {
        vaultUsde = DeploymentVaultUSDe(
            _createMutableVaultInstance(
                address(implUsde), address(cdt), "mutable-dvSUSDE", abi.encode(address(sUsde))
            )
        );
        assertFalse(factory.isFactoryVault(address(vaultUsde)), "mutable fixture admitted");
    }

    // =================================================================
    // Initialization / venue-asset conformance
    // =================================================================

    function test_initialize_storesSUsdeAndZeroesCooldownState() public view {
        assertEq(address(vaultUsde.sUsde()), address(sUsde), "sUSDe not wired");
        assertEq(vaultUsde.asset(), address(cdt), "asset not wired");
        assertEq(vaultUsde.coolingAssets(), 0);
        assertEq(vaultUsde.cooldownStartedAt(), 0);
        assertEq(vaultUsde.owner(), address(0), "admitted vault retains owner");
        assertTrue(vaultUsde.upgradesRenounced(), "admitted vault remains upgradeable");
    }

    function test_initialize_rejectsVenueAssetMismatch() public {
        // sUSDe whose underlying is USDC, wired into a CDT-denominated vault.
        MockStakedUsde wrong = new MockStakedUsde(IERC20(address(usdc)));
        vm.startPrank(CREATOR);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeploymentVaultUSDe.VenueAssetMismatch.selector, address(usdc), address(cdt)
            )
        );
        factory.createVault(
            bytes32("susde"), address(cdt), "x", "x", abi.encode(address(wrong)), SEED
        );
        vm.stopPrank();
    }

    function test_initialize_rejectsZeroVenue() public {
        vm.startPrank(CREATOR);
        vm.expectRevert(DeploymentVaultBase.ZeroAddress.selector);
        factory.createVault(bytes32("susde"), address(cdt), "x", "x", abi.encode(address(0)), SEED);
        vm.stopPrank();
    }

    // =================================================================
    // Staking path + valuation
    // =================================================================

    function test_deposit_stakesIntoSUsde() public {
        _deposit(vaultUsde, ALICE, 100_000e18);

        uint256 shares = sUsde.balanceOf(address(vaultUsde));
        assertGt(shares, 0, "nothing staked");
        assertEq(vaultUsde.cdtBufferLedger(), 0, "CDT vault has no CDT slice");
        // totalAssets is EXACTLY idle + previewRedeem(position) + cooling.
        assertEq(
            vaultUsde.idleLedger() + sUsde.previewRedeem(shares),
            vaultUsde.totalAssets(),
            "ledger identity"
        );
        assertApproxEqAbs(vaultUsde.totalAssets(), 100_000e18 + DEAD, 2e18);
        assertApproxEqAbs(vaultUsde.idleLedger(), (100_000e18 + DEAD) / 20, 1e18);
        assertEq(cdt.allowance(address(vaultUsde), address(sUsde)), 0, "dangling approval");
    }

    function test_shareRateGrowth_accruesToVaultRate() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        uint256 rate0 = vaultUsde.convertToAssets(1e18);

        // Ethena yield: USDe lands on sUSDe and the share rate rises.
        vm.prank(OWNER);
        cdt.mint(address(sUsde), 10_000e18);
        sUsde.accrueYield(10_000e18);

        assertGt(vaultUsde.convertToAssets(1e18), rate0, "yield not reflected in rate");
        assertApproxEqAbs(vaultUsde.totalAssets(), 110_000e18 + DEAD, 2e18);
    }

    function test_withdraw_exitsThroughSUsdeWhileCooldownIsOff() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        uint256 preBal = cdt.balanceOf(ALICE);
        uint256 preShares = vaultUsde.balanceOf(ALICE);
        uint256 prePosition = sUsde.balanceOf(address(vaultUsde));

        vm.prank(ALICE);
        uint256 burned = vaultUsde.withdraw(40_000e18, ALICE, ALICE);

        assertEq(cdt.balanceOf(ALICE) - preBal, 40_000e18, "short delivery");
        assertEq(preShares - vaultUsde.balanceOf(ALICE), burned, "share burn mismatch");
        assertLt(sUsde.balanceOf(address(vaultUsde)), prePosition, "venue not tapped");
        assertApproxEqAbs(vaultUsde.totalAssets(), 60_000e18 + DEAD, 2e18);
        assertLe(vaultUsde.idleLedger(), cdt.balanceOf(address(vaultUsde)));
    }

    function test_redeem_roundTripsAtTheSameRate() public {
        uint256 shares = _deposit(vaultUsde, ALICE, 50_000e18);
        uint256 preview = vaultUsde.previewRedeem(shares);
        uint256 preBal = cdt.balanceOf(ALICE);

        vm.prank(ALICE);
        uint256 got = vaultUsde.redeem(shares, ALICE, ALICE);

        assertEq(got, preview, "preview/redeem divergence");
        assertEq(cdt.balanceOf(ALICE) - preBal, got);
        assertApproxEqAbs(got, 50_000e18, 1e18, "round-trip lost value");
        assertEq(vaultUsde.balanceOf(ALICE), 0);
    }

    // =================================================================
    // Cooldown regime: the venue reads ILLIQUID, valuation is untouched
    // =================================================================

    function test_cooldownOn_venueReadsIlliquidButValuationHolds() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        uint256 ta = vaultUsde.totalAssets();
        uint256 idle = vaultUsde.idleLedger();

        sUsde.setCooldownDuration(COOLDOWN);

        assertEq(vaultUsde.extVenueLiquid(), 0, "cooldown must read as illiquid");
        assertApproxEqAbs(vaultUsde.totalAssets(), ta, 1, "valuation must be untouched");
        // Withdrawals + recall degrade to buffer-only, with no special-casing.
        assertEq(vaultUsde.maxWithdraw(ALICE), idle, "maxWithdraw not buffer-bounded");
        assertEq(vaultUsde.retrievableCdt(ALICE), idle, "retrievable not buffer-bounded");
    }

    function test_cooldownOn_withdrawIsBoundedToTheBuffer() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        uint256 idle = vaultUsde.idleLedger();

        // Beyond the buffer: rejected UP FRONT (H11) rather than burning
        // shares for an under-delivered payout.
        vm.prank(ALICE);
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector, ALICE, idle + 1, idle
            )
        );
        vaultUsde.withdraw(idle + 1, ALICE, ALICE);

        // Exactly the buffer still works.
        uint256 preBal = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        vaultUsde.withdraw(idle, ALICE, ALICE);
        assertEq(cdt.balanceOf(ALICE) - preBal, idle);
    }

    function test_cooldownOn_recallDegradesToBufferOnly() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        uint256 idle = vaultUsde.idleLedger();

        uint256 preLE = cdt.balanceOf(LE);
        vm.prank(LE);
        uint256 sent = vaultUsde.repayUserDebt(ALICE, 100_000e18);

        assertEq(cdt.balanceOf(LE) - preLE, sent, "LE delta mismatch");
        assertApproxEqAbs(sent, idle, 1, "recall should be buffer-only under cooldown");
        assertGt(sent, 0);
    }

    // =================================================================
    // Cooldown cranks
    // =================================================================

    function test_startCooldown_movesThePositionAndConservesTotalAssets() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        uint256 ta = vaultUsde.totalAssets();
        uint256 position = sUsde.previewRedeem(sUsde.balanceOf(address(vaultUsde)));

        vm.prank(CREATOR); // owner may crank at any time
        vaultUsde.startCooldown();

        assertEq(sUsde.balanceOf(address(vaultUsde)), 0, "shares not cooled down");
        assertEq(vaultUsde.coolingAssets(), position, "cooling ledger mismatch");
        assertEq(vaultUsde.cooldownStartedAt(), uint64(block.timestamp));
        assertEq(sUsde.coolingOf(address(vaultUsde)), position, "venue-side cooling mismatch");
        // `_venueTotal` still counts the cooling slice ⇒ NAV is conserved.
        assertApproxEqAbs(vaultUsde.totalAssets(), ta, 1, "NAV lost across the cooldown hop");
    }

    function test_startCooldown_revertsForNonOwnerWhileInvested() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        vm.prank(KEEPER);
        vm.expectRevert(DeploymentVaultBase.NotDivested.selector);
        vaultUsde.startCooldown();
    }

    function test_startCooldown_isPermissionlessOnceDivested() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        // Divest recovers nothing under cooldown — that's the whole point.
        vm.prank(CREATOR);
        vaultUsde.divest();
        assertTrue(vaultUsde.divested());
        assertGt(sUsde.balanceOf(address(vaultUsde)), 0, "position should still be stuck");

        vm.prank(KEEPER); // anyone
        vaultUsde.startCooldown();
        assertGt(vaultUsde.coolingAssets(), 0, "keeper crank did not start the cooldown");
    }

    function test_startCooldown_revertsWithNothingCooling() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        vm.startPrank(CREATOR);
        vaultUsde.startCooldown();
        vm.expectRevert(DeploymentVaultUSDe.NothingCooling.selector);
        vaultUsde.startCooldown(); // position already fully cooled
        vm.stopPrank();
    }

    /// @dev Real StakedUSDeV2 gates `cooldownShares` behind `ensureCooldownOn`,
    ///      so the crank is only usable while the venue is in the cooldown
    ///      regime. The variant does NOT try/catch it — the revert bubbles.
    function test_startCooldown_revertsWhenTheVenueCooldownIsOff() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        assertEq(sUsde.cooldownDuration(), 0);
        vm.prank(CREATOR);
        vm.expectRevert(bytes("cooldown off"));
        vaultUsde.startCooldown();
    }

    function test_claimUnstake_creditsIdleAndClearsTheCoolingLedger() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        vm.prank(CREATOR);
        vaultUsde.startCooldown();

        uint256 ta = vaultUsde.totalAssets();
        uint256 cooling = vaultUsde.coolingAssets();
        uint256 preIdle = vaultUsde.idleLedger();

        vm.warp(block.timestamp + COOLDOWN);
        vm.prank(KEEPER); // permissionless
        vaultUsde.claimUnstake();

        assertEq(vaultUsde.coolingAssets(), 0, "cooling ledger not cleared");
        assertEq(vaultUsde.idleLedger(), preIdle + cooling, "idle not credited the full claim");
        assertLe(vaultUsde.idleLedger(), cdt.balanceOf(address(vaultUsde)), "ledger > balance");
        assertApproxEqAbs(vaultUsde.totalAssets(), ta, 1, "NAV lost across the unstake");
    }

    function test_claimUnstake_revertsWithNothingCooling() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        vm.prank(KEEPER);
        vm.expectRevert(DeploymentVaultUSDe.NothingCooling.selector);
        vaultUsde.claimUnstake();
    }

    function test_claimUnstake_revertsBeforeTheCooldownElapses() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        vm.prank(CREATOR);
        vaultUsde.startCooldown();

        vm.warp(block.timestamp + COOLDOWN - 1);
        vm.prank(KEEPER);
        vm.expectRevert(bytes("still cooling"));
        vaultUsde.claimUnstake();
    }

    function test_Gas_startCooldown_permissionlessDivestedCrank() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        vm.prank(CREATOR);
        vaultUsde.divest();

        _coolCooldownPath();
        vm.prank(KEEPER);
        uint256 gasBefore = gasleft();
        vaultUsde.startCooldown();
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("DeploymentVaultUSDe startCooldown gas", gasUsed);
        assertLt(gasUsed, START_COOLDOWN_GAS_CEILING, "startCooldown gas ceiling");
        assertEq(sUsde.balanceOf(address(vaultUsde)), 0, "gas path did not cool shares");
        assertGt(vaultUsde.coolingAssets(), 0, "gas path did not record cooling assets");
    }

    function test_Gas_claimUnstake_permissionlessMatureCrank() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        vm.prank(CREATOR);
        vaultUsde.startCooldown();
        vm.warp(block.timestamp + COOLDOWN);
        uint256 cooling = vaultUsde.coolingAssets();
        uint256 idleBefore = vaultUsde.idleLedger();

        _coolCooldownPath();
        vm.prank(KEEPER);
        uint256 gasBefore = gasleft();
        vaultUsde.claimUnstake();
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("DeploymentVaultUSDe claimUnstake gas", gasUsed);
        assertLt(gasUsed, CLAIM_UNSTAKE_GAS_CEILING, "claimUnstake gas ceiling");
        assertEq(vaultUsde.coolingAssets(), 0, "gas path did not clear cooling assets");
        assertEq(vaultUsde.idleLedger(), idleBefore + cooling, "gas path did not credit idle");
    }

    function test_Gas_delayedExit_twoCallLifecycle() public {
        _useMutableVault();
        address keeperA = address(0x4444);
        address keeperB = address(0x5555);
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        vm.prank(CREATOR);
        vaultUsde.divest();

        _coolCooldownPath();
        vm.prank(keeperA);
        uint256 gasBefore = gasleft();
        vaultUsde.startCooldown();
        uint256 startGas = gasBefore - gasleft();
        uint256 cooling = vaultUsde.coolingAssets();
        uint256 idleBefore = vaultUsde.idleLedger();

        vm.warp(block.timestamp + COOLDOWN);
        _coolCooldownPath();
        vm.prank(keeperB);
        gasBefore = gasleft();
        vaultUsde.claimUnstake();
        uint256 claimGas = gasBefore - gasleft();
        uint256 lifecycleGas = startGas + claimGas;

        emit log_named_uint("DeploymentVaultUSDe two-call lifecycle gas", lifecycleGas);
        assertLt(lifecycleGas, COOLDOWN_LIFECYCLE_GAS_CEILING, "async exit lifecycle gas ceiling");
        assertEq(vaultUsde.coolingAssets(), 0, "lifecycle did not clear cooling assets");
        assertEq(vaultUsde.idleLedger(), idleBefore + cooling, "lifecycle did not credit idle");
    }

    /// @dev Model each permissionless crank as its own transaction by making
    ///      every external account touched by the call cold immediately before
    ///      the gasleft delta. Setup, warp and assertions stay outside the pin.
    function _coolCooldownPath() internal {
        vm.cool(address(vaultUsde));
        vm.cool(address(sUsde));
        vm.cool(address(cdt));
    }

    function test_delayedExit_arbitraryKeepersProgressExactlyOnceAndConserveAccounting() public {
        _useMutableVault();
        address keeperA = address(0x4444);
        address keeperB = address(0x5555);
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        uint256 navBefore = vaultUsde.totalAssets();

        vm.prank(keeperA);
        vm.expectRevert(DeploymentVaultBase.NotDivested.selector);
        vaultUsde.startCooldown();

        vm.prank(CREATOR);
        vaultUsde.divest();
        assertTrue(vaultUsde.divested(), "divest must open the permissionless exit path");
        uint256 navAfterDivest = vaultUsde.totalAssets();
        assertApproxEqAbs(navAfterDivest, navBefore, 1, "divest changed NAV while the venue is locked");

        vm.prank(keeperA);
        vaultUsde.startCooldown();
        uint256 cooling = vaultUsde.coolingAssets();
        uint64 startedAt = vaultUsde.cooldownStartedAt();
        assertGt(cooling, 0, "keeper A did not create the delayed exit");
        assertApproxEqAbs(vaultUsde.totalAssets(), navAfterDivest, 1, "cooldown start changed NAV");

        vm.prank(keeperB);
        vm.expectRevert(DeploymentVaultUSDe.NothingCooling.selector);
        vaultUsde.startCooldown();
        assertEq(vaultUsde.cooldownStartedAt(), startedAt, "repeated start reset the maturity clock");
        assertEq(vaultUsde.coolingAssets(), cooling, "repeated start changed the pending claim");

        vm.warp(uint256(startedAt) + COOLDOWN - 1);
        vm.prank(keeperB);
        vm.expectRevert(bytes("still cooling"));
        vaultUsde.claimUnstake();
        assertEq(vaultUsde.coolingAssets(), cooling, "premature claim changed accounting");

        uint256 idleBeforeClaim = vaultUsde.idleLedger();
        uint256 keeperABefore = cdt.balanceOf(keeperA);
        uint256 keeperBBefore = cdt.balanceOf(keeperB);
        vm.warp(uint256(startedAt) + COOLDOWN);
        vm.prank(keeperB);
        vaultUsde.claimUnstake();
        assertEq(vaultUsde.coolingAssets(), 0, "mature claim did not clear pending assets");
        assertEq(vaultUsde.idleLedger(), idleBeforeClaim + cooling, "mature claim was not credited once");
        assertApproxEqAbs(vaultUsde.totalAssets(), navAfterDivest, 1, "claim changed accounted NAV");

        uint256 idleAfterClaim = vaultUsde.idleLedger();
        vm.prank(keeperA);
        vm.expectRevert(DeploymentVaultUSDe.NothingCooling.selector);
        vaultUsde.claimUnstake();
        assertEq(vaultUsde.idleLedger(), idleAfterClaim, "repeated claim double-credited idle");
        assertEq(cdt.balanceOf(keeperA), keeperABefore, "cooldown starter received principal");
        assertEq(cdt.balanceOf(keeperB), keeperBBefore, "unstake claimer received principal");
    }

    /// @notice The full documented divest path under cooldown:
    ///         divest → startCooldown → wait → claimUnstake → users exit.
    function test_divestUnderCooldown_walksTheCrankPathToFullExit() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        uint256 claim = vaultUsde.convertToAssets(vaultUsde.balanceOf(ALICE));

        vm.prank(CREATOR);
        vaultUsde.divest();
        vaultUsde.startCooldown();
        vm.warp(block.timestamp + COOLDOWN);
        vaultUsde.claimUnstake();

        // Everything is idle now, so ALICE's full claim is withdrawable.
        assertEq(sUsde.balanceOf(address(vaultUsde)), 0);
        assertApproxEqAbs(vaultUsde.maxWithdraw(ALICE), claim, 1, "claim not fully liquid");

        uint256 preBal = cdt.balanceOf(ALICE);
        uint256 aliceShares = vaultUsde.balanceOf(ALICE);
        vm.prank(ALICE);
        vaultUsde.redeem(aliceShares, ALICE, ALICE);
        assertApproxEqAbs(cdt.balanceOf(ALICE) - preBal, 100_000e18, 1e18, "exit lost value");
    }

    // =================================================================
    // AUTOSTART: a shortfall withdrawal starts the cooldown in-tx (A1)
    // =================================================================

    function test_autostart_shortfallWithdrawalStartsCooldown() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        uint256 idle = vaultUsde.idleLedger();
        assertGt(sUsde.balanceOf(address(vaultUsde)), 0, "precondition: staked");
        assertEq(vaultUsde.coolingAssets(), 0, "precondition: nothing cooling");

        // Withdraw the whole buffer: the refill can't be met by the (illiquid)
        // venue, so the same tx auto-starts the cooldown on the position.
        vm.prank(ALICE);
        vaultUsde.withdraw(idle, ALICE, ALICE);

        assertGt(vaultUsde.coolingAssets(), 0, "cooldown did not auto-start");
        assertEq(sUsde.balanceOf(address(vaultUsde)), 0, "position not fully cooled");
        assertEq(vaultUsde.cooldownStartedAt(), uint64(block.timestamp), "start ts unset");
        assertEq(vaultUsde.cooldownDurationSnapshot(), COOLDOWN, "duration not snapshotted");
    }

    function test_autostart_isNoOpWhenVenueIsLiquid() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        // Cooldown OFF ⇒ venue liquid ⇒ refill served from venue, no cooldown.
        uint256 idle = vaultUsde.idleLedger();
        vm.prank(ALICE);
        vaultUsde.withdraw(idle, ALICE, ALICE);
        assertEq(vaultUsde.coolingAssets(), 0, "must not cool while venue is liquid");
    }

    /// @dev THE GRIEFING CASE. Ethena resets the unlock for the WHOLE cooling
    ///      amount on every `cooldownShares`. A second shortfall withdrawal —
    ///      even with fresh sUSDe staked after the first cooldown — must NOT
    ///      call `cooldownShares` again, so the clock never moves.
    function test_autostart_secondWithdrawalDoesNotResetTheClock() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);

        uint256 idleA = vaultUsde.idleLedger();
        vm.prank(ALICE);
        vaultUsde.withdraw(idleA, ALICE, ALICE); // auto-start #1
        uint64 startedAt = vaultUsde.cooldownStartedAt();
        uint256 cooling0 = vaultUsde.coolingAssets();
        assertGt(cooling0, 0, "cooldown #1 did not start");

        // Fresh deposit RESTAKES into sUSDe (deposit works under cooldown), so
        // there IS a non-zero balance a naive re-start would cool + reset.
        _deposit(vaultUsde, BOB, 50_000e18);
        assertGt(sUsde.balanceOf(address(vaultUsde)), 0, "fresh stake expected");

        // Time passes, then BOB withdraws his buffer → shortfall again.
        vm.warp(block.timestamp + 1 days);
        uint256 idleB = vaultUsde.idleLedger();
        vm.prank(BOB);
        vaultUsde.withdraw(idleB, BOB, BOB);

        // The in-flight batch's clock is UNTOUCHED and the fresh stake is NOT
        // pulled into it (no second cooldownShares call).
        assertEq(vaultUsde.cooldownStartedAt(), startedAt, "clock was reset (griefing)");
        assertEq(vaultUsde.coolingAssets(), cooling0, "fresh stake wrongly folded in");
        assertGt(sUsde.balanceOf(address(vaultUsde)), 0, "fresh stake wrongly cooled");
    }

    function test_startCooldown_revertsAlreadyCoolingWithFreshBalance() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        vm.prank(CREATOR);
        vaultUsde.startCooldown();
        // Fresh stake while a batch cools.
        _deposit(vaultUsde, BOB, 50_000e18);
        assertGt(sUsde.balanceOf(address(vaultUsde)), 0);

        vm.prank(CREATOR);
        vm.expectRevert(DeploymentVaultUSDe.AlreadyCooling.selector);
        vaultUsde.startCooldown();
    }

    function test_autostart_thenClaimUnstakeCreditsIdle() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);

        uint256 idle = vaultUsde.idleLedger();
        vm.prank(ALICE);
        vaultUsde.withdraw(idle, ALICE, ALICE); // auto-start
        uint256 cooling = vaultUsde.coolingAssets();
        uint256 preIdle = vaultUsde.idleLedger();
        assertGt(cooling, 0);

        vm.warp(block.timestamp + COOLDOWN);
        vm.prank(KEEPER);
        vaultUsde.claimUnstake();

        assertEq(vaultUsde.coolingAssets(), 0, "cooling not cleared");
        assertEq(vaultUsde.idleLedger(), preIdle + cooling, "idle not credited");
        assertLe(vaultUsde.idleLedger(), cdt.balanceOf(address(vaultUsde)));
    }

    // =================================================================
    // Visibility views (B3)
    // =================================================================

    function test_pendingUnstake_reportsAmountEtaAndClaimability() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);

        (uint256 amt0, uint256 unlock0, bool claim0) = lens.pendingUnstake(address(vaultUsde));
        assertEq(amt0, 0);
        assertEq(unlock0, 0);
        assertFalse(claim0, "nothing cooling: not claimable");

        vm.prank(CREATOR);
        vaultUsde.startCooldown();
        uint256 startAt = block.timestamp;

        (uint256 amt1, uint256 unlock1, bool claim1) = lens.pendingUnstake(address(vaultUsde));
        assertEq(amt1, vaultUsde.coolingAssets(), "amount mismatch");
        assertEq(unlock1, startAt + COOLDOWN, "eta mismatch");
        assertFalse(claim1, "not yet claimable");

        vm.warp(startAt + COOLDOWN);
        (,, bool claim2) = lens.pendingUnstake(address(vaultUsde));
        assertTrue(claim2, "should be claimable at unlock");
    }

    function test_pendingUnstake_etaSurvivesGovernanceDurationChange() public {
        _useMutableVault();
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setCooldownDuration(COOLDOWN);
        vm.prank(CREATOR);
        vaultUsde.startCooldown();
        uint256 expected = block.timestamp + COOLDOWN;

        // Ethena governance shortens the live duration AFTER we started.
        sUsde.setCooldownDuration(1 days);
        (, uint256 unlockAt,) = lens.pendingUnstake(address(vaultUsde));
        assertEq(unlockAt, expected, "eta must use the START snapshot");
    }

    /// @dev Wave-1 lens parity (docs/LENS-MIGRATION-MAP.md): the lens must
    ///      report what the retired on-vault views reported — idle, cooling,
    ///      and post-unlock — against the raw cooldown fields as ground truth.
    ///      (Exact parity vs the originals was proven pre-removal.)
    function test_lens_pendingUnstakeAndStrandedAssets() public {
        _useMutableVault();
        // Nothing cooling.
        (uint256 a0, uint256 u0, bool c0) = lens.pendingUnstake(address(vaultUsde));
        assertEq(a0, 0, "idle: no amount");
        assertEq(u0, 0, "idle: no eta");
        assertFalse(c0, "idle: not claimable");

        _deposit(vaultUsde, ALICE, 100_000e18);
        assertEq(
            lens.strandedAssets(address(vaultUsde)),
            sUsde.previewRedeem(sUsde.balanceOf(address(vaultUsde))),
            "stranded == previewRedeem(balanceOf) while staked"
        );

        sUsde.setCooldownDuration(COOLDOWN);
        vm.prank(CREATOR);
        vaultUsde.startCooldown();
        uint256 startAt = block.timestamp;

        (uint256 a1, uint256 u1, bool c1) = lens.pendingUnstake(address(vaultUsde));
        assertEq(a1, vaultUsde.coolingAssets(), "amount == coolingAssets");
        assertEq(u1, startAt + COOLDOWN, "eta from start-time snapshot");
        assertFalse(c1, "not yet claimable");
        assertEq(
            lens.strandedAssets(address(vaultUsde)), 0, "stranded excludes the cooling batch"
        );

        // Governance shortens the live duration: the eta sticks to the snapshot.
        sUsde.setCooldownDuration(1 days);
        (, uint256 u2,) = lens.pendingUnstake(address(vaultUsde));
        assertEq(u2, startAt + COOLDOWN, "eta must use the START snapshot");

        vm.warp(u1);
        (,, bool c3) = lens.pendingUnstake(address(vaultUsde));
        assertTrue(c3, "claimable at unlock");
    }

    function test_strandedAssets_isStakedNotCoolingAndTrendsToZero() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        // = the still-staked sUSDe position (previewRedeem(balanceOf)),
        //   excluding any cooling slice; exposed regardless of the regime flag.
        uint256 staked0 = lens.strandedAssets(address(vaultUsde));
        assertGt(staked0, 0, "staked-not-cooling position should be exposed");

        sUsde.setCooldownDuration(COOLDOWN);
        assertEq(lens.strandedAssets(address(vaultUsde)), staked0, "regime flag alone must not move it");

        uint256 idle = vaultUsde.idleLedger();
        vm.prank(ALICE);
        vaultUsde.withdraw(idle, ALICE, ALICE); // auto-start cools the whole position
        assertEq(lens.strandedAssets(address(vaultUsde)), 0, "trends to 0 once cooling (A1)");
    }

    // =================================================================
    // Deposit capacity
    // =================================================================

    function test_maxDeposit_mirrorsTheVenueHeadroom() public {
        _deposit(vaultUsde, ALICE, 100_000e18);
        sUsde.setDepositCap(sUsde.bookAssets() + 1_000e18);
        assertEq(vaultUsde.maxDeposit(BOB), 1_000e18, "headroom not surfaced");

        vm.startPrank(BOB);
        cdt.approve(address(vaultUsde), 50_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector, BOB, 50_000e18, 1_000e18
            )
        );
        vaultUsde.deposit(50_000e18, BOB);
        vm.stopPrank();
    }

    function test_maxDeposit_degradesToZeroWhenTheVenueViewBricks() public {
        sUsde.setMaxDepositReverts(true);
        assertEq(vaultUsde.maxDeposit(ALICE), 0, "bricked capacity view must read 0");

        vm.startPrank(ALICE);
        cdt.approve(address(vaultUsde), 1_000e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector, ALICE, 1_000e18, 0
            )
        );
        vaultUsde.deposit(1_000e18, ALICE);
        vm.stopPrank();
    }

    function test_maxDeposit_isZeroWhenPausedOrDivested() public {
        _useMutableVault();
        vm.prank(CREATOR);
        vaultUsde.setDepositsPaused(true);
        assertEq(vaultUsde.maxDeposit(ALICE), 0);

        vm.startPrank(CREATOR);
        vaultUsde.setDepositsPaused(false);
        vaultUsde.divest();
        vm.stopPrank();
        assertEq(vaultUsde.maxDeposit(ALICE), 0);
    }
}
