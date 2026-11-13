// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAvoidanceRateSource} from "../contracts/interfaces/IAvoidanceRateSource.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {RealWiringFixture} from "./RealWiringFixture.sol";

/// @notice A settable avoidance-rate source for the Q85 suites.
/// @dev    It INHERITS `IAvoidanceRateSource`, so the compiler rejects any
///         selector drift from the interface the Cdp calls. In production the
///         source is `CuratorRegistry`; the Cdp-to-real-registry seam is
///         exercised in `test/CdpAvoidanceRateIntegration.t.sol`
///         (`test_Q85_RealRegistry_*`), so this double is never the only
///         implementer on the path (validation §7.2).
contract Q85RateSource is IAvoidanceRateSource {
    uint256 internal _rate;
    bool internal _discovered = true;
    bool public down;

    function setRate(uint256 r) external {
        _rate = r;
    }

    function setDiscovered(bool v) external {
        _discovered = v;
    }

    function setDown(bool v) external {
        down = v;
    }

    function avoidanceRate() external view override returns (uint256) {
        require(!down, "avoidance source down");
        return _rate;
    }

    function avoidanceRateDiscovered() external view override returns (bool) {
        require(!down, "avoidance source down");
        return _discovered;
    }
}

/// @notice Shared helpers for the Q85 suites, on the REAL wiring fixture
///         (real Cdp, Debt, Collateral, RevenueDistributor, Transmuter,
///         LiquidationEngine, Auction, LtvDisco, CDT). Only entrypoints that
///         exist both before and after Q85 are used here.
abstract contract Q85Fixture is RealWiringFixture {
    Q85RateSource internal src;

    uint256 internal constant YEAR = 365 days;

    /// @dev `Debt.mintBorrow` allows 10 % of the outstanding CDT per daily
    ///      window (unlimited only in the genesis window). Seed a large
    ///      position in the genesis window so later draws in these suites
    ///      are never stopped by the quota, which is not what they test.
    uint256 internal constant DEPTH = 1_000_000e18;
    uint256 internal whalePid;

    function setUp() public virtual override {
        super.setUp();
        whalePid = _open(BOB, 800e18); // 800 WETH @ $2000, 80 % LTV
        _draw(BOB, whalePid, DEPTH);
    }

    function _wireSource(uint256 rate) internal {
        src = new Q85RateSource();
        src.setRate(rate);
        vm.prank(OWNER);
        cdp.setAvoidanceRateSource(address(src));
    }

    /// @dev `cdp.adjustment_speed` through the real 14 d + 2 d timelock.
    function _setSpeed(uint256 k) internal {
        bytes32 field = bytes32("cdp.adjustment_speed");
        vm.prank(OWNER);
        cdp.requestConfigChange(field, abi.encode(k));
        skip(MembraneConstants.DEFAULT_TIMELOCK_REQUEST_S + 1);
        cdp.executeConfigChange(field);
    }

    function _open(address who, uint256 wethAmt) internal returns (uint256 pid) {
        vm.prank(who);
        pid = cdp.deposit(0, who, _funds(WETH, wethAmt));
    }

    function _draw(address who, uint256 pid, uint256 amount) internal {
        vm.prank(who);
        cdp.increaseDebt(pid, WETH, amount);
    }

    function _ids(uint256 pid) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = pid;
    }

    function _accrue(address who, uint256 pid) internal {
        cdp.accrue(who, _ids(pid));
    }

    function _pending(uint256 pid) internal view returns (uint256 pending) {
        (,, pending,,,) = cdp.position(pid);
    }

    function _segments(uint256 pid) internal view returns (uint256 n) {
        (,,,,, n) = cdp.position(pid);
    }
}
