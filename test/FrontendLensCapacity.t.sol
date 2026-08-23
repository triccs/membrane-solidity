// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {FrontendLens} from "../contracts/lens/FrontendLens.sol";
import {Collateral} from "../contracts/Collateral.sol";

/// @title  MockCdpCaps
/// @notice Minimal stand-in for `contracts/Cdp.sol`, replicating ONLY the
///         public view surface `getCollateralUtilization` reads (verified
///         against the real signatures: `assetToken` Cdp.sol:387,
///         `supplyCapIndex` Cdp.sol:283, `supplyCaps` Cdp.sol:282 with struct
///         Cdp.sol:214-219). Same shape as `MockCdp` in FrontendLens.t.sol but
///         with a settable `debt_total` — the field the utilization view adds.
///         The auto-generated getters here have the SAME ABI selectors/return
///         shapes as the real Cdp.
contract MockCdpCaps {
    struct SupplyCap {
        bytes32 asset_denom;
        uint256 cap;
        uint256 current;
        uint256 debt_total;
    }

    mapping(bytes32 => address) public assetToken;
    mapping(bytes32 => uint256) public supplyCapIndex; // 1-based; 0 = absent
    SupplyCap[] public supplyCaps;

    function setAssetToken(bytes32 denom, address token) external {
        assetToken[denom] = token;
    }

    function registerSupplyCap(bytes32 denom, uint256 cap, uint256 current, uint256 debtTotal) external {
        supplyCaps.push(SupplyCap({asset_denom: denom, cap: cap, current: current, debt_total: debtTotal}));
        supplyCapIndex[denom] = supplyCaps.length; // 1-based
    }
}

/// @title  MockRegistry
/// @notice Minimal stand-in for `contracts/CuratorRegistry.sol`: the
///         `allVaults` public array (CuratorRegistry.sol:226) plus
///         `allVaultsLength` (CuratorRegistry.sol:650-652). Append-only, like
///         the real registry (`list()` pushes at CuratorRegistry.sol:364; no
///         de-list path exists).
contract MockRegistry {
    address[] public allVaults;

    function list(address vault) external {
        allVaults.push(vault);
    }

    function allVaultsLength() external view returns (uint256) {
        return allVaults.length;
    }
}

/// @title  MockVault
/// @notice Healthy CuratorVault read surface: `totalAssets`
///         (CuratorVault.sol:317), `instantLiquidity` (CuratorVault.sol:580),
///         `bufferBalance` (CuratorVault.sol:588).
contract MockVault {
    uint256 public totalAssets;
    uint256 public instantLiquidity;
    uint256 public bufferBalance;

    constructor(uint256 ta, uint256 il, uint256 bb) {
        totalAssets = ta;
        instantLiquidity = il;
        bufferBalance = bb;
    }
}

/// @title  RevertingVault
/// @notice A vault whose views revert. `mode` selects WHICH read fails, so the
///         all-or-nothing guard is exercised on each of the three hops.
contract RevertingVault {
    error Broken();

    /// 0 = totalAssets reverts, 1 = instantLiquidity reverts, 2 = bufferBalance reverts.
    uint8 public immutable mode;

    constructor(uint8 mode_) {
        mode = mode_;
    }

    function totalAssets() external view returns (uint256) {
        if (mode == 0) revert Broken();
        return 111e18;
    }

    function instantLiquidity() external view returns (uint256) {
        if (mode == 1) revert Broken();
        return 222e18;
    }

    function bufferBalance() external view returns (uint256) {
        if (mode == 2) revert Broken();
        return 333e18;
    }
}

