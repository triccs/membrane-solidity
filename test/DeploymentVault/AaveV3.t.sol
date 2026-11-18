// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DVFixture} from "./DVFixture.sol";
import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVaultAaveV3} from "../../contracts/vaults/DeploymentVaultAaveV3.sol";
import {MockAToken, MockAaveV3Pool} from "./MockAaveV3.sol";

/// @notice Aave V3 variant battery: constructor/venueData wiring, aToken 1:1
///         valuation, the reserve-liquidity min() that distinguishes this
///         variant, supply/withdraw degradation (frozen reserve, supply cap,
///         paused pool), recall, probe + emergency divest.
contract DeploymentVaultAaveV3Test is DVFixture {
    MockAToken internal aToken;
    MockAaveV3Pool internal pool;
    DeploymentVaultAaveV3 internal implAave;
    DeploymentVaultAaveV3 internal vaultAave; // CDT-denominated for recall tests

    uint256 internal constant SEED = 10_000e18; // factory probe seed
    uint256 internal constant DEAD = 5_000e18; // half the seed stays forever

    function setUp() public override {
        super.setUp();
        implAave = new DeploymentVaultAaveV3();
        vm.prank(OWNER);
        factory.registerImplementation(bytes32("aave-v3"), address(implAave));

        aToken = new MockAToken(IERC20(address(cdt)));
        pool = new MockAaveV3Pool(aToken);
        aToken.setPool(address(pool));

        vm.startPrank(CREATOR);
        cdt.approve(address(factory), type(uint256).max);
        vaultAave = DeploymentVaultAaveV3(
            factory.createVault(
                bytes32("aave-v3"),
                address(cdt),
                "dvAAVE",
                "dvAAVE",
                abi.encode(address(pool), address(aToken)),
                SEED
            )
        );
        vm.stopPrank();
    }

    function _newPool() internal returns (MockAaveV3Pool p, MockAToken a) {
        a = new MockAToken(IERC20(address(cdt)));
        p = new MockAaveV3Pool(a);
        a.setPool(address(p));
    }

    // =================================================================
    // Initialization / venueData wiring
    // =================================================================

    function test_initialize_storesPoolAndAToken() public view {
        assertEq(address(vaultAave.pool()), address(pool), "pool not wired");
        assertEq(address(vaultAave.aToken()), address(aToken), "aToken not wired");
        assertEq(vaultAave.asset(), address(cdt), "asset not wired");
        assertEq(vaultAave.liquidationEngine(), LE);
        assertEq(vaultAave.owner(), address(0), "admitted vault retains owner");
        assertTrue(vaultAave.upgradesRenounced(), "admitted vault remains upgradeable");
    }

    function test_initialize_rejectsZeroPool() public {
        (, MockAToken a) = _newPool();
        vm.startPrank(CREATOR);
        vm.expectRevert(DeploymentVaultBase.ZeroAddress.selector);
        factory.createVault(
            bytes32("aave-v3"),
            address(cdt),
            "x",
            "x",
            abi.encode(address(0), address(a)),
            SEED
        );
        vm.stopPrank();
    }

    function test_initialize_rejectsZeroAToken() public {
        (MockAaveV3Pool p,) = _newPool();
        vm.startPrank(CREATOR);
        vm.expectRevert(DeploymentVaultBase.ZeroAddress.selector);
        factory.createVault(
            bytes32("aave-v3"),
            address(cdt),
            "x",
            "x",
            abi.encode(address(p), address(0)),
            SEED
        );
        vm.stopPrank();
    }

    // =================================================================
    // Supply path + valuation
    // =================================================================

    function test_deposit_suppliesToAaveAndValuesAtAtokenBalance() public {
        _deposit(vaultAave, ALICE, 100_000e18);

        uint256 position = aToken.balanceOf(address(vaultAave));
        assertGt(position, 0, "nothing supplied to Aave");
        // The aToken IS the reserve custodian: the supplied CDT sits there.
        assertEq(cdt.balanceOf(address(aToken)), position, "reserve custody mismatch");
        // totalAssets is EXACTLY idle + aToken position (CDT vault ⇒ no CDT slice).
        assertEq(vaultAave.cdtBufferLedger(), 0);
        assertEq(vaultAave.idleLedger() + position, vaultAave.totalAssets(), "ledger identity");
        assertApproxEqAbs(vaultAave.totalAssets(), 100_000e18 + DEAD, 2e18);
        // 5% default buffer stayed idle, the rest went to the venue.
        assertApproxEqAbs(vaultAave.idleLedger(), (100_000e18 + DEAD) / 20, 1e18);
        // No dangling allowance to the pool after the supply.
        assertEq(cdt.allowance(address(vaultAave), address(pool)), 0, "dangling approval");
    }

    function test_aTokenRebase_accruesToShareRate() public {
        _deposit(vaultAave, ALICE, 100_000e18);
        uint256 rate0 = vaultAave.convertToAssets(1e18);
        uint256 claim0 = vaultAave.convertToAssets(vaultAave.balanceOf(ALICE));

        // Aave interest: the reserve is funded and the aToken rebases 1:1.
        vm.prank(OWNER);
        cdt.mint(address(aToken), 10_000e18);
        aToken.accrueTo(address(vaultAave), 10_000e18);

        assertGt(vaultAave.convertToAssets(1e18), rate0, "rebase not reflected in rate");
        assertGt(vaultAave.convertToAssets(vaultAave.balanceOf(ALICE)), claim0);
        assertApproxEqAbs(vaultAave.totalAssets(), 110_000e18 + DEAD, 2e18);
    }

    function test_venueLiquid_capsAtReserveLiquidity() public {
        _deposit(vaultAave, ALICE, 100_000e18);
        uint256 fullLiquid = vaultAave.maxWithdraw(ALICE);
        assertApproxEqAbs(fullLiquid, 100_000e18, 2e18);

        // Borrowers draw the reserve down: the position is unchanged, but only
        // `underlying.balanceOf(aToken)` is actually withdrawable.
        uint256 keepInReserve = 20_000e18;
        aToken.borrowOut(address(0xdead), cdt.balanceOf(address(aToken)) - keepInReserve);

        uint256 degraded = vaultAave.maxWithdraw(ALICE);
        assertLe(
            degraded, keepInReserve + vaultAave.idleLedger() + 1, "reserve utilization ignored"
        );
        assertLt(degraded, fullLiquid, "liquidity did not degrade");
        // Valuation is NOT affected — only liquidity.
        assertApproxEqAbs(vaultAave.totalAssets(), 100_000e18 + DEAD, 2e18);
        assertLe(vaultAave.retrievableCdt(ALICE), degraded + 1);
    }

    function test_withdraw_pullsFromAaveAndBurnsShares() public {
        _deposit(vaultAave, ALICE, 100_000e18);
        uint256 preBal = cdt.balanceOf(ALICE);
        uint256 preShares = vaultAave.balanceOf(ALICE);
        uint256 prePosition = aToken.balanceOf(address(vaultAave));

        vm.prank(ALICE);
        uint256 burned = vaultAave.withdraw(40_000e18, ALICE, ALICE);

        assertEq(cdt.balanceOf(ALICE) - preBal, 40_000e18, "short delivery");
        assertEq(preShares - vaultAave.balanceOf(ALICE), burned, "share burn mismatch");
        assertGt(burned, 0);
        assertLt(aToken.balanceOf(address(vaultAave)), prePosition, "venue not tapped");
        assertLe(
            vaultAave.idleLedger(), cdt.balanceOf(address(vaultAave)), "ledger exceeds balance"
        );
        assertApproxEqAbs(vaultAave.totalAssets(), 60_000e18 + DEAD, 2e18);
    }

    function test_redeem_roundTripsAtTheSameRate() public {
        uint256 shares = _deposit(vaultAave, ALICE, 50_000e18);
        uint256 preview = vaultAave.previewRedeem(shares);
        uint256 preBal = cdt.balanceOf(ALICE);

        vm.prank(ALICE);
        uint256 got = vaultAave.redeem(shares, ALICE, ALICE);

        assertEq(got, preview, "preview/redeem divergence");
        assertEq(cdt.balanceOf(ALICE) - preBal, got);
        assertApproxEqAbs(got, 50_000e18, 1e18, "round-trip lost value");
        assertEq(vaultAave.balanceOf(ALICE), 0, "shares not fully burned");
    }

    // =================================================================
    // Degradation: the variant swallows venue failures by design
    // =================================================================

    function test_supplyReverts_degradesToIdleWithoutLosingFunds() public {
        pool.setSupplyReverts(true);
        uint256 preIdle = vaultAave.idleLedger();
        uint256 prePosition = aToken.balanceOf(address(vaultAave));

        _deposit(vaultAave, ALICE, 100_000e18);

        // Frozen reserve ⇒ nothing new deployed, everything stayed idle.
        assertEq(aToken.balanceOf(address(vaultAave)), prePosition, "supplied despite freeze");
        assertEq(vaultAave.idleLedger(), preIdle + 100_000e18, "ledger desynced from freeze");
        assertLe(vaultAave.idleLedger(), cdt.balanceOf(address(vaultAave)));
        // And no allowance is left dangling on the failed leg.
        assertEq(cdt.allowance(address(vaultAave), address(pool)), 0, "dangling approval");
        // The user's claim is intact.
        assertApproxEqAbs(
            vaultAave.convertToAssets(vaultAave.balanceOf(ALICE)), 100_000e18, 1e18
        );
    }

    function test_supplyCapRace_degradesToIdle() public {
        // The pool reports nothing (no capacity view on the Aave surface) but
        // enforces a cap mid-tx: the deposit must still succeed, funds idle.
        pool.setSupplyCap(aToken.totalSupply() + 1_000e18);
        uint256 preIdle = vaultAave.idleLedger();

        _deposit(vaultAave, ALICE, 50_000e18);

        assertEq(vaultAave.idleLedger(), preIdle + 50_000e18, "cap race lost funds");
        assertApproxEqAbs(vaultAave.totalAssets(), 50_000e18 + DEAD, 2e18);
        assertLe(vaultAave.idleLedger(), cdt.balanceOf(address(vaultAave)));
    }

    function test_pausedPool_withdrawDegradesToIdleOnRecall() public {
        _deposit(vaultAave, ALICE, 100_000e18);
        uint256 idle = vaultAave.idleLedger();
        pool.setWithdrawReverts(true);

        uint256 preLE = cdt.balanceOf(LE);
        vm.prank(LE);
        uint256 sent = vaultAave.repayUserDebt(ALICE, 100_000e18);

        // The venue leg silently returns nothing; the buffer is still served.
        assertEq(cdt.balanceOf(LE) - preLE, sent, "LE delta mismatch");
        assertApproxEqAbs(sent, idle, 1, "recall should degrade to buffer-only");
        assertGt(sent, 0);
    }

    // =================================================================
    // Recall (LE) + access control
    // =================================================================

    function test_recall_worksThroughAaveVariant() public {
        _deposit(vaultAave, ALICE, 100_000e18);
        uint256 preLE = cdt.balanceOf(LE);
        uint256 preShares = vaultAave.balanceOf(ALICE);

        vm.prank(LE);
        uint256 sent = vaultAave.repayUserDebt(ALICE, 60_000e18);

        assertEq(cdt.balanceOf(LE) - preLE, sent, "LE delta mismatch");
        assertGt(sent, 59_000e18);
        assertLt(vaultAave.balanceOf(ALICE), preShares, "shares not burned for the recall");
    }

    function test_repayUserDebt_revertsForNonLiquidationEngine() public {
        _deposit(vaultAave, ALICE, 100_000e18);
        vm.prank(ALICE);
        vm.expectRevert(DeploymentVaultBase.NotLiquidationEngine.selector);
        vaultAave.repayUserDebt(ALICE, 1e18);
    }

    function test_extVenueViews_matchTheAtokenReads() public {
        _deposit(vaultAave, ALICE, 100_000e18);
        uint256 position = aToken.balanceOf(address(vaultAave));
        assertEq(vaultAave.extVenueTotal(), position, "_venueTotal != aToken balance");
        // Reserve is fully liquid here, so liquid == position.
        assertEq(vaultAave.extVenueLiquid(), position, "_venueLiquid != min(position, reserve)");

        aToken.borrowOut(address(0xdead), cdt.balanceOf(address(aToken)) - 1_000e18);
        assertEq(vaultAave.extVenueTotal(), position, "total must ignore utilization");
        assertEq(vaultAave.extVenueLiquid(), 1_000e18, "liquid must track the reserve");
    }

    // =================================================================
    // Divest / probe
    // =================================================================

    function test_divest_pullsThePositionBackToIdle() public {
        DeploymentVaultAaveV3 adminVault = DeploymentVaultAaveV3(
            _createMutableVaultInstance(
                address(implAave),
                address(cdt),
                "mutable-dvAAVE",
                abi.encode(address(pool), address(aToken))
            )
        );
        assertFalse(factory.isFactoryVault(address(adminVault)), "mutable fixture admitted");
        _deposit(adminVault, ALICE, 100_000e18);
        uint256 ta = adminVault.totalAssets();

        vm.prank(CREATOR);
        adminVault.divest();

        assertTrue(adminVault.divested());
        assertEq(aToken.balanceOf(address(adminVault)), 0, "position not unwound");
        assertApproxEqAbs(adminVault.idleLedger(), ta, 1, "recovered value lost");
        assertApproxEqAbs(adminVault.totalAssets(), ta, 1);
    }

    function test_divest_revertsForNonOwner() public {
        vm.prank(ALICE);
        vm.expectRevert();
        vaultAave.divest();
    }

    function test_reserveDrained_probeFlagsThenEmergencyDivest() public {
        _deposit(vaultAave, ALICE, 100_000e18);
        // Full utilization: position > 0 but the reserve holds nothing.
        aToken.borrowOut(address(0xdead), cdt.balanceOf(address(aToken)));
        assertEq(vaultAave.extVenueLiquid(), 0, "drained reserve still reads liquid");

        vaultAave.pokeVenueProbe();
        assertEq(vaultAave.probeFailedSince(), block.timestamp, "probe clock not started");

        // Too early ⇒ still refused.
        vm.expectRevert(DeploymentVaultBase.DivestTriggerNotMet.selector);
        vaultAave.emergencyDivest();

        vm.warp(block.timestamp + 24 hours + 1);
        vaultAave.emergencyDivest();
        assertTrue(vaultAave.divested(), "emergency divest did not latch");
    }

    function test_pokeVenueProbe_clearsOnceReserveRecovers() public {
        _deposit(vaultAave, ALICE, 100_000e18);
        uint256 drained = cdt.balanceOf(address(aToken));
        aToken.borrowOut(address(this), drained);
        vaultAave.pokeVenueProbe();
        assertGt(vaultAave.probeFailedSince(), 0);

        // Borrowers repay: the reserve refills, the clock clears.
        cdt.transfer(address(aToken), drained);
        vaultAave.pokeVenueProbe();
        assertEq(vaultAave.probeFailedSince(), 0, "probe clock not cleared");
    }
}
