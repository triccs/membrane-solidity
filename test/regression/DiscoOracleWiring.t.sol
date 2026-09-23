// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Collateral, IDiscoOracle} from "../../contracts/Collateral.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";

/// @dev Configurable IDiscoOracle stand-in for the wiring regression.
contract WiringDiscoStub is IDiscoOracle {
    mapping(bytes32 => uint256) public ltvs;

    function setLtv(bytes32 asset, uint256 v) external {
        ltvs[asset] = v;
    }

    function queryAverageLTV(bytes32 asset) external view returns (uint256) {
        return ltvs[asset];
    }
}

/// @notice Regression for the DeployFullSystem LTV-wiring defect.
///
///         `script/DeployFullSystem.s.sol` shipped
///         `collateral.initialize(address(0), address(disco))` — it nulled
///         the `discoOracle_` param while wiring the LtvDisco as
///         `ltvDiscoContract_`. `Collateral.currentMaxLTV` then short-circuits
///         `if (address(discoOracle) == address(0)) return p.temp_ltv;` and
///         `discoOracle.queryAverageLTV` is UNREACHABLE — dynamic LTV is dead
///         for every autonomous asset, and (because `initialize` is one-shot +
///         onlyOwner and the owner renounces) unfixable post-launch.
///
///         These tests pin the CONTRACT-LEVEL behavior the deploy must honor:
///         with the oracle nulled, `currentMaxLTV` is inert to Disco; with it
///         wired, `currentMaxLTV` tracks Disco on every read. The deploy-script
///         instance regression is the `_assertConformance` require, exercised
///         by CI's deploy-conformance sim.
contract DiscoOracleWiringTest is Test {
    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    bytes32 internal constant WETH = bytes32("WETH");
    // 80% — matches DeployFullSystem `WETH_MAX_LTV` (temp_ltv for the genesis
    // asset). Below MAX_LTV_HARD_CAP (90%) so it is never clamped.
    uint256 internal constant TEMP_LTV = 8e17;

    function _genesis() internal pure returns (Collateral.AssetParams[] memory g) {
        g = new Collateral.AssetParams[](1);
        g[0].denom = WETH;
        g[0].temp_ltv = TEMP_LTV;
        g[0].max_threshold_to_delay = 95e16;
        g[0].oracle_source = address(0xFEED);
        g[0].enabled = true;
        g[0].onboarding_window_end = 0; // genesis: LTV read from Disco day one
    }

    /// @dev The MIS-WIRE the deploy shipped: `discoOracle_ == address(0)`.
    ///      `currentMaxLTV` is glued to `temp_ltv` and never reads Disco —
    ///      dynamic LTV is DEAD regardless of what Disco reports.
    function test_miswire_discoOracle_null_pins_currentMaxLTV_to_temp_ltv() public {
        Collateral col = new Collateral(OWNER, GOV, _genesis());
        WiringDiscoStub d = new WiringDiscoStub();
        vm.prank(OWNER);
        col.initialize(address(0), address(d)); // <-- the defect (discoOracle nulled)

        // Disco reports 90% for this genesis (post-window) asset...
        d.setLtv(WETH, 9e17);
        // ...but with the oracle nulled currentMaxLTV stays pinned to temp_ltv.
        assertEq(col.currentMaxLTV(WETH), TEMP_LTV, "mis-wire: dynamic LTV dead, pinned to temp_ltv");

        // Prove it is INERT to Disco state: drop Disco to 30% — still temp_ltv.
        d.setLtv(WETH, 3e17);
        assertEq(col.currentMaxLTV(WETH), TEMP_LTV, "mis-wire: currentMaxLTV never tracks Disco");
    }

    /// @dev The FIX: `discoOracle_ == disco` (the corrected DeployFullSystem
    ///      wiring). `currentMaxLTV` now tracks Disco on every read, with a
    ///      safe temp_ltv fallback when Disco is unavailable (returns 0).
    function test_fixed_discoOracle_wired_currentMaxLTV_tracks_disco() public {
        Collateral col = new Collateral(OWNER, GOV, _genesis());
        WiringDiscoStub d = new WiringDiscoStub();
        vm.prank(OWNER);
        col.initialize(address(d), address(d)); // <-- corrected wiring

        // OWNER RULING 2026-09-22 (LTV change cap): what "tracks Disco on every
        // read" now means is `targetMaxLTV` — the wiring property this
        // regression exists to pin. The LIVE `currentMaxLTV` deliberately does
        // NOT jump; it glides toward the target at 5 pp / 14 d. A mis-wired
        // oracle would still show up here, because the target would be stuck
        // at `temp_ltv` regardless of what Disco reports.
        d.setLtv(WETH, 9e17);
        assertEq(col.targetMaxLTV(WETH), 9e17, "fixed: targetMaxLTV tracks Disco (90%)");

        d.setLtv(WETH, 3e17);
        assertEq(col.targetMaxLTV(WETH), 3e17, "fixed: targetMaxLTV tracks Disco (30%)");

        // Disco unavailable (0) → conservative fallback to temp_ltv.
        d.setLtv(WETH, 0);
        assertEq(col.targetMaxLTV(WETH), TEMP_LTV, "fixed: 0 read falls back to temp_ltv");

        // And the live line actually follows the target when cranked, which is
        // the other half of "wired": a dead oracle would never move it.
        d.setLtv(WETH, 9e17);
        // A move can only ARM at a window boundary, so the first poke has to
        // land after the seed window; the second window then delivers it.
        skip(MembraneConstants.LTV_GLIDE_PERIOD_S);
        col.pokeLtv(WETH);
        skip(MembraneConstants.LTV_GLIDE_PERIOD_S);
        assertGt(col.currentMaxLTV(WETH), TEMP_LTV, "live line follows a wired oracle");
    }
}
