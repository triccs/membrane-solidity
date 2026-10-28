// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DVFixture} from "./DeploymentVault/DVFixture.sol";
import {MockExternalVenue} from "./DeploymentVault/MockExternalVenue.sol";
import {DeploymentVaultBase} from "../contracts/vaults/DeploymentVaultBase.sol";
import {DeploymentVault4626} from "../contracts/vaults/DeploymentVault4626.sol";
import {DeploymentVaultFactory} from "../contracts/vaults/DeploymentVaultFactory.sol";
import {IDeploymentVault} from "../contracts/interfaces/IDeploymentVault.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

/// @notice Carry-spine coverage surface (CS-1, docs/CARRY-SPINE-DESIGN.md §2):
///         the per-user cost-basis principal ledger on DeploymentVaultBase,
///         `coverageOf = min(claim, principal)`, the recall-consumes-principal
///         vs intent-is-yield-only distinction, the factory canonical-target
///         allowlist, and the read-only-reentrancy charge-side fallback.
/// @dev    Built on the CDT-vault leg of DVFixture (deposit asset == CDT, so
///         principal and claim are both CDT-value 1:1 — the peg-book the
///         Cdp-side consumer assumes).
/// @dev Stand-in for the `CuratorRegistry` surface `canonicalVenue` consults
///      under CS-3 containment (`isListed` + `redemptionExposed`). These are
///      FACTORY-predicate tests: the stub isolates the factory's own
///      conjunction logic. The end-to-end predicate over a real registry +
///      real `CuratorVault` is `test/CS3Containment.t.sol`.
contract CCContainmentRegistry {
    mapping(address => bool) public isListed;
    mapping(address => bool) public redemptionExposed;

    function setListed(address v, bool ok) external { isListed[v] = ok; }
    function setExposed(address v, bool ok) external { redemptionExposed[v] = ok; }
}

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
    // R3 recall principal skew: USDC/transmuter path with a NONZERO usage
    // fee. The share burn is at PRE-FEE value (`valueSpent`); principal must
    // be reduced by that SAME pre-fee value, not the smaller post-fee CDT
    // `sent`. Reducing by `sent` leaves principal inflated by the fee, and
    // `coverageOf`'s min(claim, principal) passes the inflation through in
    // the solvent case (claim >= principal) — free coverage, violating CS-1's
    // charge-side principle.
    // -----------------------------------------------------------------

    /// @dev Seed the Transmuter with paired (USDC) LP so the USDC->CDT
    ///      conversion has floor room. Mirrors Recall.t.sol's helper (which
    ///      lives on that fixture, not the shared DVFixture).
    function _seedTransmuterPairedLocal(uint256 amount) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        j[0] = true;
        v[0] = amount;
        vm.startPrank(BOB);
        usdc.approve(address(transmuter), amount);
        transmuter.enterVault(BOB, 0, amount, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    /// @dev Instance regression (R3): recall through the USDC/transmuter path
    ///      at the fixture's 1% usage fee. depositPrincipal must drop by the
    ///      PRE-FEE deposit-token value that left the vault on ALICE's behalf
    ///      (measured as the USDC that left vault+venue), which STRICTLY
    ///      exceeds the post-fee CDT `sent`. Pre-fix (reduce by `sent`) this
    ///      fails: principal is left inflated by the fee.
    function test_recall_usdcVault_reducesPrincipalByPreFeeValue() public {
        _seedTransmuterCdt(2_000_000e18); // CDT swap inventory (out-side)
        _seedTransmuterPairedLocal(2_000_000e18); // paired LP floor room
        _deposit(vaultUsdc, ALICE, 100_000e18);
        uint256 principalBefore = vaultUsdc.depositPrincipal(ALICE);
        assertEq(principalBefore, 100_000e18, "principal booked at deposit");

        // Pre-fee value spent == deposit-token that leaves vault+venue for the
        // Transmuter (fromBuffer == 0 for a fresh vault, so valueSpent == the
        // USDC gathered/converted).
        uint256 usdcBefore =
            usdc.balanceOf(address(vaultUsdc)) + usdc.balanceOf(address(venueUsdc));

        uint256 r = vaultUsdc.retrievableCdt(ALICE);
        assertGt(r, 0, "nothing retrievable - bad seed");
        vm.prank(LE);
        uint256 sent = vaultUsdc.repayUserDebt(ALICE, r);
        assertGt(sent, 0, "recall delivered nothing");

        uint256 usdcAfter =
            usdc.balanceOf(address(vaultUsdc)) + usdc.balanceOf(address(venueUsdc));
        uint256 valueSpent = usdcBefore - usdcAfter; // pre-fee deposit-token consumed

        // Buying CDT is fee-free (owner ruling 2026-10-28, Q26-FEE-ASYM), so the
        // CDT delivered equals the value spent. The fee-basis distinction this
        // test was built for re-arms only if a buy fee returns.
        assertEq(valueSpent, sent, "fee-free buy: value spent == CDT sent");

        uint256 principalReduction = principalBefore - vaultUsdc.depositPrincipal(ALICE);
        // THE FIX: principal drops by the pre-fee value spent (the share-burn
        // basis), NOT the post-fee CDT `sent`.
        assertEq(principalReduction, valueSpent, "principal reduced by PRE-FEE value");
        assertEq(principalReduction, sent, "fee-free buy: reduction == CDT sent");
    }

    /// @dev Class detector (R3): over fuzzed usage-fee levels and recall sizes,
    ///      the principal reduction must be AT LEAST the pre-fee value that
    ///      actually left the vault on the user's behalf (floored by the
    ///      pre-recall principal). This catches the CLASS — a ledger reduced by
    ///      VALUE-RECEIVED (post-fee) instead of VALUE-SPENT (pre-fee) errs on
    ///      the coverage-free side and fails here for any nonzero fee.
    ///      DORMANT while the public buy is fee-free (Q26-FEE-ASYM, 2026-10-28):
    ///      `feeWad` no longer reaches the USDC→CDT conversion, so value spent
    ///      equals value received and the bound holds trivially. Kept so the
    ///      class is caught again if a buy fee is reintroduced.
    function testFuzz_recall_principalReductionCoversValueSpent(
        uint256 feeWad,
        uint256 depositAmt,
        uint256 recallAmt
    ) public {
        // usage_fee must be nonzero (UsageFeeZero reverts) and <= the cap.
        feeWad = bound(feeWad, 1, MembraneConstants.MAX_USAGE_FEE);
        depositAmt = bound(depositAmt, 1_000e18, 500_000e18);
        recallAmt = bound(recallAmt, 1e18, depositAmt);

        // Set the utilization-curve base fee (= effective fee at low u).
        vm.prank(OWNER);
        transmuter.updateOperationalConfig(feeWad, 0, false, 1e17, 1e17, 14 days, 2 days);

        // Deep inventory both sides so utilization stays low and the
        // conversion never floors out on liquidity.
        _seedTransmuterCdt(4_000_000e18);
        _seedTransmuterPairedLocal(4_000_000e18);

        _deposit(vaultUsdc, ALICE, depositAmt);
        uint256 principalBefore = vaultUsdc.depositPrincipal(ALICE);

        uint256 usdcBefore =
            usdc.balanceOf(address(vaultUsdc)) + usdc.balanceOf(address(venueUsdc));
        vm.prank(LE);
        vaultUsdc.repayUserDebt(ALICE, recallAmt);
        uint256 usdcAfter =
            usdc.balanceOf(address(vaultUsdc)) + usdc.balanceOf(address(venueUsdc));
        uint256 valueSpent = usdcBefore - usdcAfter; // pre-fee value that left

        uint256 principalReduction = principalBefore - vaultUsdc.depositPrincipal(ALICE);

        // Floored by principal (a recall exceeding principal can only zero it).
        uint256 expectedFloor = valueSpent < principalBefore ? valueSpent : principalBefore;
        assertGe(
            principalReduction,
            expectedFloor,
            "principal under-reduced: value-received (post-fee) ledger leak"
        );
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
    // Factory coverage curation
    //
    // MIGRATED for CS-3 containment (docs/CS3-CONTAINMENT-DESIGN.md ruling
    // C3): the DeploymentVault leg of `canonicalVenue` is RETIRED. The
    // `canonicalTarget`/`vaultTargetKey` allowlist is retained as the owner's
    // audit record of reviewed DV targets but no longer gates coverage, so the
    // "registering a target canonicalizes the venue" assertions below are
    // retargeted onto the surface that now carries that meaning —
    // `registerCanonicalCoverageVault`. The intent (owner curation is
    // retroactive in both directions, and is owner-only) is preserved, and the
    // demotion itself is now asserted rather than assumed.
    // -----------------------------------------------------------------

    /// @dev Point the factory's containment seam at a stub registry that lists
    ///      + exposes `vault`, isolating the factory's own conjunction.
    function _wireContainment(address vault) internal returns (CCContainmentRegistry reg) {
        reg = new CCContainmentRegistry();
        reg.setListed(vault, true);
        reg.setExposed(vault, true);
        vm.prank(OWNER);
        factory.setCuratorRegistry(address(reg));
    }

    function test_factory_registerCanonicalizesPreExistingAndNew() public {
        // vaultCdt was created in setUp (pair = erc4626 × venueCdt) BEFORE any
        // registration → not canonical yet.
        assertFalse(factory.canonicalVenue(address(vaultCdt)), "not canonical pre-registration");

        // C3: registering the DV TARGET still records the audit fact, but no
        // longer canonicalizes the venue for coverage.
        bytes memory vdCdt = abi.encode(address(venueCdt));
        vm.prank(OWNER);
        factory.registerCanonicalVenueTarget(bytes32("erc4626"), vdCdt);
        assertTrue(
            factory.canonicalTarget(factory.vaultTargetKey(address(vaultCdt))),
            "target allowlist retained as the audit record"
        );
        assertFalse(
            factory.canonicalVenue(address(vaultCdt)),
            "C3: a DeploymentVault target no longer confers coverage eligibility"
        );

        // The surface that DOES: owner coverage-vault curation, retroactive to
        // a pre-existing instance exactly as the target allowlist used to be.
        _wireContainment(address(vaultCdt));
        assertFalse(factory.canonicalVenue(address(vaultCdt)), "allowlist leg still missing");
        vm.prank(OWNER);
        factory.registerCanonicalCoverageVault(address(vaultCdt));
        assertTrue(factory.canonicalVenue(address(vaultCdt)), "retroactive canonicalization");
    }

    function test_factory_unregisterFlipsFalse() public {
        _wireContainment(address(vaultCdt));
        vm.startPrank(OWNER);
        factory.registerCanonicalCoverageVault(address(vaultCdt));
        assertTrue(factory.canonicalVenue(address(vaultCdt)));
        factory.unregisterCanonicalCoverageVault(address(vaultCdt));
        vm.stopPrank();
        assertFalse(factory.canonicalVenue(address(vaultCdt)), "unregister flips to false");
    }

    function test_factory_foreignAddressNeverCanonical() public {
        address foreign = address(0xDEAD);
        assertFalse(factory.isFactoryVault(foreign), "foreign not a factory vault");
        assertFalse(factory.canonicalVenue(foreign), "foreign never canonical");
        // Even with the containment seam wired and the registry claiming the
        // foreign address is listed + exposed, the owner allowlist leg keeps it
        // out (C2: listing is permissionless, so it is never sufficient).
        CCContainmentRegistry reg = new CCContainmentRegistry();
        reg.setListed(foreign, true);
        reg.setExposed(foreign, true);
        vm.startPrank(OWNER);
        factory.setCuratorRegistry(address(reg));
        factory.registerCanonicalVenueTarget(bytes32("erc4626"), abi.encode(address(venueCdt)));
        vm.stopPrank();
        assertFalse(factory.canonicalVenue(foreign), "listed+exposed but not owner-allowlisted");
    }

    /// @dev The containment seam is SET-ONCE and the fail-safe direction of an
    ///      unset registry is "nothing is eligible" (ruling C4).
    function test_factory_curatorRegistryIsSetOnce_andUnsetFailsClosed() public {
        vm.prank(OWNER);
        factory.registerCanonicalCoverageVault(address(vaultCdt));
        assertEq(factory.curatorRegistry(), address(0), "registry unset by default");
        assertFalse(
            factory.canonicalVenue(address(vaultCdt)),
            "unset registry => nothing is eligible (fail-safe)"
        );

        CCContainmentRegistry reg = _wireContainment(address(vaultCdt));
        assertTrue(factory.canonicalVenue(address(vaultCdt)));

        vm.prank(OWNER);
        vm.expectRevert(DeploymentVaultFactory.CuratorRegistryAlreadyWired.selector);
        factory.setCuratorRegistry(address(reg));
    }

    function test_factory_curationIsOwnerOnly() public {
        bytes memory vdCdt = abi.encode(address(venueCdt));
        vm.prank(ALICE);
        vm.expectRevert();
        factory.registerCanonicalVenueTarget(bytes32("erc4626"), vdCdt);

        vm.prank(ALICE);
        vm.expectRevert();
        factory.unregisterCanonicalVenueTarget(bytes32("erc4626"), vdCdt);

        // CS-3 curation surface, same discipline.
        vm.prank(ALICE);
        vm.expectRevert();
        factory.registerCanonicalCoverageVault(address(vaultCdt));

        vm.prank(ALICE);
        vm.expectRevert();
        factory.unregisterCanonicalCoverageVault(address(vaultCdt));

        vm.prank(ALICE);
        vm.expectRevert();
        factory.setCuratorRegistry(address(0xBEEF));
    }
}
