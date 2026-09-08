// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {LtvDisco} from "../../contracts/LtvDisco.sol";
import {Collateral} from "../../contracts/Collateral.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";
import {MockV3Pool, MockV3Factory} from "../Stream1/mocks/MockV3.sol";

// =====================================================================
// Minimal mocks — kept inline (token) or imported from the stable
// Stream-1 mock library (V3 factory/pool) so the regression suite is
// hermetic against fixture refactors in the rest of the test tree.
// =====================================================================

/// @notice Plain ERC20 stub — passes the fee-on-transfer probe (BA-2).
contract Bug09MockERC20 is IERC20 {
    function totalSupply() external pure returns (uint256) { return 0; }
    function balanceOf(address) external pure returns (uint256) { return 0; }
    function transfer(address, uint256) external pure returns (bool) { return true; }
    function allowance(address, address) external pure returns (uint256) { return 0; }
    function approve(address, uint256) external pure returns (bool) { return true; }
    function transferFrom(address, address, uint256) external pure returns (bool) { return true; }
    function decimals() external pure returns (uint8) { return 18; }
}

/// @notice Oracle stand-in that REJECTS every route push — the failure leg the
///         old swallow-all `catch {}` silently hid.
contract Bug09RevertingOracle {
    function setRouteOracle(bytes32, V3PoolSelector.Route[] calldata, uint32) external pure {
        revert("oracle down");
    }
}

/// @notice Oracle stand-in that records pushes — the happy-path control.
contract Bug09RecordingOracle {
    uint256 public pushes;

    function setRouteOracle(bytes32, V3PoolSelector.Route[] calldata, uint32) external {
        pushes++;
    }
}

