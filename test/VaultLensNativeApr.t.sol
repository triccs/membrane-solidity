// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {CuratorIncentiveFacet} from "../contracts/vaults/CuratorIncentiveFacet.sol";
import {VaultLens} from "../contracts/lens/VaultLens.sol";

/// @dev External asset boundary with deliberately mutable metadata.
contract LensAprAsset is ERC20 {
    uint8 internal precision;

    constructor(uint8 precision_) ERC20("Lens asset", "LA") {
        precision = precision_;
    }

    function decimals() public view override returns (uint8) {
        return precision;
    }

    function setDecimals(uint8 precision_) external {
        precision = precision_;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Real CV, real Registry and real incentive/Registry facets. Storage
///      seeding isolates the read boundary; it does not establish reachability
///      through production listing, allocation or allowance accrual.
contract VaultLensNativeAprTest is Test {
    using stdStorage for StdStorage;

    VaultLens internal lens;
    CuratorRegistry internal registry;
    LensAprAsset internal cdt;
    CuratorIncentiveFacet internal incentiveFacet;

    function setUp() public {
        lens = new VaultLens();
        cdt = new LensAprAsset(18);
        registry = new CuratorRegistry(address(this), address(0x600D), IERC20(address(cdt)));
        incentiveFacet = new CuratorIncentiveFacet();
    }

    function _vault(uint8 precision) internal returns (CuratorVault vault, LensAprAsset asset) {
        asset = new LensAprAsset(precision);
        vault = new CuratorVault(
            CuratorVault.CoreParams({
                owner: address(this),
                asset: address(asset),
                name: "Lens CV",
                symbol: "LCV",
                cdt: address(cdt),
                registry: address(registry),
                drawTracker: address(0xD12A),
                revenueDistributor: address(0xD157),
                timelock: 1 days,
                bufferTargetWad: 0
            }),
            address(this),
            address(incentiveFacet)
        );
    }

    function _seed(CuratorVault vault, LensAprAsset asset, uint256 gain, uint256 arrears, uint256 allowance)
        internal
    {
        // Keep the real asset balance consistent with gross idle backing.
        asset.mint(address(vault), gain + arrears);
        stdstore.target(address(vault)).sig(vault.idleLedger.selector).checked_write(gain + arrears);
        stdstore.target(address(vault)).sig(vault.owedProtocol.selector).checked_write(arrears);
        stdstore.target(address(registry)).sig(registry.accruedAprAllowance.selector).with_key(address(vault))
            .checked_write(allowance);
        assertEq(vault.totalAssets(), gain);
        assertEq(vault.lastSettledAssets(), 0);
        assertEq(registry.aprAllowance(address(vault)), allowance);
    }

    /// @dev Independent oracle: integer quotient/product, not DecimalNormalizer.
    ///      Ordinary Foundry test discovery wires this detector into forge test.
    function testFuzz_NativeAprDecimalClass(uint8 precisionSeed, uint96 gainSeed, uint128 allowanceSeed, uint96 arrears)
        public
    {
        uint8 precision = uint8(bound(uint256(precisionSeed), 0, 77));
        uint256 allowance = allowanceSeed;
        uint256 nativeAllowance;
        if (precision < 18) {
            nativeAllowance = allowance / (10 ** uint256(18 - precision));
        } else {
            uint256 factor = 10 ** uint256(precision - 18);
            allowance = bound(allowance, 0, type(uint256).max / factor);
            nativeAllowance = allowance * factor;
        }
        uint256 gain = gainSeed;
        (CuratorVault vault, LensAprAsset asset) = _vault(precision);
        _seed(vault, asset, gain, arrears, allowance);
        uint256 expectedCurrent = gain < nativeAllowance ? gain : nativeAllowance;
        assertEq(lens.pendingProtocolPayment(address(vault)), uint256(arrears) + expectedCurrent);
    }

    function test_NativeAprEighteenDecimalIdentityAndArrears() public {
        (CuratorVault vault, LensAprAsset asset) = _vault(18);
        _seed(vault, asset, 100e18, 3e18, 10e18);
        assertEq(lens.pendingProtocolPayment(address(vault)), 13e18);
    }

    function test_NativeAprZeroGainPreservesArrears() public {
        (CuratorVault vault, LensAprAsset asset) = _vault(6);
        _seed(vault, asset, 0, 7e6, 10e18);
        assertEq(lens.pendingProtocolPayment(address(vault)), 7e6);
    }

    function test_NativeAprZeroGainSkipsOverflowingAllowanceConversion() public {
        (CuratorVault emptyVault, LensAprAsset emptyAsset) = _vault(77);
        _seed(emptyVault, emptyAsset, 0, 0, type(uint256).max);
        assertEq(lens.pendingProtocolPayment(address(emptyVault)), 0);

        (CuratorVault arrearsVault, LensAprAsset arrearsAsset) = _vault(77);
        _seed(arrearsVault, arrearsAsset, 0, 7, type(uint256).max);
        assertEq(lens.pendingProtocolPayment(address(arrearsVault)), 7);
    }

    function test_NativeAprSubNativeAllowanceFloorsToZero() public {
        (CuratorVault vault, LensAprAsset asset) = _vault(6);
        _seed(vault, asset, 100e6, 0, 1e12 - 1);
        assertEq(lens.pendingProtocolPayment(address(vault)), 0);
    }

    function test_NativeAprUsesConstructorCachedPrecisionAfterMetadataChange() public {
        (CuratorVault vault, LensAprAsset asset) = _vault(6);
        _seed(vault, asset, 100e6, 0, 10e18);
        asset.setDecimals(255);
        assertEq(vault.assetDecimals(), 6);
        assertEq(lens.pendingProtocolPayment(address(vault)), 10e6);
    }

    function test_NativeAprSeventySevenDecimalBoundary() public {
        (CuratorVault vault, LensAprAsset asset) = _vault(77);
        _seed(vault, asset, 1e60, 0, 5);
        assertEq(lens.pendingProtocolPayment(address(vault)), 5e59);
    }

    function test_NativeAprHighDecimalConversionOverflowRevertsBeforeGainCap() public {
        (CuratorVault vault, LensAprAsset asset) = _vault(77);
        _seed(vault, asset, 1, 0, type(uint256).max / 1e59 + 1);
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        lens.pendingProtocolPayment(address(vault));
    }

    function test_NativeAprAboveEighteenDecimalsScalesUp() public {
        (CuratorVault vault, LensAprAsset asset) = _vault(24);
        _seed(vault, asset, 100e24, 0, 10e18);
        assertEq(lens.pendingProtocolPayment(address(vault)), 10e24);
    }

    function test_NativeAprArrearsAdditionAtUint256Boundary() public {
        (CuratorVault vault, LensAprAsset asset) = _vault(18);
        _seed(vault, asset, 1, type(uint256).max - 1, 1);
        assertEq(lens.pendingProtocolPayment(address(vault)), type(uint256).max);
    }

    function test_NativeAprZeroAllowanceDoesNotRecognizeGain() public {
        (CuratorVault vault, LensAprAsset asset) = _vault(6);
        _seed(vault, asset, 100e6, 0, 0);
        assertEq(lens.pendingProtocolPayment(address(vault)), 0);
    }
}
