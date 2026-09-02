// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {LqBidderVaultTest} from "./LqBidderVault.t.sol";

/// @title  LqBidderVault NAV-dip regression (H-2 analogue)
/// @notice A fill debits the vault's tranche position (CDT drawn off it) and
///         credits collateral the NAV could not see, in three places: (a)
///         unclaimed legs on the queue/registry, (b) vault-held awaiting
///         sale, (c) auction-escrowed. `totalAssets()` excluded all three, so
///         NAV dipped by the fill and jumped back (+premium) on conversion —
///         extractable by depositing into the dip and exiting after the jump.
///
///         FIX under test: `pendingCollateralValue()` — pending collateral in
///         all three locations valued at the take-time oracle price
///         discounted to the sale floor `100/(100+lowestTier)` (the
///         guaranteed-realizable mark, never optimistic), added to
///         `totalAssets()`. Oracle-unsafe degrades to 0 (the old conservative
///         dip), never a revert.
///
///         PoC provenance (N1): test_navDip_poc_depositAfterFillExtracts was
///         run RED against the pre-fix vault; output in the fix commit.
contract LqBidderVaultNavDipTest is LqBidderVaultTest {
    address internal constant ATTACKER = address(0xBADD);
    address internal constant CRANKER = address(0xC7A20);

    function setUp() public override {
        super.setUp();
        vm.startPrank(OWNER);
        cdt.mint(ATTACKER, 10_000e18);
        // The real-fill test burns CDT through the queue walk (drawForLiquidation).
        cdt.grantRole(cdt.BURNER_ROLE(), address(q));
        cdt.grantRole(cdt.BURNER_ROLE(), address(esc));
        vm.stopPrank();
    }

    // ================================================================
    // (b) vault-held window — the extraction PoC
    // ================================================================

    /// @notice REGRESSION (the N1 instance): depositing into the
    ///         post-claim/pre-conversion window and exiting after the
    ///         conversion must not extract the fill's value from the holders
    ///         of record. Pre-fix the attacker pockets ~half the lot here.
    function test_navDip_poc_depositAfterFillExtracts() public {
        _deposit(ALICE, 1_000e18);

        // The post-claim window: the vault holds won collateral (1:1 oracle
        // ⇒ worth ~100 CDT) that pre-fix totalAssets() cannot see.
        vm.prank(OWNER);
        coll.mint(address(vault), 100e18);

        // Attacker deposits during the window...
        vm.startPrank(ATTACKER);
        cdt.approve(address(vault), 1_000e18);
        vault.deposit(1_000e18, ATTACKER);
        vm.stopPrank();

        // ...the permissionless crank converts (0.5% slippage clears the
        // tier-1 floor)...
        v3.setOutBps(9_950);
        vault.compound();

        // ...and the attacker exits immediately.
        uint256 shares = vault.balanceOf(ATTACKER);
        vm.prank(ATTACKER);
        uint256 got = vault.redeem(shares, ATTACKER, ATTACKER);

        // Post-fix the attacker's shares were priced with the pending lot
        // already in NAV at the floor mark, so the round trip returns the
        // deposit plus at most the floor-to-realized residual (the lot's
        // premium band — deliberately conservative marking, pro-rata to
        // EVERY holder, not an extraction). Pre-fix `got` is ~1_049e18.
        assertLe(got, 1_000e18 + 1e18, "deposit-after-fill extraction");
    }

    /// @notice The mirror direction: an exiter during the window must not be
    ///         underpaid — their redeem carries their slice of the pending
    ///         lot's floor value.
    function test_navDip_totalAssetsSeesVaultHeldCollateral() public {
        _deposit(ALICE, 1_000e18);
        uint256 taBefore = vault.totalAssets();

        vm.prank(OWNER);
        coll.mint(address(vault), 100e18);

        // Floor mark: 100 collateral @ 1:1 oracle, discounted by the lowest
        // rung (1%): 100·100/101.
        uint256 floorMark = (uint256(100e18) * 100) / 101;
        assertApproxEqAbs(
            vault.totalAssets(), taBefore + floorMark, 2, "pending lot enters NAV at the floor mark"
        );
    }

    // ================================================================
    // (a) unclaimed legs — a REAL fill through the queue
    // ================================================================

    /// @notice Drive an actual liquidation through the REAL LiqQueue: the
    ///         vault's virtual leg is consumed (tranche debited, leg pending
    ///         credited in the same tx). NAV must not dip — the leg's pending
    ///         collateral is visible to `totalAssets()` before any claim.
    function test_navDip_totalAssetsSeesUnclaimedLegs() public {
        _deposit(ALICE, 1_000e18);
        vault.elect();
        uint256 taBefore = vault.totalAssets();

        // The engine's Step 3 pre-funds the queue, then walks the slots
        // (mirrors test/invariants/LqVirtualBidInvariants.t.sol).
        vm.prank(OWNER);
        coll.mint(address(q), 50e18);
        vm.prank(address(0xF0F0));
        q.liquidate(ASSET, 50e18, 50e18, address(0));

        // The fill drew CDT off the tranche at a premium; the leg's pending
        // collateral (worth the draw × (1+premium) at the 1:1 oracle) is
        // credited in the SAME tx. Floor-marked NAV may not dip by more than
        // the premium-band rounding on the lot.
        assertGe(
            vault.totalAssets(),
            taBefore - 1e18,
            "NAV dipped: unclaimed leg collateral invisible to totalAssets"
        );

        // And the pending value is genuinely there (not merely a no-op walk).
        uint256 pending = vault.pendingCollateralValue();
        assertGt(pending, 0, "fill credited no visible pending value");
    }

    // ================================================================
    // (c) auction escrow
    // ================================================================

    /// @notice Kicking an auction moves the lot into escrow but NOT out of
    ///         NAV: escrowed collateral is still the holders' value until a
    ///         take converts it (the take then swaps it for >= floor CDT).
    function test_navDip_totalAssetsSeesAuctionEscrow() public {
        _deposit(ALICE, 1_000e18);
        vm.prank(OWNER);
        coll.mint(address(vault), 100e18);

        uint256 taBefore = vault.totalAssets();
        vm.prank(CRANKER);
        vault.kickAuction();
        assertEq(vault.totalAssets(), taBefore, "kick must not move NAV");
    }

    // ================================================================
    // Degradation + earmark exclusion
    // ================================================================

    /// @notice Oracle-unsafe pending valuation degrades to zero (the old
    ///         conservative dip) — deposits/withdrawals keep working.
    function test_navDip_oracleUnsafeDegradesToZero() public {
        _deposit(ALICE, 1_000e18);
        vm.prank(OWNER);
        coll.mint(address(vault), 100e18);
        assertGt(vault.pendingCollateralValue(), 0, "sane oracle values the lot");

        orc.setUnsafe(ASSET, true);
        assertEq(vault.pendingCollateralValue(), 0, "unsafe oracle = no information, not a revert");
        _deposit(BOB, 10e18); // still usable
    }

    /// @notice CLASS DETECTOR (N1 artifact 2): the property behind the PoC,
    ///         generalized — for ANY pending-lot size and ANY attacker
    ///         deposit, the deposit→convert→redeem round trip returns at most
    ///         the deposit plus the lot's floor-to-realized residual (bounded
    ///         by the premium band, ~2% of the lot), never a slice of the lot
    ///         itself. Catches the CATEGORY (a value location invisible to
    ///         `totalAssets()` around a conversion boundary), not just the
    ///         one occurrence: any future venue whose escrow drops out of NAV
    ///         re-fails this fuzz. Wired into `forge test` (artifact 3).
    function testFuzz_navDip_roundTripCannotExtract(uint256 lot, uint256 dep) public {
        lot = bound(lot, 1e16, 500e18);
        dep = bound(dep, 1e18, 5_000e18);

        _deposit(ALICE, 1_000e18);
        vm.startPrank(OWNER);
        coll.mint(address(vault), lot);
        cdt.mint(ATTACKER, dep);
        vm.stopPrank();

        vm.startPrank(ATTACKER);
        cdt.approve(address(vault), dep);
        vault.deposit(dep, ATTACKER);
        vm.stopPrank();

        v3.setOutBps(9_950);
        vault.compound();

        uint256 shares = vault.balanceOf(ATTACKER);
        vm.prank(ATTACKER);
        uint256 got = vault.redeem(shares, ATTACKER, ATTACKER);

        assertLe(
            got,
            dep + Math.mulDiv(lot, 2, 100) + 2,
            "round trip extracted more than the residual band"
        );
    }

    /// @notice Holder-earmarked collateral (`totalPendingCollateral`) is NOT
    ///         vault NAV — it belongs to specific holders of record.
    function test_navDip_earmarkedCollateralStaysExcluded() public {
        _deposit(ALICE, 1_000e18);
        vm.prank(OWNER);
        coll.mint(address(vault), 100e18);

        // Park the market, run the full auction, hand the lot to holders.
        v3.setOutBps(8_000);
        vm.prank(CRANKER);
        vault.kickAuction();
        vm.warp(block.timestamp + vault.auctionDuration() + 1);
        vault.distributeInKind();

        // The earmarked lot must have LEFT NAV (it is ALICE's personal claim
        // now, taken via claimPending, not share value).
        uint256 floorMark = (uint256(100e18) * 100) / 101;
        assertLt(
            vault.totalAssets(),
            1_000e18 + floorMark / 100,
            "earmarked collateral must not remain in NAV"
        );
    }
}
