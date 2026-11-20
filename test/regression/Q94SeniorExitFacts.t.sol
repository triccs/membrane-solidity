// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {Collateral, IDiscoOracle} from "../../contracts/Collateral.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {V3PoolSelector} from "../../contracts/lib/V3PoolSelector.sol";

/// @dev The Disco LTV reading that the real `Collateral` asks for. External to
///      the exit path under test.
contract Q94DiscoLtv is IDiscoOracle {
    function queryAverageLTV(bytes32) external pure returns (uint256) {
        return 5e17;
    }
}

/// @title  Q94_SeniorExitFacts
/// @notice VERIFICATION ONLY. No contract behaviour is changed by this file.
///         Owner, 2026-11-19: "I'd say we remove any senior unstaking. The
///         junior stays because seniors rely on the capital ahead of them to
///         determine their own risk."
///
///         These tests pin what a SENIOR exit needs today, on the REAL
///         Transmuter and the REAL Collateral registry:
///           (a) after an asset's onboarding window: nothing. No request, no
///               wait.
///           (b) during the onboarding window (90 days from listing): no exit
///               is possible at all, with or without a request.
///           (c) the `SeniorOnboardingExit` request can be filed and executed,
///               but no exit ever reads its budget. It is a dead request kind.
///         The junior notice is shown once for contrast.
///         Every money assertion is a CDT balance delta.
contract Q94SeniorExitFactsTest is Test {
    Transmuter internal tr;
    Collateral internal collateral;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant DISCO = address(0xD15C0);
    address internal constant ALICE = address(0x1111);

    bytes32 internal constant OLD = bytes32("eth"); // genesis asset: never in onboarding
    bytes32 internal constant NEW = bytes32("new"); // listed through the Disco: 90-day window
    uint256 internal constant NOTICE = 14 days;
    uint256 internal constant WINDOW = 2 days;
    uint256 internal constant T0 = 100 days;
    uint256 internal constant STAKE = 1_000e18;

    function setUp() public {
        vm.warp(T0);
        Collateral.AssetParams[] memory genesis = new Collateral.AssetParams[](1);
        genesis[0].denom = OLD;
        genesis[0].temp_ltv = 5e17;
        genesis[0].max_threshold_to_delay = 1e16;
        genesis[0].oracle_source = address(0xFEED);
        genesis[0].enabled = true;
        collateral = new Collateral(OWNER, GOV, genesis);
        address discoLtv = address(new Q94DiscoLtv());
        vm.prank(OWNER);
        collateral.initialize(discoLtv, DISCO);

        // The autonomous listing path: only the Disco may call it, and it
        // stamps the 90-day window.
        V3PoolSelector.Route memory route;
        vm.prank(DISCO);
        collateral.maybeOnboard(NEW, route, 3e17, uint64(T0 + 90 days));
        assertFalse(collateral.isAssetInOnboarding(OLD), "fixture: genesis asset is not in onboarding");
        assertTrue(collateral.isAssetInOnboarding(NEW), "fixture: the new asset is in onboarding");

        cdt = new MembraneToken("CDT", "CDT", OWNER);
        MembraneToken paired = new MembraneToken("USDC", "USDC", OWNER);
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: address(0xCDD),
            collateral_contract: address(collateral),
            acquisition_contract: address(0),
            revenue_distributor: address(0xFEE),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 0,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 0,
            max_management_fee: 1e17,
            switching_period: uint64(NOTICE),
            switching_execution_window: uint64(WINDOW)
        });
        tr = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(ALICE, 1e30);
        vm.stopPrank();
    }

    function _one(bytes32 a, bool j, uint256 v)
        internal
        pure
        returns (bytes32[] memory as_, bool[] memory js, uint256[] memory vs)
    {
        as_ = new bytes32[](1);
        js = new bool[](1);
        vs = new uint256[](1);
        as_[0] = a;
        js[0] = j;
        vs[0] = v;
    }

    function _enter(bytes32 asset, bool junior) internal {
        (bytes32[] memory as_, bool[] memory js, uint256[] memory vs) = _one(asset, junior, STAKE);
        vm.startPrank(ALICE);
        cdt.approve(address(tr), STAKE);
        tr.enterVault(ALICE, STAKE, 0, as_, js, vs, bytes32(0));
        vm.stopPrank();
    }

    function _exit(bytes32 asset, bool junior, uint256 vt) internal returns (uint256 got) {
        (bytes32[] memory as_, bool[] memory js, uint256[] memory vs) = _one(asset, junior, vt);
        uint256 pre = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        tr.exitVault(ALICE, ALICE, as_, js, vs, Transmuter.WithdrawAs.CDT);
        got = cdt.balanceOf(ALICE) - pre;
    }

    function _expectExitReverts(bytes32 asset, bool junior, uint256 vt, bytes memory err) internal {
        (bytes32[] memory as_, bool[] memory js, uint256[] memory vs) = _one(asset, junior, vt);
        uint256 pre = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        vm.expectRevert(err);
        tr.exitVault(ALICE, ALICE, as_, js, vs, Transmuter.WithdrawAs.CDT);
        assertEq(cdt.balanceOf(ALICE), pre, "a refused exit pays nothing");
    }

    function _seniorBudget(bytes32 asset) internal view returns (uint256) {
        return tr.intentBudget(ALICE, uint8(Transmuter.IntentKind.SeniorOnboardingExit), asset, false);
    }

    // (a) ---------------------------------------------------------------

    /// After onboarding a senior leaves in the block it entered. No request.
    function test_a_seniorExit_afterOnboarding_needsNoRequestAndNoWait() public {
        _enter(OLD, false);
        uint256 vt = tr.userTranches(ALICE, OLD, false);
        assertGt(vt, 0, "senior shares minted");
        uint256 got = _exit(OLD, false, vt);
        assertEq(got, STAKE, "the whole stake came back, in the same block");
        assertEq(tr.userTranches(ALICE, OLD, false), 0, "no shares left");
    }

    /// Contrast: the junior on the same asset is refused without its notice.
    function test_a_contrast_juniorExit_afterOnboarding_needsTheNotice() public {
        _enter(OLD, true);
        uint256 vt = tr.userTranches(ALICE, OLD, true);
        _expectExitReverts(OLD, true, vt, abi.encodeWithSelector(Transmuter.IntentNotCovered.selector, OLD, true, vt));
    }

    // (b) ---------------------------------------------------------------

    /// During onboarding a senior cannot leave. Not without a request.
    function test_b_seniorExit_duringOnboarding_isRefused_withoutARequest() public {
        _enter(NEW, false);
        uint256 vt = tr.userTranches(ALICE, NEW, false);
        _expectExitReverts(NEW, false, vt, abi.encodeWithSelector(Transmuter.AssetInOnboarding.selector, NEW));
    }

    /// During onboarding a senior cannot leave. Not with a request that was
    /// filed, waited out (14 days) and executed inside its 2-day window.
    function test_b_seniorExit_duringOnboarding_isRefused_evenWithAnExecutedRequest() public {
        _enter(NEW, false);
        uint256 vt = tr.userTranches(ALICE, NEW, false);
        vm.prank(ALICE);
        uint256 id = tr.requestSwitch(Transmuter.IntentKind.SeniorOnboardingExit, abi.encode(NEW, vt, ALICE));
        vm.warp(T0 + NOTICE);
        tr.executeSwitch(id);
        assertEq(_seniorBudget(NEW), vt, "the request was executed and a budget exists");
        assertTrue(collateral.isAssetInOnboarding(NEW), "still inside the 90-day window");

        _expectExitReverts(NEW, false, vt, abi.encodeWithSelector(Transmuter.AssetInOnboarding.selector, NEW));
        assertEq(_seniorBudget(NEW), vt, "the budget was not read");
    }

    // (c) ---------------------------------------------------------------

    /// When the 90 days end the senior leaves with no request. A request made
    /// during onboarding gave nothing: the exit does not read its budget.
    function test_c_seniorOnboardingExitRequest_neverGatesAnExit() public {
        _enter(NEW, false);
        uint256 vt = tr.userTranches(ALICE, NEW, false);

        // Day 90 exactly: the window is over (`block.timestamp < end` is false).
        vm.warp(T0 + 90 days);
        assertFalse(collateral.isAssetInOnboarding(NEW), "the window is over");

        // A request can still be filed and executed after onboarding.
        vm.prank(ALICE);
        uint256 id = tr.requestSwitch(Transmuter.IntentKind.SeniorOnboardingExit, abi.encode(NEW, vt / 2, ALICE));
        vm.warp(T0 + 90 days + NOTICE);
        tr.executeSwitch(id);
        assertEq(_seniorBudget(NEW), vt / 2, "budget for half the shares");

        // The senior exits ALL its shares. The budget covers only half. The
        // exit is not refused, so the budget is not what permits it.
        uint256 got = _exit(NEW, false, vt);
        assertEq(got, STAKE, "the whole stake came back, twice what the budget covered");
        // R25 lowers every exit right to the balance that is left (here 0).
        assertEq(_seniorBudget(NEW), 0, "the leftover budget is cleared with the balance");
    }

    /// The last second of the window is still locked, and the next second is free.
    function test_c_boundary_lastSecondLocked_nextSecondFree() public {
        _enter(NEW, false);
        uint256 vt = tr.userTranches(ALICE, NEW, false);
        vm.warp(T0 + 90 days - 1);
        _expectExitReverts(NEW, false, vt, abi.encodeWithSelector(Transmuter.AssetInOnboarding.selector, NEW));
        vm.warp(T0 + 90 days);
        assertEq(_exit(NEW, false, vt), STAKE, "free at the window end");
    }
}
