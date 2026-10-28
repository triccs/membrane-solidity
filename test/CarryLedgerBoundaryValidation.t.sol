// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {CuratorCarryLedger} from "../contracts/vaults/CuratorCarryLedger.sol";
import {CarryCloneFactoryHarness, CarryDecimalToken} from "./CuratorCarryLedger.t.sol";

/// @notice Initialization rejection and public maturity transitions at exact boundaries.
contract CarryLedgerBoundaryValidationTest is Test {
    CuratorCarryLedger internal implementation;
    CarryCloneFactoryHarness internal factory;
    CarryDecimalToken internal asset;
    CuratorCarryLedger internal ledger;

    function setUp() public {
        vm.warp(100);
        implementation = new CuratorCarryLedger();
        factory = new CarryCloneFactoryHarness(address(implementation));
        asset = new CarryDecimalToken(18);
        ledger = CuratorCarryLedger(Clones.clone(address(implementation)));
    }

    function test_ZeroInitializationArgumentsRejectAtomicallyAndValidRetryWorks() public {
        vm.prank(address(factory));
        vm.expectRevert(CuratorCarryLedger.ZeroAddress.selector);
        ledger.initialize(address(0), address(asset), address(this));
        _assertUninitialized();
        vm.prank(address(factory));
        vm.expectRevert(CuratorCarryLedger.ZeroAddress.selector);
        ledger.initialize(address(this), address(0), address(this));
        _assertUninitialized();
        vm.prank(address(factory));
        vm.expectRevert(CuratorCarryLedger.ZeroAddress.selector);
        ledger.initialize(address(this), address(asset), address(0));
        _assertUninitialized();
        _initialize();
        assertTrue(ledger.initialized());
        assertEq(ledger.factory(), address(factory));
        assertEq(ledger.vault(), address(this));
        assertEq(ledger.asset(), address(asset));
        assertEq(ledger.registry(), address(this));
        assertEq(ledger.assetDecimals(), 18);
    }

    function test_Decimals78RejectAtomicallyAndValidAssetRetryWorks() public {
        CarryDecimalToken invalidAsset = new CarryDecimalToken(78);
        vm.prank(address(factory));
        vm.expectRevert(abi.encodeWithSelector(CuratorCarryLedger.InvalidDecimals.selector, uint8(78)));
        ledger.initialize(address(this), address(invalidAsset), address(this));
        _assertUninitialized();
        _initialize();
        assertEq(ledger.asset(), address(asset));
        assertEq(ledger.assetDecimals(), 18);
        assertEq(ledger.assetScale(), 1);
    }

    function test_CloseAllPendingPreservesMatureExposureAndIntegral() public {
        _initialize();
        ledger.recordExposureCheckpoint(0, 700);
        vm.warp(100 + 7 days);
        ledger.recordExposureCheckpoint(700, 1000);
        _assertMaturity(uint64(100 + 7 days), 1000, 700, 300, 700);
        vm.warp(100 + 8 days);
        ledger.recordExposureCheckpoint(1000, 700);
        _assertMaturity(uint64(100 + 8 days), 700, 700, 0, 700);
        assertEq(ledger.cumulativeExposureAt(uint64(100 + 8 days)), (700 * 7 + 1000) * 1 days);
        vm.warp(100 + 9 days);
        _assertMaturity(uint64(100 + 9 days), 700, 700, 0, 700);
        assertEq(ledger.cumulativeExposureAt(uint64(100 + 9 days)), (700 * 7 + 1000 + 700) * 1 days);
        assertEq(ledger.graceStartedAt(), 100);
        assertEq(ledger.graceEndsAt(), 100 + 7 days);
    }

    function test_ExpiredPendingThenTopUpStartsNewRampWithoutLosingHistory() public {
        _initialize();
        ledger.recordExposureCheckpoint(0, 700);
        vm.warp(100 + 7 days);
        ledger.recordExposureCheckpoint(700, 800);
        _assertMaturity(uint64(100 + 7 days), 800, 700, 100, 700);
        vm.warp(100 + 14 days);
        ledger.recordExposureCheckpoint(800, 1000);
        _assertMaturity(uint64(100 + 14 days), 1000, 800, 200, 800);
        assertEq(ledger.cumulativeExposureAt(uint64(100 + 7 days)), 700 * 7 days);
        assertEq(ledger.cumulativeExposureAt(uint64(100 + 14 days)), (700 * 7 + 800 * 7) * 1 days);
        vm.warp(100 + 15 days);
        _assertMaturity(uint64(100 + 15 days), 1000, 800, 200, 828);
        assertEq(ledger.cumulativeExposureAt(uint64(100 + 15 days)), (700 * 7 + 800 * 7 + 1000) * 1 days);
        assertEq(ledger.exposureCheckpointCount(), 3);
        assertEq(ledger.graceStartedAt(), 100);
        assertEq(ledger.graceEndsAt(), 100 + 7 days);
    }

    function _initialize() internal {
        vm.prank(address(factory));
        ledger.initialize(address(this), address(asset), address(this));
    }

    function _assertUninitialized() internal view {
        assertFalse(ledger.initialized());
        assertEq(ledger.factory(), address(0));
        assertEq(ledger.vault(), address(0));
        assertEq(ledger.asset(), address(0));
        assertEq(ledger.registry(), address(0));
        assertEq(ledger.assetDecimals(), 0);
        assertEq(ledger.assetScale(), 0);
    }

    function _assertMaturity(uint64 timestamp, uint256 live, uint256 mature, uint256 pending, uint256 eligible)
        internal
        view
    {
        (uint256 actualLive, uint256 actualMature, uint256 actualPending, uint256 actualEligible) =
            ledger.maturityStateAt(timestamp);
        assertEq(actualLive, live);
        assertEq(actualMature, mature);
        assertEq(actualPending, pending);
        assertEq(actualEligible, eligible);
        assertEq(ledger.liveExposure(), live);
        assertEq(ledger.avoidanceEligibleExposure(), eligible);
    }
}
