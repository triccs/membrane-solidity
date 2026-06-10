// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";

/// @notice REMEDIATION (Stream 1 / Phase O): regression tests for the
///         fee-on-transfer rejection in `LtvDisco._bootstrapAsset`. Disco
///         detects FoT via a balance-delta probe on a 0-amount self
///         `transfer` and reverts the bootstrap.
contract NormalMockERC20 is IERC20 {
    function totalSupply() external pure returns (uint256) { return 0; }
    function balanceOf(address) external pure returns (uint256) { return 0; }
    function transfer(address, uint256) external pure returns (bool) { return true; }
    function allowance(address, address) external pure returns (uint256) { return 0; }
    function approve(address, uint256) external pure returns (bool) { return true; }
    function transferFrom(address, address, uint256) external pure returns (bool) { return true; }
    function decimals() external pure returns (uint8) { return 18; }
}

/// @notice Fee-on-transfer mock. `transfer(_, 0)` mutates an internal
///         counter that `balanceOf` reads — so the two-call probe sees a
///         delta and Disco rejects the bootstrap. The mock is intentionally
///         minimal so the probe surface is the only thing under test.
contract FoTMockERC20 is IERC20 {
    uint256 internal _ghost;
    function totalSupply() external pure returns (uint256) { return 0; }
    function balanceOf(address) external view returns (uint256) {
        return 100 - _ghost;
    }
    function transfer(address, uint256) external returns (bool) {
        _ghost += 1; // simulated fee burn — probe will detect delta
        return true;
    }
    function allowance(address, address) external pure returns (uint256) { return 0; }
    function approve(address, uint256) external pure returns (bool) { return true; }
    function transferFrom(address, address, uint256) external pure returns (bool) { return true; }
    function decimals() external pure returns (uint8) { return 18; }
}

contract FeeOnTransferRejectionTest is Test {
    LtvDisco internal disco;
    Collateral internal col;
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    function setUp() public {
        IERC20 mbrn = IERC20(address(new NormalMockERC20()));
        IERC20 cdt = IERC20(address(new NormalMockERC20()));
        LtvDisco.Config memory cfg = LtvDisco.Config({
            minimumDeposit: 1,
            unstakingPeriod: 14 days,
            unstakeExecutionWindow: 2 days,
            ltvSwitchingPeriod: 14 days,
            ltvSwitchingExecutionWindow: 2 days,
            managerFeeChangePeriod: 14 days,
            managerFeeChangeExecutionWindow: 2 days,
            affiliateFee: 0,
            maxManagementFee: 1e18
        });
        disco = new LtvDisco(OWNER, GOV, mbrn, cdt, cfg);
        col = new Collateral(OWNER, GOV, new Collateral.AssetParams[](0));
        // Phase O Stream 3.A — cross-organ wiring via `initialize`.
        vm.prank(OWNER);
        col.initialize(address(0), address(disco));
        address[] memory emptyQuotes;
        vm.prank(OWNER);
        disco.initialize(
            address(0), address(0), address(0), address(col),
            address(0), address(0), address(0), address(0), emptyQuotes,
            address(0), address(0), address(0)
        );
    }

    function test_FoT_BootstrapReverts() public {
        FoTMockERC20 fot = new FoTMockERC20();
        bytes32 asset = bytes32(uint256(uint160(address(fot))));
        vm.expectRevert(abi.encodeWithSelector(LtvDisco.FeeOnTransferAsset.selector, asset));
        disco.bootstrapAssetIfNeeded(asset);
    }

    function test_NormalErc20_BootstrapSucceeds() public {
        NormalMockERC20 ok = new NormalMockERC20();
        bytes32 asset = bytes32(uint256(uint160(address(ok))));
        disco.bootstrapAssetIfNeeded(asset);
        assertTrue(disco.assetBootstrapped(asset));
        assertTrue(col.assetExists(asset));
    }
}
