// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {LqProfileRegistry, ILqPot} from "../../contracts/LqProfileRegistry.sol";

/// @notice Settable external escrow pot (the W6 F1 backing view).
contract ExtMockPot is ILqPot {
    uint256 public bal;

    function set(uint256 v) external {
        bal = v;
    }

    function usableCdt() external view returns (uint256) {
        return bal;
    }
}

/// @title  LqExternalHandler
/// @notice Drives the registry in W6 F1 EXTERNAL-POT mode: an external pot is
///         wired (so `_potUsable` reads `usableCdt × 80%` and `_consumeProfile`
///         takes the `extPotDrawn` branch with NO internal-pot decrement), and
///         the aggregate virtual seed (`seedVirtual`) is exercised alongside
///         liquidation events. Proves never-overstate + generalised conservation
///         hold when the real CDT lives outside the registry (in the transmuter).
contract LqExternalHandler is Test {
    LqProfileRegistry public reg;
    ExtMockPot public pot;

    bytes32[3] public ASSETS = [bytes32("BTC"), bytes32("ETH"), bytes32("SOL")];
    uint256[3] public TIERS = [uint256(1), 2, 3];

    constructor(LqProfileRegistry reg_, ExtMockPot pot_) {
        reg = reg_;
        pot = pot_;
    }

    function _asset(uint256 s) internal view returns (bytes32) {
        return ASSETS[s % 3];
    }

    function _tier(uint256 s) internal view returns (uint256) {
        return TIERS[s % 3];
    }

    // The external pot's live usable balance (swap-drainable).
    function setPot(uint256 v) external {
        pot.set(bound(v, 0, 1e27));
    }

    // Positive election on a slot's aggregate virtual seed.
    function seedUp(uint256 aSeed, uint256 tSeed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        try reg.seedVirtual(_asset(aSeed), _tier(tSeed), int256(amount)) {} catch {}
    }

    // Retraction on a slot's aggregate virtual seed.
    function seedDown(uint256 aSeed, uint256 tSeed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        try reg.seedVirtual(_asset(aSeed), _tier(tSeed), -int256(amount)) {} catch {}
    }

    function liqEvent(uint256 aSeed, uint256 tSeed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        try reg.liquidationEvent(_asset(aSeed), _tier(tSeed), amount) {} catch {}
    }

    function seedNative(uint256 aSeed, uint256 tSeed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        try reg.seedNative(_asset(aSeed), _tier(tSeed), amount) {} catch {}
    }
}

/// @title  External-pot (F1) invariants
/// @notice The never-overstate seam and generalised conservation MUST hold when
///         the registry runs in external-pot mode (real CDT held by the
///         transmuter, moved by `drawForLiquidation`). Complements the standalone
///         internal-pot suite (LqProfileRegistryInvariants.t.sol).
contract LqProfileRegistryExternalInvariantsTest is StdInvariant, Test {
    LqProfileRegistry internal reg;
    ExtMockPot internal pot;
    LqExternalHandler internal handler;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);

    bytes32[3] internal ASSETS = [bytes32("BTC"), bytes32("ETH"), bytes32("SOL")];
    uint256[3] internal TIERS = [uint256(1), 2, 3];

    function setUp() public {
        reg = new LqProfileRegistry(OWNER, GOV);
        pot = new ExtMockPot();
        handler = new LqExternalHandler(reg, pot);
        vm.startPrank(OWNER);
        reg.initialize(address(pot)); // F1 external-pot mode
        reg.setLiquidator(address(handler));
        reg.setVirtualSeeder(address(handler));
        vm.stopPrank();
        targetContract(address(handler));
    }

    /// @notice Headline: belief never exceeds true committed depth, even as the
    ///         aggregate seed is set directly (bypassing product/sum decay).
    function invariant_ext_never_overstate_depth() public view {
        for (uint256 i = 0; i < 3; ++i) {
            for (uint256 j = 0; j < 3; ++j) {
                assertLe(reg.beliefOf(ASSETS[i], TIERS[j]), reg.trueContribOf(ASSETS[i], TIERS[j]));
            }
        }
    }

    /// @notice Generalised conservation with external draws.
    function invariant_ext_conservation() public view {
        assertEq(reg.cdtFilled(), reg.physConsumed() + reg.potDrawn() + reg.extPotDrawn());
    }

    /// @notice The internal pot is never touched in external mode.
    function invariant_ext_internalPotUntouched() public view {
        assertEq(reg.pot(), 0);
        assertEq(reg.potDrawn(), 0);
        assertEq(reg.potFunded(), 0);
    }

    /// @notice slotProfileTotal never exceeds Σ active principals (profile seam).
    function invariant_ext_profile_seam_no_overstate() public view {
        for (uint256 i = 0; i < 3; ++i) {
            for (uint256 j = 0; j < 3; ++j) {
                uint256 sigmaActive = reg.trueContribOf(ASSETS[i], TIERS[j]) - reg.nativeTotalOf(ASSETS[i], TIERS[j]);
                assertLe(reg.slotProfileTotalOf(ASSETS[i], TIERS[j]), sigmaActive);
            }
        }
    }
}
