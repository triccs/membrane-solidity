// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {Stream4LEFixture} from "../Stream4/Stream4LEFixture.t.sol";
import {DeploymentVaultBase} from "../../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVault4626} from "../../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../../contracts/vaults/DeploymentVaultFactory.sol";
import {MockExternalVenue} from "./MockExternalVenue.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

/// @notice End-to-end: the REAL LiquidationEngine Step 1.5 recall against
///         the REAL DeploymentVault (CDT variant over the mock external
///         venue) — happy recall, buffer-only partial, banned-after-brick,
///         zero-retrievable skip-without-ban.
contract DeploymentVaultLEIntegrationTest is Stream4LEFixture {
    DeploymentVaultFactory internal factory;
    DeploymentVault4626 internal vault;
    MockExternalVenue internal extVenue;
    MembraneToken internal usdc;

    address internal constant CREATOR = address(0xC0DE);

    function setUp() public override {
        super.setUp();
        usdc = new MembraneToken("USDC", "USDC", OWNER);
        // Factory wired to the REAL engine as the LE auth.
        factory = new DeploymentVaultFactory(
            OWNER,
            GOV,
            address(cdt),
            address(usdc),
            address(0xBEEF), // transmuter unused for CDT vaults
            address(engine),
            address(0xCDD),
            address(0x50aa)
        );
        DeploymentVault4626 impl = new DeploymentVault4626();
        vm.prank(OWNER);
        factory.registerImplementation(bytes32("erc4626"), address(impl));

        extVenue = new MockExternalVenue(IERC20(address(cdt)));
        _mintCdt(CREATOR, 1_000_000e18);
        _mintCdt(POS_OWNER, 1_000_000e18);
        vm.startPrank(CREATOR);
        cdt.approve(address(factory), type(uint256).max);
        vault = DeploymentVault4626(
            factory.createVault(
                bytes32("erc4626"),
                address(cdt),
                "dvCDT",
                "dvCDT",
                abi.encode(address(extVenue)),
                10_000e18
            )
        );
        vm.stopPrank();
    }

    function _depositAsPosOwner(uint256 amount) internal {
        vm.startPrank(POS_OWNER);
        cdt.approve(address(vault), amount);
        vault.deposit(amount, POS_OWNER);
        vm.stopPrank();
    }

    function test_e2e_happyRecall_reducesDebtViaApplyVenueRecall() public {
        _depositAsPosOwner(1_000e18);
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(vault), 1_000e18);
        _stageSolventCollateral();

        // N12: LiquidationEngine.liquidate is Cdp-only; prank as the wired
        // positionView and forward the original caller as the keeper.
        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 1, "recall did not fire");
        (uint256 pid, address v, uint256 amt) = view_.recallHistory(0);
        assertEq(pid, 1);
        assertEq(v, address(vault));
        // OQ-18 (owner 2026-10-05): capped at the recall ASK (debt − 52.5 on
        // this staging, see SOLVENT_STAGE_ASK_DISCOUNT), not at the debt.
        assertEq(amt, 500e18 - SOLVENT_STAGE_ASK_DISCOUNT, "capped at the ask");
        // CDT forwarded to the CDP-view by the engine (balance-delta path).
        assertEq(cdt.balanceOf(address(view_)), amt);
        assertEq(view_.failHistoryLength(), 0, "no venue failure");
        // POS_OWNER's claim shrank by the recall.
        assertApproxEqRel(
            vault.convertToAssets(vault.balanceOf(POS_OWNER)), 1_000e18 - amt, 1e15
        );
    }

    function test_e2e_bufferOnlyPartial_whenVenueBricks() public {
        _depositAsPosOwner(100_000e18);
        uint256 idle = vault.idleLedger(); // ~5% buffer
        extVenue.setPaused(true);
        view_.setDebt(50_000e18, 1e18, 0);
        view_.pushVenue(1, address(vault), 100_000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        // Vault promised only its liquid buffer and delivered it: partial
        // recall, NO ban (honest venues under-deliver honestly).
        assertEq(view_.recallHistoryLength(), 1);
        (,, uint256 amt) = view_.recallHistory(0);
        assertApproxEqAbs(amt, idle, 2);
        assertEq(view_.failHistoryLength(), 0, "honest partial must not ban");
    }

    function test_e2e_zeroRetrievable_skipsWithoutBan() public {
        // Vault exists but POS_OWNER never deposited: retrievableCdt == 0
        // → LE skips the venue with no ban.
        view_.setDebt(500e18, 1e18, 0);
        view_.pushVenue(1, address(vault), 1_000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.recallHistoryLength(), 0);
        assertEq(view_.failHistoryLength(), 0, "zero-retrievable must not ban");
    }

    function test_e2e_gasGriefingVenue_neverBansTheVault() public {
        // The external venue gas-griefs its views; the vault's EXT_VIEW_GAS
        // caps absorb it and report buffer-only liquidity — the LE gets a
        // clean answer either way.
        _depositAsPosOwner(100_000e18);
        extVenue.setGasGriefViews(true);
        view_.setDebt(50_000e18, 1e18, 0);
        view_.pushVenue(1, address(vault), 100_000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        assertEq(view_.failHistoryLength(), 0, "gas-griefing venue got the VAULT banned");
        assertEq(view_.recallHistoryLength(), 1, "buffer-only recall should still fire");
    }

    function test_e2e_lossThenShortfall_fallsThroughToCollateral() public {
        _depositAsPosOwner(10_000e18);
        // Venue loses 80% of deployed funds: claim collapses with it.
        uint256 deployed = extVenue.bookAssets();
        extVenue.rug(address(0xdead), (deployed * 8) / 10);
        view_.setDebt(10_000e18, 1e18, 0);
        view_.pushVenue(1, address(vault), 10_000e18);
        _stageSolventCollateral();

        vm.prank(address(view_));
        engine.liquidate(1, POS_OWNER, LIQUIDATOR);

        // Recall delivered what survived; the cascade continues to
        // collateral for the rest (engine completes without revert).
        assertEq(view_.recallHistoryLength(), 1);
        (,, uint256 amt) = view_.recallHistory(0);
        assertLt(amt, 10_000e18);
        assertGt(amt, 0);
        assertEq(view_.failHistoryLength(), 0);
    }
}