/// @title  Bug09_BootstrapHalfOnboardSwallowedOracle
/// @notice Regression for the `_bootstrapAsset` HALF-ONBOARD bug
///         (docs/AUTONOMOUS-ADAPTER-WIRING-DESIGN.md ruling R4).
///
///         The old STEP BA-6 wrapped the oracle route push in a swallow-all
///         `try IOracleForDisco(oracleContract).setRouteOracle(...) {} catch {}`
///         (pre-fix LtvDisco.sol:3216). Two failure legs produced an asset with
///         `assetBootstrapped = true`, registered on `Collateral` (borrowable),
///         but NO price route and NO retry path — the guard blocks re-bootstrap
///         and `setRouteOracle` is disco-only:
///           (a) route enumeration ran (`v3Factory != 0`) and the oracle push
///               REVERTED — the catch swallowed it;
///           (b) route enumeration ran and found NO selectable route — the
///               push was skipped entirely, same half-onboarded end state.
///
///         The fix (R4) makes the oracle push ATOMIC with the bootstrap: when
///         BOTH `oracleContract` and `v3Factory` are wired (a PRODUCTION
///         bootstrap — enumeration is the route source), a missing route or a
///         failed push reverts `BootstrapOracleRouteFailed(asset)` and the
///         whole onboard rolls back; the asset retries permissionlessly once a
///         pool exists. `v3Factory == 0` deployments (route VOTING supplies
///         routes out-of-band via `_syncRouteToOracle` / `oracleSyncDiverged`)
///         and `oracleContract == 0` harnesses keep the permissive path.
///
///         BUG CLASS: cross-organ call wrapped in a swallow-all `catch {}`
///         letting a multi-step state transition half-complete. Class detector:
///         scripts/check-swallowed-catch.sh (empty-catch sweep + allowlist).
///
///         Rust commit hash: not a Rust bug — PORT-ONLY surface (autonomous
///         onboarding has no membrane-core counterpart); found during the
///         adapter-wiring design pass, 2026-08-23.
contract Bug09_BootstrapHalfOnboardSwallowedOracle is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant QUOTE = address(0xC0DE);

    IERC20 internal mbrn;
    IERC20 internal cdt;

    function setUp() public {
        mbrn = IERC20(address(new Bug09MockERC20()));
        cdt = IERC20(address(new Bug09MockERC20()));
    }

    /// @dev Deploy a Disco+Collateral pair with `v3Factory` AND an oracle wired
    ///      — the PRODUCTION bootstrap shape R4 binds.
    function _trio(address oracleAddr, address factoryAddr)
        internal
        returns (LtvDisco disco, Collateral col)
    {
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
        vm.prank(OWNER);
        col.initialize(address(0), address(disco));
        address[] memory quotes = new address[](1);
        quotes[0] = QUOTE;
        vm.prank(OWNER);
        disco.initialize(
            address(0), address(0), address(0), address(col),
            address(0), address(0), oracleAddr, address(0), quotes,
            address(0), factoryAddr, address(0)
        );
    }

    /// @dev Wire a 1-hop asset/QUOTE pool into `factory` so enumeration
    ///      selects it (default MockV3Pool observe succeeds ⇒ history probe
    ///      passes).
    function _wirePool(MockV3Factory factory, address asset) internal returns (MockV3Pool pool) {
        pool = new MockV3Pool(asset, QUOTE, 1);
        factory.setPool(asset, QUOTE, 500, address(pool));
    }

    // -----------------------------------------------------------------
    // Failure leg (a): the oracle push reverts. Old code swallowed it and
    // finished the bootstrap half-onboarded; fixed code aborts atomically.
    // -----------------------------------------------------------------
    function test_OraclePushReverts_BootstrapRevertsAtomically() public {
        MockV3Factory factory = new MockV3Factory();
        (LtvDisco disco, Collateral col) = _trio(address(new Bug09RevertingOracle()), address(factory));

        Bug09MockERC20 token = new Bug09MockERC20();
        bytes32 asset = bytes32(uint256(uint160(address(token))));
        _wirePool(factory, address(token));

        vm.expectRevert(abi.encodeWithSelector(LtvDisco.BootstrapOracleRouteFailed.selector, asset));
        disco.bootstrapAssetIfNeeded(asset);

        // The half-onboard symptom must NOT exist: nothing bootstrapped,
        // nothing registered on Collateral (so nothing is borrowable against
        // a priceless asset), and the permissionless retry path stays open.
        assertFalse(disco.assetBootstrapped(asset), "assetBootstrapped must roll back");
        assertFalse(col.assetExists(asset), "Collateral must not register the asset");
    }

    // -----------------------------------------------------------------
    // Failure leg (b): enumeration finds NO selectable route while
    // v3Factory is wired. Old code skipped the push and completed the
    // bootstrap routeless; fixed code aborts atomically.
    // -----------------------------------------------------------------
    function test_NoSelectableRoute_BootstrapRevertsAtomically() public {
        MockV3Factory factory = new MockV3Factory(); // no pools wired
        (LtvDisco disco, Collateral col) = _trio(address(new Bug09RecordingOracle()), address(factory));

        Bug09MockERC20 token = new Bug09MockERC20();
        bytes32 asset = bytes32(uint256(uint160(address(token))));

        vm.expectRevert(abi.encodeWithSelector(LtvDisco.BootstrapOracleRouteFailed.selector, asset));
        disco.bootstrapAssetIfNeeded(asset);

        assertFalse(disco.assetBootstrapped(asset), "assetBootstrapped must roll back");
        assertFalse(col.assetExists(asset), "Collateral must not register the asset");
    }

    // -----------------------------------------------------------------
    // Control: with a selectable route AND a working oracle, the fixed
    // path still completes a full onboard (the fix must not overshoot).
    // -----------------------------------------------------------------
    function test_Control_RoutePushSucceeds_BootstrapCompletes() public {
        MockV3Factory factory = new MockV3Factory();
        Bug09RecordingOracle oracle = new Bug09RecordingOracle();
        (LtvDisco disco, Collateral col) = _trio(address(oracle), address(factory));

        Bug09MockERC20 token = new Bug09MockERC20();
        bytes32 asset = bytes32(uint256(uint160(address(token))));
        _wirePool(factory, address(token));

        disco.bootstrapAssetIfNeeded(asset);

        assertTrue(disco.assetBootstrapped(asset), "bootstrap completes");
        assertTrue(col.assetExists(asset), "Collateral registered");
        assertEq(oracle.pushes(), 1, "exactly one route push landed");
    }
}
