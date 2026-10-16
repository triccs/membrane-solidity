// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {CS3MockTransmuter} from "./CS3Fixture.sol";
import {CarryDecimalToken} from "./CuratorCarryLedger.t.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {DecimalNormalizer} from "../contracts/lib/DecimalNormalizer.sol";

/// @notice Pins only cached identity getter compatibility, not mock conversion math.
/// @dev The real Transmuter contract type supplies ABI/return-type authority;
///      no new hand-declared interface stands in for the production getters.
contract CS3MockTransmuterIdentityTest is Test {
    function test_PairedIdentityZeroDecimals() public {
        _assertIdentity(0, 1e18);
    }

    function test_PairedIdentitySixDecimals() public {
        _assertIdentity(6, 1e12);
    }

    function test_PairedIdentityEighteenDecimals() public {
        _assertIdentity(18, 1);
    }

    function test_PairedIdentityTwentyFourDecimals() public {
        _assertIdentity(24, 1e6);
    }

    function test_PairedIdentitySeventySevenDecimals() public {
        _assertIdentity(77, 1e59);
    }

    function test_DisabledPairedAssetUsesRealIdentityDefaults() public {
        CarryDecimalToken cdt = new CarryDecimalToken(18);
        CS3MockTransmuter mock = new CS3MockTransmuter(IERC20(address(0)), IERC20(address(cdt)), 0);
        Transmuter realAbi = Transmuter(payable(address(mock)));
        assertEq(address(realAbi.pairedAsset()), address(0));
        uint8 decimals_ = realAbi.pairedAssetDecimals();
        uint256 scale_ = realAbi.pairedScale();
        assertEq(decimals_, 18);
        assertEq(scale_, 1);
    }

    function test_UnsupportedDecimalsRejectedBySharedNormalizer() public {
        CarryDecimalToken paired = new CarryDecimalToken(78);
        CarryDecimalToken cdt = new CarryDecimalToken(18);
        vm.expectRevert(abi.encodeWithSelector(DecimalNormalizer.InvalidDecimals.selector, uint8(78)));
        new CS3MockTransmuter(IERC20(address(paired)), IERC20(address(cdt)), 0);
    }

    function _assertIdentity(uint8 decimals_, uint256 expectedScale) internal {
        CarryDecimalToken paired = new CarryDecimalToken(decimals_);
        CarryDecimalToken cdt = new CarryDecimalToken(18);
        CS3MockTransmuter mock = new CS3MockTransmuter(IERC20(address(paired)), IERC20(address(cdt)), 0);
        Transmuter realAbi = Transmuter(payable(address(mock)));
        assertEq(address(realAbi.pairedAsset()), address(paired));
        // These assignments also pin production's uint8/uint256 getter types.
        uint8 productionTypedDecimals = realAbi.pairedAssetDecimals();
        uint256 productionTypedScale = realAbi.pairedScale();
        assertEq(productionTypedDecimals, decimals_);
        assertEq(productionTypedScale, expectedScale);
        assertEq(mock.pairedAssetDecimals(), decimals_);
        assertEq(mock.pairedScale(), expectedScale);

        // The real organ snapshots metadata at construction. A later token
        // response change must not turn the mock getters into live token reads.
        uint8 changed = decimals_ == 18 ? 6 : 18;
        vm.mockCall(address(paired), abi.encodeCall(IERC20Metadata.decimals, ()), abi.encode(changed));
        assertEq(IERC20Metadata(address(paired)).decimals(), changed);
        assertEq(realAbi.pairedAssetDecimals(), decimals_);
        assertEq(realAbi.pairedScale(), expectedScale);
    }
}
