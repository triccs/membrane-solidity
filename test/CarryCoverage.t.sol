// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DVFixture} from "./DeploymentVault/DVFixture.sol";
import {MockExternalVenue} from "./DeploymentVault/MockExternalVenue.sol";
import {DeploymentVaultBase} from "../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVault4626} from "../contracts/vaults/DeploymentVault4626.sol";
import {IDeploymentVault} from "../contracts/interfaces/IDeploymentVault.sol";

/// @notice Carry-spine coverage surface (CS-1, docs/CARRY-SPINE-DESIGN.md §2):
///         the per-user cost-basis principal ledger on DeploymentVaultBase,
///         `coverageOf = min(claim, principal)`, the recall-consumes-principal
///         vs intent-is-yield-only distinction, the factory canonical-target
///         allowlist, and the read-only-reentrancy charge-side fallback.
/// @dev    Built on the CDT-vault leg of DVFixture (deposit asset == CDT, so
///         principal and claim are both CDT-value 1:1 — the peg-book the
///         Cdp-side consumer assumes).
contract CarryCoverageTest is DVFixture {
    // -----------------------------------------------------------------
    // Principal ledger: deposit adds, withdraw/redeem subtracts (floored)
    // -----------------------------------------------------------------

    function test_principal_depositAddsWithdrawSubtracts() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        assertEq(vaultCdt.depositPrincipal(ALICE), 100_000e18, "deposit adds asset amount");

        // Partial withdraw subtracts exactly the assets pulled.
        vm.prank(ALICE);
        vaultCdt.withdraw(30_000e18, ALICE, ALICE);
        assertEq(vaultCdt.depositPrincipal(ALICE), 70_000e18, "partial withdraw subtracts");

        // Redeem the rest (converted to assets) subtracts too. (Read the
        // balance BEFORE pranking — the inner balanceOf external call would
        // consume the prank and redeem would run as the test contract.)
        uint256 aliceShares = vaultCdt.balanceOf(ALICE);
        vm.prank(ALICE);
        vaultCdt.redeem(aliceShares, ALICE, ALICE);
        // Rounding-down on previewRedeem can strand a dust of principal.
        assertLt(vaultCdt.depositPrincipal(ALICE), 1e6, "full exit zeroes principal (mod dust)");
    }

    function test_principal_multipleUsersIndependent() public {
        _deposit(vaultCdt, ALICE, 40_000e18);
        _deposit(vaultCdt, BOB, 60_000e18);
        assertEq(vaultCdt.depositPrincipal(ALICE), 40_000e18);
        assertEq(vaultCdt.depositPrincipal(BOB), 60_000e18);

        vm.prank(ALICE);
        vaultCdt.withdraw(10_000e18, ALICE, ALICE);
        assertEq(vaultCdt.depositPrincipal(ALICE), 30_000e18, "ALICE ledger moves");
        assertEq(vaultCdt.depositPrincipal(BOB), 60_000e18, "BOB ledger untouched");
    }

    function test_principal_yieldDoesNotIncrease() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        uint256 rate0 = vaultCdt.convertToAssets(1e18);

        // Venue yield: fund + book it. Raises the rate (claim), not principal.
        vm.prank(OWNER);
        cdt.mint(address(venueCdt), 20_000e18);
        venueCdt.accrueYield(20_000e18);

        assertGt(vaultCdt.convertToAssets(1e18), rate0, "yield raised the rate");
        assertEq(vaultCdt.depositPrincipal(ALICE), 100_000e18, "principal excludes yield");
        assertGt(
            vaultCdt.convertToAssets(vaultCdt.balanceOf(ALICE)),
            100_000e18,
            "claim rose above principal"
        );
    }

    // -----------------------------------------------------------------
    // coverageOf == min(claim, principal)
    // -----------------------------------------------------------------

    function test_coverage_capsAtPrincipalWhenVenueGrows() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        // Baseline: claim ~ principal, coverage ~ principal.
        assertApproxEqAbs(vaultCdt.coverageOf(ALICE), 100_000e18, 2e18);

        // Grow venue value (donation-style yield). Claim rises; coverage is
        // pinned to principal — marked-up yield can never mint coverage.
        vm.prank(OWNER);
        cdt.mint(address(venueCdt), 50_000e18);
        venueCdt.accrueYield(50_000e18);

        assertGt(
            vaultCdt.convertToAssets(vaultCdt.balanceOf(ALICE)),
            100_000e18,
            "claim grew past principal"
        );
        assertEq(
            vaultCdt.coverageOf(ALICE),
            vaultCdt.depositPrincipal(ALICE),
            "coverage capped at principal"
        );
    }

    function test_coverage_followsClaimDownOnVenueLoss() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        uint256 principal = vaultCdt.depositPrincipal(ALICE);

        // Venue loss drops the rate → claim below principal → coverage tracks
        // the (now smaller) claim, never the stale principal.
        venueCdt.rug(BOB, 30_000e18);

        uint256 claim = vaultCdt.convertToAssets(vaultCdt.balanceOf(ALICE));
        assertLt(claim, principal, "loss pushed claim below principal");
        assertEq(vaultCdt.coverageOf(ALICE), claim, "coverage follows claim down");
        assertLt(vaultCdt.coverageOf(ALICE), principal, "coverage below principal on loss");
    }

    // -----------------------------------------------------------------
    // LE recall (repayUserDebt) consumes principal by the value sent
    // -----------------------------------------------------------------

    function test_recall_reducesPrincipalBySent() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        vm.prank(LE);
        uint256 sent = vaultCdt.repayUserDebt(ALICE, 60_000e18);
        assertGt(sent, 0, "recall delivered nothing");
        assertEq(
            vaultCdt.depositPrincipal(ALICE),
            100_000e18 - sent,
            "principal reduced by CDT-value sent"
        );
    }

    function test_recall_floorsPrincipalAtZero() public {
        _deposit(vaultCdt, ALICE, 100_000e18);
        // Yield lifts the claim above principal, so a full recall delivers
        // MORE than principal — the ledger must floor at zero, never wrap.
        vm.prank(OWNER);
        cdt.mint(address(venueCdt), 40_000e18);
        venueCdt.accrueYield(40_000e18);

        vm.prank(LE);
        uint256 sent = vaultCdt.repayUserDebt(ALICE, type(uint128).max);
        assertGt(sent, 100_000e18, "full recall exceeded principal (needed for floor test)");
        assertEq(vaultCdt.depositPrincipal(ALICE), 0, "principal floored at zero");
    }

    // -----------------------------------------------------------------
    // Intent fulfillment is yield-only: it NEVER reduces principal
    // -----------------------------------------------------------------

    function test_intentFulfillment_doesNotReducePrincipal() public {
        _deposit(vaultCdt, ALICE, 100_000e18);

        // Distribute intent (checkpoints at the current rate on set).
        vm.prank(ALICE);
        vaultCdt.setIntent(
            IDeploymentVault.IntentMode.Distribute, BOB, 0, bytes32(0), 0, 0
        );

        // Yield accrues AFTER the checkpoint, so it is keeper-extractable.
        vm.prank(OWNER);
        cdt.mint(address(venueCdt), 10_000e18);
        venueCdt.accrueYield(10_000e18);

        uint256 bobBefore = cdt.balanceOf(BOB);
        vm.prank(KEEPER);
        address[] memory users = new address[](1);
        users[0] = ALICE;
        vaultCdt.fulfillIntents(users);

        assertGt(cdt.balanceOf(BOB), bobBefore, "yield was distributed (intent ran)");
        assertEq(
            vaultCdt.depositPrincipal(ALICE),
            100_000e18,
            "yield-only payout must not touch principal"
        );
        // Coverage still fully backed: claim never dipped below principal.
        assertApproxEqAbs(vaultCdt.coverageOf(ALICE), 100_000e18, 2e18);
    }

    // -----------------------------------------------------------------
    // Read-only reentrancy: coverageOf returns 0 (the CHARGE side)
    // -----------------------------------------------------------------

    function test_coverage_returnsZeroWhileEntered() public {
        _deposit(vaultCdt, ALICE, 10_000e18);
        // The venue re-enters coverageOf during a withdraw; the probe must
        // see 0 (charge side, no free-rating), never a mid-flight value —
        // mirrors retrievableCdt's read-only-reentrancy fallback.
        venueCdt.setReenter(
            MockExternalVenue.ReenterOn.Withdraw,
            address(vaultCdt),
            abi.encodeWithSelector(vaultCdt.coverageOf.selector, ALICE)
        );
        vm.prank(ALICE);
        vaultCdt.withdraw(9_000e18, ALICE, ALICE);
        assertFalse(venueCdt.lastReentryReverted(), "view reentry should not revert");
        assertEq(abi.decode(venueCdt.lastReentryReturn(), (uint256)), 0, "coverage 0 while entered");
    }

    // -----------------------------------------------------------------
    // Factory canonical-target allowlist
    // -----------------------------------------------------------------

    function test_factory_registerCanonicalizesPreExistingAndNew() public {
        // vaultCdt was created in setUp (pair = erc4626 × venueCdt) BEFORE any
        // registration → not canonical yet.
        assertFalse(factory.canonicalVenue(address(vaultCdt)), "not canonical pre-registration");

        // Register that pair: retroactive to the pre-existing instance.
        bytes memory vdCdt = abi.encode(address(venueCdt));
        vm.prank(OWNER);
        factory.registerCanonicalVenueTarget(bytes32("erc4626"), vdCdt);
        assertTrue(factory.canonicalVenue(address(vaultCdt)), "retroactive canonicalization");

        // A brand-new instance of a freshly-registered target is canonical
        // from creation.
        MockExternalVenue venue2 = new MockExternalVenue(IERC20(address(cdt)));
        vm.prank(OWNER);
        factory.registerCanonicalVenueTarget(bytes32("erc4626"), abi.encode(address(venue2)));
        address v2 = _createVault(address(cdt), address(venue2), "dv2");
        assertTrue(factory.canonicalVenue(v2), "new instance canonical from creation");
    }

    function test_factory_unregisterFlipsFalse() public {
        bytes memory vdCdt = abi.encode(address(venueCdt));
        vm.startPrank(OWNER);
        factory.registerCanonicalVenueTarget(bytes32("erc4626"), vdCdt);
        assertTrue(factory.canonicalVenue(address(vaultCdt)));
        factory.unregisterCanonicalVenueTarget(bytes32("erc4626"), vdCdt);
        vm.stopPrank();
        assertFalse(factory.canonicalVenue(address(vaultCdt)), "unregister flips to false");
    }

    function test_factory_foreignAddressNeverCanonical() public {
        address foreign = address(0xDEAD);
        assertFalse(factory.isFactoryVault(foreign), "foreign not a factory vault");
        assertFalse(factory.canonicalVenue(foreign), "foreign never canonical");
        // Even if its (zero) target key were somehow registered, the
        // isFactoryVault guard keeps it out.
        vm.prank(OWNER);
        factory.registerCanonicalVenueTarget(bytes32("erc4626"), abi.encode(address(venueCdt)));
        assertFalse(factory.canonicalVenue(foreign), "still false after unrelated registration");
    }

    function test_factory_curationIsOwnerOnly() public {
        bytes memory vdCdt = abi.encode(address(venueCdt));
        vm.prank(ALICE);
        vm.expectRevert();
        factory.registerCanonicalVenueTarget(bytes32("erc4626"), vdCdt);

        vm.prank(ALICE);
        vm.expectRevert();
        factory.unregisterCanonicalVenueTarget(bytes32("erc4626"), vdCdt);
    }
}
