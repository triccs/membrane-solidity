// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DVFixture} from "./DVFixture.sol";
import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVaultYearnV2} from "../../contracts/vaults/DeploymentVaultYearnV2.sol";
import {MockYearnV2} from "./MockYearnV2.sol";

/// @notice Yearn V2 variant battery: pps valuation, idle-only liquidity,
///         share-conversion rounding, deposit-limit degradation, recall.
contract DeploymentVaultYearnV2Test is DVFixture {
    MockYearnV2 internal yv;
    DeploymentVaultYearnV2 internal vaultYv; // CDT-denominated for recall tests

    function setUp() public override {
        super.setUp();
        DeploymentVaultYearnV2 impl = new DeploymentVaultYearnV2();
        vm.prank(OWNER);
        factory.registerImplementation(bytes32("yearn-v2"), address(impl));

        yv = new MockYearnV2(IERC20(address(cdt)));
        vm.startPrank(CREATOR);
        cdt.approve(address(factory), type(uint256).max);
        vaultYv = DeploymentVaultYearnV2(
            factory.createVault(
                bytes32("yearn-v2"), address(cdt), "dvYV", "dvYV", abi.encode(address(yv)), 10_000e18
            )
        );
        vm.stopPrank();
    }

    function test_initialize_isOwnerlessFrozenAndFactoryAdmitted() public view {
        assertEq(vaultYv.owner(), address(0), "admitted vault retains owner");
        assertTrue(vaultYv.upgradesRenounced(), "admitted vault remains upgradeable");
        assertTrue(factory.isFactoryVault(address(vaultYv)), "vault lacks factory provenance");
    }

    function test_initialize_rejectsWantMismatch() public {
        MockYearnV2 wrong = new MockYearnV2(IERC20(address(usdc)));
        vm.startPrank(CREATOR);
        vm.expectRevert(); // VenueAssetMismatch bubbles from proxy init
        factory.createVault(
            bytes32("yearn-v2"), address(cdt), "x", "x", abi.encode(address(wrong)), 10_000e18
        );
        vm.stopPrank();
    }

    function test_deposit_routesToYVault_valuedByPps() public {
        _deposit(vaultYv, ALICE, 100_000e18);
        assertGt(yv.balanceOf(address(vaultYv)), 0, "nothing deployed");
        // Total assets ≈ deposit (pps = 1.0).
        assertApproxEqAbs(vaultYv.totalAssets(), 105_000e18, 2e18); // + 5k factory dead-seed remainder
    }

    function test_ppsGrowth_accruesToRate() public {
        _deposit(vaultYv, ALICE, 100_000e18);
        uint256 rate0 = vaultYv.convertToAssets(1e18);
        // Harvest: fund the yVault + book the gain → pps rises.
        vm.prank(OWNER);
        cdt.mint(address(yv), 10_000e18);
        yv.harvest(10_000e18);
        assertGt(vaultYv.convertToAssets(1e18), rate0, "pps growth not reflected");
    }

    function test_venueLiquid_capsAtYVaultIdleFunds() public {
        _deposit(vaultYv, ALICE, 100_000e18);
        uint256 fullLiquid = vaultYv.maxWithdraw(ALICE);
        assertApproxEqAbs(fullLiquid, 100_000e18, 2e18);
        // The yVault pushes most funds into a strategy: idle shrinks, our
        // conservative liquidity must shrink with it (position unchanged).
        uint256 idleTarget = 20_000e18;
        uint256 yvIdle = cdt.balanceOf(address(yv));
        yv.pushToStrategy(address(0xdead), yvIdle - idleTarget);
        uint256 degraded = vaultYv.maxWithdraw(ALICE);
        assertLe(degraded, idleTarget + vaultYv.idleLedger() + 1, "liquidity ignored strategy lockup");
        // Valuation (totalAssets) is NOT affected — only liquidity.
        assertApproxEqAbs(vaultYv.totalAssets(), 105_000e18, 2e18);
        // retrievableCdt degrades identically.
        assertLe(vaultYv.retrievableCdt(ALICE), degraded + 1);
    }

    function test_withdraw_shareConversionRoundsAgainstVault() public {
        _deposit(vaultYv, ALICE, 100_000e18);
        // Raise pps to a non-integer ratio so rounding matters.
        vm.prank(OWNER);
        cdt.mint(address(yv), 7_777e18);
        yv.harvest(7_777e18);
        uint256 before = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        vaultYv.withdraw(30_000e18, ALICE, ALICE);
        // Full requested amount delivered (round-UP share conversion never
        // under-withdraws; overshoot is credited back to idle).
        assertEq(cdt.balanceOf(ALICE) - before, 30_000e18);
        assertLe(
            vaultYv.idleLedger() + vaultYv.cdtBufferLedger(),
            cdt.balanceOf(address(vaultYv)),
            "ledger drift from share conversion"
        );
    }

    function test_recall_worksThroughYearnVariant() public {
        _deposit(vaultYv, ALICE, 100_000e18);
        uint256 preLE = cdt.balanceOf(LE);
        vm.prank(LE);
        uint256 sent = vaultYv.repayUserDebt(ALICE, 60_000e18);
        assertEq(cdt.balanceOf(LE) - preLE, sent);
        assertGt(sent, 59_000e18);
    }

    function test_recall_degradesToBufferWhenYVaultFullyDeployed() public {
        _deposit(vaultYv, ALICE, 100_000e18);
        uint256 vaultIdle = vaultYv.idleLedger();
        // Everything in the yVault goes to strategies: zero idle.
        yv.pushToStrategy(address(0xdead), cdt.balanceOf(address(yv)));
        uint256 r = vaultYv.retrievableCdt(ALICE);
        assertApproxEqAbs(r, vaultIdle, 1, "retrievable should be buffer-only");
        vm.prank(LE);
        uint256 sent = vaultYv.repayUserDebt(ALICE, 100_000e18);
        assertApproxEqAbs(sent, vaultIdle, 1);
    }

    function test_depositLimit_respectedUpfront() public {
        // Honest cap: the vault's own maxDeposit reflects the yVault's
        // remaining headroom and over-deposits revert cleanly.
        yv.setDepositLimit(yv.totalAssets_() + 1_000e18);
        assertApproxEqAbs(vaultYv.maxDeposit(ALICE), 1_000e18, 1);
        vm.startPrank(ALICE);
        cdt.approve(address(vaultYv), 50_000e18);
        vm.expectRevert(); // ERC4626ExceededMaxDeposit
        vaultYv.deposit(50_000e18, ALICE);
        vm.stopPrank();
    }

    function test_depositLimitRace_degradesToIdle() public {
        // The mid-tx race: the yVault reports unlimited headroom but its
        // deposit still enforces the cap. Deploy-excess is refused; the
        // user deposit MUST still succeed with funds left idle.
        yv.setDepositLimit(yv.totalAssets_() + 1_000e18);
        yv.setLieAvailableLimit(true);
        _deposit(vaultYv, ALICE, 50_000e18);
        // Nothing lost: ledger covers the un-deployed remainder
        // (5k factory dead-seed remainder + ALICE's 50k).
        assertApproxEqAbs(vaultYv.totalAssets(), 55_000e18, 2e18);
        assertLe(
            vaultYv.idleLedger() + vaultYv.cdtBufferLedger(),
            cdt.balanceOf(address(vaultYv))
        );
        assertApproxEqAbs(
            vaultYv.convertToAssets(vaultYv.balanceOf(ALICE)), 50_000e18, 1e18
        );
    }
}
