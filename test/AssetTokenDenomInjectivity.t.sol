// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {Cdp} from "../contracts/Cdp.sol";
import {Collateral} from "../contracts/Collateral.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneAccessControl} from "../contracts/lib/AccessControl.sol";
import {PositionCustody} from "../contracts/lib/PositionCustody.sol";

import {AutonomousCollateralWiringFixture} from "./AutonomousCollateralWiring.t.sol";

/// @title  denom→token injectivity — instance regression + class detector
/// @notice DEFECT (found 2026-09-17, test-confirmed on master 3203e8f5): every
///         "already listed" guard on the autonomous onboarding path was keyed
///         by DENOM, so one ERC20 could be listed under an owner string denom
///         (`bytes32("TKN")`) AND its autonomous address-cast alias. Everything
///         denom-keyed then split across two keys the caller picks between:
///         the owner's supply cap did not bind the alias (650 held vs a 150
///         cap), custody isolation was skipped (alias deposits sat in the
///         shared pool), one position held the token twice, and the alias
///         carried its own LTV / delay window / oracle route.
///
///         FIX: `Cdp.denomOfSegment` reverse map (keyed (token, ltvCap) —
///         owner ruling 2026-09-19: one denom per SEGMENT) + `TokenAlreadyWired` in
///         `Cdp.setAssetToken` — the first organ BA-7 touches, with no
///         try/catch, so the alias bootstrap aborts atomically.
///
///         Real organs (ACW fixture). The owner launch-lists TKN under the
///         string denom with a cap + custody, then RENOUNCES; a random EOA
///         then tries the alias. Pre-fix every regression below fails (the
///         PoC form of this file passed 5/5 on the bug — see the agent board).
contract AssetTokenDenomInjectivityTest is AutonomousCollateralWiringFixture {
    bytes32 internal constant LABEL = bytes32("TKN");
    uint256 internal constant OWNER_CAP = 150e18;

    function setUp() public override {
        _deployRealSystem();

        newAsset = new MembraneToken("Token", "TKN", OWNER);
        newDenom = bytes32(uint256(uint160(address(newAsset)))); // the would-be alias
        oracle.setPrice(LABEL, 1e18);
        oracle.setPrice(newDenom, 1e18);

        PositionCustody custodyImpl = new PositionCustody();
        vm.startPrank(OWNER);
        newAsset.grantRole(newAsset.MINTER_ROLE(), OWNER);
        newAsset.mint(ALICE, 1000e18);
        collateral.addAssetAtInstantiate(
            Collateral.AssetParams({
                denom: LABEL,
                temp_ltv: 80e16,
                max_threshold_to_delay: 4e16,
                oracle_source: address(oracle),
                enabled: true,
                onboarding_window_end: 0,
                max_ltv_cap: 0 // default 90% cap (delayed class) — merge fixup after the LTV-cap model landed
            })
        );
        cdp.setAssetToken(LABEL, address(newAsset));
        cdp.registerSupplyCap(LABEL, OWNER_CAP);
        cdp.setUsdcCustodyImpl(address(custodyImpl));
        // custody is default-on for every wired denom (2026-09-19, b8cb9c8e) — no opt-in call
        liqQueue.addQueue(LABEL, 30, 1e24, IERC20(address(newAsset)));
        engine.setCollateralToken(LABEL, IERC20(address(newAsset)));
        vm.stopPrank();

        vm.prank(ALICE);
        newAsset.approve(address(cdp), type(uint256).max);
    }

    /// Launch window closes: nobody can re-wire or delist after this.
    function _renounce() internal {
        vm.startPrank(OWNER);
        cdp.renounceOwnership();
        liqQueue.renounceOwnership();
        engine.renounceOwnership();
        vm.stopPrank();
    }

    function _addrCast(address t) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(t)));
    }

    // =================================================================
    // Instance regression — owner-first: the alias bootstrap is rejected
    // atomically, and the listed token keeps its single denom.
    // =================================================================
    function test_Regression_AliasBootstrapOfListedTokenReverts() public {
        _renounce();
        assertEq(cdp.denomOfSegment(cdp.segmentOf(LABEL)), LABEL, "reverse map set by owner listing");
        assertEq(cdp.firstDenomOfToken(address(newAsset)), LABEL, "anchor set by owner listing");

        // The autonomous caller may not add a segment to a listed token at ANY
        // cap (the anchor check fires before the per-cap segment check).
        vm.prank(RANDO);
        vm.expectRevert(abi.encodeWithSelector(Cdp.AutonomousSegmentNotAllowed.selector, address(newAsset), LABEL));
        disco.bootstrapAssetIfNeeded(newDenom);

        // Atomic: nothing from BA-1..BA-7 survived.
        assertFalse(disco.assetBootstrapped(newDenom), "bootstrap flag rolled back");
        assertFalse(collateral.assetExists(newDenom), "no alias Collateral record");
        assertEq(address(cdp.assetToken(newDenom)), address(0), "cdp alias unwired");
        assertEq(address(liqQueue.collateralToken(newDenom)), address(0), "queue alias unwired");
        assertEq(address(engine.collateralToken(newDenom)), address(0), "engine alias unwired");
        // Label listing untouched.
        assertEq(address(cdp.assetToken(LABEL)), address(newAsset), "label still wired");
    }

    /// The alias denom accepts NO deposits (it never became a collateral key),
    /// so the owner's cap and custody are the only regime for this token.
    function test_Regression_AliasDepositRejected_LabelRegimeBinds() public {
        _renounce();
        vm.prank(RANDO);
        vm.expectRevert();
        disco.bootstrapAssetIfNeeded(newDenom);

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.UnregisteredCollateral.selector, newDenom));
        cdp.deposit(0, ALICE, _funds(newDenom, 1e18));

        // Label: cap binds at 150, custody clone holds the deposit.
        vm.prank(ALICE);
        uint256 pid = cdp.deposit(0, ALICE, _funds(LABEL, OWNER_CAP));
        assertTrue(cdp.custodyOf(pid) != address(0), "label deposit isolated");
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Cdp.SupplyCapExceeded.selector, LABEL, OWNER_CAP + 1, OWNER_CAP));
        cdp.deposit(0, ALICE, _funds(LABEL, 1));
    }

    /// `Transmuter.enterVault` reaches the bootstrap inside try/catch: the alias
    /// attempt is swallowed and the deposit fails on the unregistered alias,
    /// while a tranche deposit against the owner's label still lands.
    function test_Regression_EnterVault_AliasSwallowed_LabelNotBricked() public {
        _renounce();
        address seeder = address(0x5EED);
        vm.prank(OWNER);
        usdc.mint(seeder, 200e18);
        vm.startPrank(seeder);
        usdc.approve(address(transmuter), 200e18);
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        juniors[0] = true;
        amounts[0] = 100e18;

        assets[0] = newDenom;
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidCollateralAsset.selector, newDenom));
        transmuter.enterVault(seeder, 0, 100e18, assets, juniors, amounts, bytes32(0));
        assertFalse(disco.assetBootstrapped(newDenom), "swallowed alias bootstrap left no state");

        assets[0] = LABEL;
        transmuter.enterVault(seeder, 0, 100e18, assets, juniors, amounts, bytes32(0));
        vm.stopPrank();
        assertEq(transmuter.trancheTotalStaked(LABEL), 100e18, "label tranche deposit landed");
    }

    /// Owner-side mistake: the same token under two labels at the same cap
    /// (master's Collateral reports no cap ⇒ both in the cap-0 segment).
    function test_Regression_SecondLabelForSameTokenReverts() public {
        MembraneToken t2 = new MembraneToken("Two", "TWO", OWNER);
        vm.prank(OWNER);
        cdp.setAssetToken(bytes32("TWO-A"), address(t2));
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.TokenAlreadyWired.selector, address(t2), bytes32("TWO-A")));
        cdp.setAssetToken(bytes32("TWO-B"), address(t2));
    }

    /// Disco-first: an autonomously listed token cannot gain an owner label at
    /// the SAME cap (on master every cap reads 0). At a different cap the owner
    /// MAY add a segment — see test/AssetTokenSegmentInjectivity.t.sol.
    function test_Regression_LabelAfterAutonomousListingReverts() public {
        MembraneToken t3 = new MembraneToken("Three", "THREE", OWNER);
        bytes32 alias_ = _addrCast(address(t3));
        vm.prank(RANDO);
        disco.bootstrapAssetIfNeeded(alias_);
        assertEq(cdp.denomOfSegment(cdp.segmentOf(alias_)), alias_, "reverse map set by BA-7");
        assertEq(cdp.firstDenomOfToken(address(t3)), alias_, "anchor set by BA-7");

        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Cdp.TokenAlreadyWired.selector, address(t3), alias_));
        cdp.setAssetToken(bytes32("THREE"), address(t3));
    }

    /// A zero token never wired anything and must not claim the reverse map's
    /// `address(0)` key (refuter F3, 2026-09-17).
    function test_Regression_ZeroTokenRejected() public {
        vm.prank(OWNER);
        vm.expectRevert(MembraneAccessControl.ZeroAddress.selector);
        cdp.setAssetToken(bytes32("ZERO"), address(0));
        assertEq(cdp.denomOfSegment(cdp.segmentKey(address(0), 0)), bytes32(0), "reverse map untouched");
    }

    // =================================================================
    // Class detector — for ANY label and EITHER ordering, at most one denom
    // ever maps to a token, and the reverse map names exactly that denom.
    // =================================================================
    function testFuzz_DenomToTokenInjective(bytes32 label, bool labelFirst) public {
        MembraneToken t = new MembraneToken("Fuzz", "FZ", OWNER);
        bytes32 alias_ = _addrCast(address(t));
        vm.assume(label != bytes32(0) && label != alias_ && label != LABEL && label != CDT_DENOM);
        vm.assume(address(cdp.assetToken(label)) == address(0));

        if (labelFirst) {
            vm.prank(OWNER);
            cdp.setAssetToken(label, address(t));
            vm.prank(RANDO);
            vm.expectRevert(abi.encodeWithSelector(Cdp.AutonomousSegmentNotAllowed.selector, address(t), label));
            disco.bootstrapAssetIfNeeded(alias_);
        } else {
            vm.prank(RANDO);
            disco.bootstrapAssetIfNeeded(alias_);
            vm.prank(OWNER);
            vm.expectRevert(abi.encodeWithSelector(Cdp.TokenAlreadyWired.selector, address(t), alias_));
            cdp.setAssetToken(label, address(t));
        }

        bytes32 winner = labelFirst ? label : alias_;
        bytes32 loser = labelFirst ? alias_ : label;
        assertEq(address(cdp.assetToken(winner)), address(t), "first listing holds");
        assertEq(address(cdp.assetToken(loser)), address(0), "second listing never landed");
        assertEq(cdp.denomOfSegment(cdp.segmentOf(winner)), winner, "reverse map names the one denom");
        assertEq(cdp.firstDenomOfToken(address(t)), winner, "anchor names the first listing");
        assertEq(
            cdp.segmentOf(winner),
            cdp.segmentKey(address(t), MembraneConstants.MAX_LTV_HARD_CAP),
            "default (90%) segment: an unregistered or 0-cap listing normalises to the default cap"
        );
    }
}
