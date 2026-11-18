// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco, IAuctionForLtvDisco} from "../../contracts/LtvDisco.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";

// Q89 merge (2026-11-15). On the PR #40 line `Collateral.currentMaxLTV` WAS the
// Disco reading (no Collateral glide existed there). On the merged branch the
// same read is `Collateral.targetMaxLTV` — `master` renamed the old body and
// put its own 5 pp / 14 days glide in front of `currentMaxLTV`. Every assertion
// in this file is about the value Collateral TAKES FROM Disco, so each reads
// `targetMaxLTV`. The applied line (`currentMaxLTV`) then also passes
// `master`'s glide: two rate limits in series, which the owner ruled against
// on 2026-11-15 ("keep one"). That is flagged on the board (Q89) and is not
// resolved here.
/// @dev Records the sale the disco starts; the test plays the Auction itself
///      (it pranks this address to drive `sendMBRNForSale`).
contract R57MockAuction is IAuctionForLtvDisco {
    function startMBRNSale(uint256, bytes32, uint256) external {}
}

/// @title  R57DiscoSlotSetsLtv
/// @notice Instance regression for defect R57 (board 2026-11-12, owner ruling
///         2026-11-13 "Disco obviously needs to be fixed") and for board task
///         Q4 (the additive Disco loss index).
///
///         R57: `LtvDisco.queryAverageLTV` returned `assetTotalMbrn /
///         assetTotalVT` capped at 90% — the hard cap for every asset that was
///         never slashed — and a deposit's LTV slot was not stored. So Disco
///         stakers could not set an asset's maximum LTV. Rust: the reading is
///         the stake-weighted mean of the slot LTVs
///         (membrane-core `contracts/ltv_disco/src/query.rs:613-647`).
///
///         Q4: `depositLossIndex += mbrn / snapshot` is additive, so a second
///         bad-debt auction on an asset slashes stakers by more than the MBRN
///         sold and strands the difference.
///
///         This file uses ONLY functions that exist on the pre-fix base
///         (`ef15d94`), so it compiles there and FAILS there. The real
///         `Collateral` and the real `LtvDisco` are wired together — no mock
///         stands in for either (membrane-validation-and-qa §7.2).
///
///         Attacker direction (N10): UP. A reading above what stakers voted
///         lets a borrower draw more against the asset than anyone agreed to
///         back. The assertions are equalities, so both directions are bound.
contract R57DiscoSlotSetsLtvTest is Test {
    LtvDisco internal disco;
    Collateral internal collateral;
    MembraneToken internal mbrn;
    MembraneToken internal cdt;
    R57MockAuction internal auction;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant ALICE = address(0xA1);
    address internal constant BOB = address(0xB2);
    address internal constant CDP = address(0xCD9);
    address internal constant BUYER = address(0xBEEF);

    bytes32 internal constant ATOM = bytes32("uatom");
    uint256 internal constant TEMP_LTV = 60e16;

    function setUp() public {
        vm.warp(1_700_000_000);
        mbrn = new MembraneToken("MBRN", "MBRN", OWNER);
        cdt = new MembraneToken("CDT", "CDT", OWNER);

        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1e18,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 1e16,
            maxManagementFee: 25e16
        });
        disco = new LtvDisco(OWNER, GOV, IERC20(address(mbrn)), IERC20(address(cdt)), cfg);
        auction = new R57MockAuction();

        // A genesis asset (no onboarding window): Collateral reads Disco from
        // the first block, and falls back to temp_ltv while Disco reports 0.
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0] = Collateral.AssetParams({
            denom: ATOM,
            temp_ltv: TEMP_LTV,
            max_threshold_to_delay: 0,
            oracle_source: address(0),
            enabled: true,
            onboarding_window_end: 0,
            max_ltv_cap: 0 // Q89 merge: master field; 0 = the 90 % default cap
        });
        collateral = new Collateral(OWNER, GOV, genesis);

        vm.startPrank(OWNER);
        collateral.initialize(address(disco), address(disco));
        address[] memory noQuotes;
        disco.initialize(
            address(0), // acquisition
            address(auction),
            CDP,
            address(collateral),
            address(0), // emissionsVoting
            address(0), // liquidationEngine
            address(0), // oracle
            address(0), // points
            noQuotes,
            address(0), // revenueDistributor
            address(0), // v3Factory
            address(0) // weth
        );
        mbrn.grantRole(mbrn.MINTER_ROLE(), OWNER);
        mbrn.mint(ALICE, 1_000_000e18);
        mbrn.mint(BOB, 1_000_000e18);
        vm.stopPrank();

        vm.prank(ALICE);
        mbrn.approve(address(disco), type(uint256).max);
        vm.prank(BOB);
        mbrn.approve(address(disco), type(uint256).max);
    }

    /// @notice R57 — stake in a LOW LTV slot must LOWER the asset's LTV.
    ///         Pre-fix: `currentMaxLTV` is 90% (the hard cap) whatever slot the
    ///         stake names. Post-fix: it settles at the slot the stake chose.
    function test_R57_stakeInLowSlotLowersTheAssetLtv() public {
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 50, 5_000e18, address(0), address(0));

        // Long after any rate limit could still be in flight.
        vm.warp(block.timestamp + 365 days);

        assertEq(collateral.targetMaxLTV(ATOM), 50e16, "asset LTV must be the LTV its stakers voted (50%)");
    }

    /// @notice R57 — the reading is the STAKE-WEIGHTED mean of the slots.
    ///         1,000 MBRN at 40% and 3,000 MBRN at 80% ⇒ 70%.
    function test_R57_readingIsStakeWeightedMeanOfSlots() public {
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 40, 1_000e18, address(0), address(0));
        vm.prank(BOB);
        disco.submitDeposit(ATOM, 80, 3_000e18, address(0), address(0));

        vm.warp(block.timestamp + 365 days);

        assertEq(disco.queryAverageLTV(ATOM), 70e16, "(1000*40 + 3000*80) / 4000 = 70%");
        assertEq(collateral.targetMaxLTV(ATOM), 70e16, "Collateral consumes the stake-weighted reading");
    }

    /// @notice Q4 — a SECOND bad-debt auction must slash stakers by exactly
    ///         the MBRN sold. Pre-fix the additive index wipes the staker
    ///         (idx 0.5 + 250/500 = 1.0) and strands 250 MBRN in the contract.
    function test_Q4_secondAuctionSlashesExactlyWhatWasSold() public {
        vm.prank(ALICE);
        disco.submitDeposit(ATOM, 80, 1_000e18, address(0), address(0));

        _auctionFill(500e18);
        assertEq(disco.userBalanceOf(ALICE, ATOM), 500e18, "first auction: 1000 - 500");

        _auctionFill(250e18);
        assertEq(disco.userBalanceOf(ALICE, ATOM), 250e18, "second auction: 500 - 250, not a wipe");
        assertEq(disco.assetTotalMbrn(ATOM), 250e18, "book total == what stakers can still exit with");
        assertEq(mbrn.balanceOf(address(disco)), 250e18, "no MBRN stranded: balance == book");
    }

    function _auctionFill(uint256 mbrnSold) internal {
        vm.prank(CDP);
        disco.queueAuction(ATOM, mbrnSold);
        vm.prank(address(auction));
        disco.sendMBRNForSale(ATOM, mbrnSold, BUYER);
        vm.prank(address(auction));
        disco.clearBadDebtFreeze(ATOM, mbrnSold);
    }
}