/// @title  FrontendLensCapacityTest
/// @notice Covers the ADDITIVE read surface: per-collateral borrow-utilization
///         inputs and per-vault lender withdrawal capacity.
contract FrontendLensCapacityTest is Test {
    FrontendLens internal lens;
    Collateral internal col;
    MockCdpCaps internal cdp;
    MockRegistry internal registry;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    bytes32 internal constant WETH = bytes32("WETH");
    bytes32 internal constant WBTC = bytes32("WBTC");

    address internal constant WETH_TOKEN = address(0xE711);
    address internal constant WBTC_TOKEN = address(0xB7C0);

    function _params(bytes32 denom, uint256 tempLtv) internal pure returns (Collateral.AssetParams memory p) {
        p.denom = denom;
        p.temp_ltv = tempLtv;
        p.max_threshold_to_delay = 95e16;
        p.oracle_source = address(0xFEED);
        p.enabled = true;
        p.onboarding_window_end = 0;
    }

    /// @dev WETH + WBTC genesis. Both get supply caps (with distinct
    ///      `debt_total`s); a third denom is left cap-less in one test below.
    ///      The Auction is not exercised here, so `address(0)` is passed —
    ///      the same trick LtvDisco.t.sol:231 uses for the unread deps.
    function setUp() public {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](2);
        genesis[0] = _params(WETH, 8e17);
        genesis[1] = _params(WBTC, 7e17);
        col = new Collateral(OWNER, GOV, genesis);

        cdp = new MockCdpCaps();
        cdp.setAssetToken(WETH, WETH_TOKEN);
        cdp.setAssetToken(WBTC, WBTC_TOKEN);
        cdp.registerSupplyCap(WETH, 1_000e18, 250e18, 100e18);
        cdp.registerSupplyCap(WBTC, 500e18, 40e18, 7e18);

        registry = new MockRegistry();
        lens = new FrontendLens(address(col), address(cdp), address(0));
    }

    // -----------------------------------------------------------------
    // getCollateralUtilization — fields match direct supplyCaps reads
    // -----------------------------------------------------------------

    function test_GetCollateralUtilization_MatchesDirectSupplyCapReads() public view {
        FrontendLens.CollateralUtilization[] memory out = lens.getCollateralUtilization();
        assertEq(out.length, 2);

        // Row 0 — WETH (registration order preserved via assetList()).
        assertEq(out[0].denom, WETH);
        assertTrue(out[0].supplyCapRegistered);

        // Every amount must equal the direct read of supplyCaps[idx - 1].
        uint256 idx0 = cdp.supplyCapIndex(WETH);
        assertEq(idx0, 1); // 1-based
        (bytes32 d0, uint256 cap0, uint256 cur0, uint256 debt0) = cdp.supplyCaps(idx0 - 1);
        assertEq(out[0].denom, d0);
        assertEq(out[0].supplyCap, cap0);
        assertEq(out[0].currentSupply, cur0);
        assertEq(out[0].debtTotal, debt0);
        assertEq(out[0].currentSupply, 250e18);
        assertEq(out[0].debtTotal, 100e18); // the field CollateralParams omits
        assertEq(out[0].supplyCap, 1_000e18);

        // Row 1 — WBTC.
        uint256 idx1 = cdp.supplyCapIndex(WBTC);
        (, uint256 cap1, uint256 cur1, uint256 debt1) = cdp.supplyCaps(idx1 - 1);
        assertEq(out[1].denom, WBTC);
        assertEq(out[1].supplyCap, cap1);
        assertEq(out[1].currentSupply, cur1);
        assertEq(out[1].debtTotal, debt1);
        assertEq(out[1].debtTotal, 7e18);
    }

    /// @dev The numerator/denominator contract: the lens divides nothing, so
    ///      the caller's ratio must be reconstructible from the raw fields.
    function test_GetCollateralUtilization_ClientComputesRatio() public view {
        FrontendLens.CollateralUtilization[] memory out = lens.getCollateralUtilization();
        // WETH: 100 borrowed against 250 deposited = 40% (WAD).
        assertEq((out[0].debtTotal * 1e18) / out[0].currentSupply, 4e17);
        // WETH cap headroom: 250 / 1000 = 25%.
        assertEq((out[0].currentSupply * 1e18) / out[0].supplyCap, 25e16);
    }

    /// @dev An asset with no supply-cap row must be distinguishable from one
    ///      whose cap row genuinely reads zero.
    function test_GetCollateralUtilization_UnregisteredCapIsFlagged() public {
        // A basket whose third asset never got a supply-cap row on the CDP.
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](3);
        genesis[0] = _params(WETH, 8e17);
        genesis[1] = _params(WBTC, 7e17);
        genesis[2] = _params(bytes32("WSOL"), 6e17);
        Collateral col3 = new Collateral(OWNER, GOV, genesis);
        FrontendLens lens3 = new FrontendLens(address(col3), address(cdp), address(0));

        FrontendLens.CollateralUtilization[] memory out = lens3.getCollateralUtilization();
        assertEq(out.length, 3);
        assertEq(out[2].denom, bytes32("WSOL"));
        assertEq(cdp.supplyCapIndex(bytes32("WSOL")), 0); // no cap row
        assertFalse(out[2].supplyCapRegistered);
        assertEq(out[2].currentSupply, 0);
        assertEq(out[2].debtTotal, 0);
        assertEq(out[2].supplyCap, 0);
    }

    function test_GetCollateralUtilization_EmptyBasket() public {
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](0);
        Collateral emptyCol = new Collateral(OWNER, GOV, genesis);
        FrontendLens emptyLens = new FrontendLens(address(emptyCol), address(cdp), address(0));

        assertEq(emptyLens.getCollateralUtilization().length, 0);
        assertEq(emptyLens.getCollateralUtilizationRange(0, 10).length, 0);
    }

    // -----------------------------------------------------------------
    // getCollateralUtilizationRange — pagination bounds
    // -----------------------------------------------------------------

    function test_GetCollateralUtilizationRange_Pages() public view {
        FrontendLens.CollateralUtilization[] memory first = lens.getCollateralUtilizationRange(0, 1);
        assertEq(first.length, 1);
        assertEq(first[0].denom, WETH);

        FrontendLens.CollateralUtilization[] memory second = lens.getCollateralUtilizationRange(1, 1);
        assertEq(second.length, 1);
        assertEq(second[0].denom, WBTC);
        assertEq(second[0].debtTotal, 7e18);
    }

    function test_GetCollateralUtilizationRange_CountOverrunsClamps() public view {
        FrontendLens.CollateralUtilization[] memory rest = lens.getCollateralUtilizationRange(1, 100);
        assertEq(rest.length, 1);
        assertEq(rest[0].denom, WBTC);

        FrontendLens.CollateralUtilization[] memory all = lens.getCollateralUtilizationRange(0, type(uint256).max);
        assertEq(all.length, 2);
    }

    function test_GetCollateralUtilizationRange_StartBeyondLengthIsEmpty() public view {
        assertEq(lens.getCollateralUtilizationRange(2, 10).length, 0);
        assertEq(lens.getCollateralUtilizationRange(999, 1).length, 0);
        // Zero count inside bounds ⇒ empty, not a revert.
        assertEq(lens.getCollateralUtilizationRange(0, 0).length, 0);
    }

    // -----------------------------------------------------------------
    // getVaultLiquidity — healthy vaults
    // -----------------------------------------------------------------

    function test_GetVaultLiquidity_MatchesDirectVaultReads() public {
        MockVault a = new MockVault(1_000e18, 300e18, 50e18);
        MockVault b = new MockVault(2_000e18, 10e18, 0);
        registry.list(address(a));
        registry.list(address(b));

        FrontendLens.VaultLiquidity[] memory out = lens.getVaultLiquidity(address(registry));
        assertEq(out.length, 2);

        assertEq(out[0].vault, address(a));
        assertTrue(out[0].ok);
        assertEq(out[0].totalAssets, a.totalAssets());
        assertEq(out[0].instantLiquidity, a.instantLiquidity());
        assertEq(out[0].bufferBalance, a.bufferBalance());

        assertEq(out[1].vault, address(b));
        assertTrue(out[1].ok);
        assertEq(out[1].totalAssets, 2_000e18);
        assertEq(out[1].instantLiquidity, 10e18);
        assertEq(out[1].bufferBalance, 0);
    }

    function test_GetVaultLiquidity_EmptyRegistry() public view {
        assertEq(lens.getVaultLiquidity(address(registry)).length, 0);
        assertEq(lens.getVaultLiquidityRange(address(registry), 0, 10).length, 0);
    }

    // -----------------------------------------------------------------
    // getVaultLiquidityRange — pagination bounds
    // -----------------------------------------------------------------

    function test_GetVaultLiquidityRange_Pages() public {
        MockVault a = new MockVault(1e18, 1e18, 1e18);
        MockVault b = new MockVault(2e18, 2e18, 2e18);
        MockVault c = new MockVault(3e18, 3e18, 3e18);
        registry.list(address(a));
        registry.list(address(b));
        registry.list(address(c));

        FrontendLens.VaultLiquidity[] memory page = lens.getVaultLiquidityRange(address(registry), 1, 1);
        assertEq(page.length, 1);
        assertEq(page[0].vault, address(b));
        assertEq(page[0].totalAssets, 2e18);

        // count overruns end ⇒ clamped.
        FrontendLens.VaultLiquidity[] memory rest = lens.getVaultLiquidityRange(address(registry), 1, 100);
        assertEq(rest.length, 2);
        assertEq(rest[0].vault, address(b));
        assertEq(rest[1].vault, address(c));

        // start past end ⇒ empty.
        assertEq(lens.getVaultLiquidityRange(address(registry), 3, 10).length, 0);
        assertEq(lens.getVaultLiquidityRange(address(registry), type(uint256).max, 1).length, 0);
    }

    // -----------------------------------------------------------------
    // try/catch guard — a reverting vault must not poison the call
    // -----------------------------------------------------------------

    function test_GetVaultLiquidity_RevertingVaultReturnsNotOk() public {
        MockVault good = new MockVault(1_000e18, 300e18, 50e18);
        RevertingVault bad = new RevertingVault(0); // totalAssets reverts
        MockVault good2 = new MockVault(9e18, 8e18, 7e18);
        registry.list(address(good));
        registry.list(address(bad));
        registry.list(address(good2));

        FrontendLens.VaultLiquidity[] memory out = lens.getVaultLiquidity(address(registry));
        assertEq(out.length, 3);

        // The sick vault is reported, not thrown.
        assertEq(out[1].vault, address(bad));
        assertFalse(out[1].ok);
        assertEq(out[1].totalAssets, 0);
        assertEq(out[1].instantLiquidity, 0);
        assertEq(out[1].bufferBalance, 0);

        // Neighbours on both sides are unaffected.
        assertTrue(out[0].ok);
        assertEq(out[0].totalAssets, 1_000e18);
        assertTrue(out[2].ok);
        assertEq(out[2].totalAssets, 9e18);
    }

    /// @dev All-or-nothing: a revert on ANY of the three hops zeroes the whole
    ///      row, so a partial read can never be mistaken for a real one.
    function test_GetVaultLiquidity_PartialRevertIsAllOrNothing() public {
        RevertingVault mid = new RevertingVault(1); // instantLiquidity reverts
        RevertingVault last = new RevertingVault(2); // bufferBalance reverts
        registry.list(address(mid));
        registry.list(address(last));

        FrontendLens.VaultLiquidity[] memory out = lens.getVaultLiquidity(address(registry));
        assertEq(out.length, 2);

        assertFalse(out[0].ok);
        assertEq(out[0].totalAssets, 0); // NOT the 111e18 the first hop returned
        assertEq(out[0].instantLiquidity, 0);
        assertEq(out[0].bufferBalance, 0);

        assertFalse(out[1].ok);
        assertEq(out[1].totalAssets, 0);
        assertEq(out[1].instantLiquidity, 0); // NOT the 222e18 the second hop returned
        assertEq(out[1].bufferBalance, 0);
    }

    /// @dev An EOA / code-less address must come back `ok == false` rather than
    ///      bubbling: a call to it succeeds with empty returndata and the ABI
    ///      decode of that would revert OUTSIDE the catch, hence the explicit
    ///      code-length pre-check in `_vaultLiquidityFor`.
    function test_GetVaultLiquidity_NonVaultAddressIsNotOk() public {
        registry.list(address(0xDEAD));

        FrontendLens.VaultLiquidity[] memory out = lens.getVaultLiquidity(address(registry));
        assertEq(out.length, 1);
        assertEq(out[0].vault, address(0xDEAD));
        assertFalse(out[0].ok);
    }

    // -----------------------------------------------------------------
    // getVaultLiquidityFor — explicit vault set (no registry walk)
    // -----------------------------------------------------------------

    function test_GetVaultLiquidityFor_ExplicitSet() public {
        MockVault a = new MockVault(1_000e18, 300e18, 50e18);
        RevertingVault bad = new RevertingVault(0);

        address[] memory vaults = new address[](2);
        vaults[0] = address(a);
        vaults[1] = address(bad);

        FrontendLens.VaultLiquidity[] memory out = lens.getVaultLiquidityFor(vaults);
        assertEq(out.length, 2);
        assertTrue(out[0].ok);
        assertEq(out[0].instantLiquidity, 300e18);
        assertFalse(out[1].ok);

        assertEq(lens.getVaultLiquidityFor(new address[](0)).length, 0);
    }
}
