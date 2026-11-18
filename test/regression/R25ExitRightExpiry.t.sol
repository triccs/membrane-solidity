// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {R40Collateral} from "./R40ZombieSenior.t.sol";

/// @title  R25_ExitRightExpiry
/// @notice INSTANCE REGRESSION for board defect R25 (confirmed by execution
///         2026-10-16), the expiry half. Test specification: board Q86 part H3.
///
///         The defect: a junior exit needs a notice (`requestSwitch`, then
///         `executeSwitch` after `switching_period`). `executeSwitch` ADDED the
///         requested amount to `intentBudget`. That budget never expired and
///         `requestSwitch` checked no balance. One request for any amount, by
///         an account with no shares, gave a standing instant exit for any
///         shares that later reached that account.
///
///         Owner, 2026-11-15: "Every unstake/exit intent expires after 2 days.
///         The Transmuter exit budget with no expiry is a defect."
///
///         The fix (`Transmuter.ExitRight`): one live right per seat, for at
///         most the balance, lowered whenever the balance falls, dead at the
///         request's `expire_time`.
///
///         NOT changed here: what a junior earns during its notice. That half
///         of R25 waits for the owner.
///
///         The REAL Transmuter with the deploy values (14-day notice, 2-day
///         window). The only double is the Collateral registry, which the
///         junior exit path does not read for a decision. Every money
///         assertion is a CDT balance delta.
contract R25ExitRightExpiryTest is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant CAROL = address(0x3333);

    bytes32 internal constant ETH = bytes32("eth");
    uint256 internal constant NOTICE = 14 days;
    uint256 internal constant WINDOW = 2 days;
    uint256 internal constant T0 = 100 days;

    function setUp() public {
        vm.warp(T0);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        MembraneToken paired = new MembraneToken("USDC", "USDC", OWNER);
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(new R40Collateral()),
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
        cdt.mint(BOB, 1e30);
        cdt.mint(CAROL, 1e30);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------
    // helpers
    // -----------------------------------------------------------------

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

    function _enterJunior(address u, uint256 amt) internal {
        (bytes32[] memory as_, bool[] memory js, uint256[] memory vs) = _one(ETH, true, amt);
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        tr.enterVault(u, amt, 0, as_, js, vs, bytes32(0));
        vm.stopPrank();
    }

    function _request(address u, uint256 vt) internal returns (uint256 id) {
        vm.prank(u);
        id = tr.requestSwitch(Transmuter.IntentKind.JuniorExit, abi.encode(ETH, vt, u));
    }

    /// @dev Exit `vt` junior shares for CDT. Returns the CDT received.
    function _exit(address u, uint256 vt) internal returns (uint256 got) {
        (bytes32[] memory as_, bool[] memory js, uint256[] memory vs) = _one(ETH, true, vt);
        uint256 pre = cdt.balanceOf(u);
        vm.prank(u);
        tr.exitVault(u, u, as_, js, vs, Transmuter.WithdrawAs.CDT);
        got = cdt.balanceOf(u) - pre;
    }

    function _expectExitReverts(address u, uint256 vt) internal {
        (bytes32[] memory as_, bool[] memory js, uint256[] memory vs) = _one(ETH, true, vt);
        uint256 pre = cdt.balanceOf(u);
        uint256 shares = tr.userTranches(u, ETH, true);
        vm.prank(u);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.IntentNotCovered.selector, ETH, true, vt));
        tr.exitVault(u, u, as_, js, vs, Transmuter.WithdrawAs.CDT);
        assertEq(cdt.balanceOf(u), pre, "a refused exit pays nothing");
        assertEq(tr.userTranches(u, ETH, true), shares, "a refused exit burns nothing");
    }

    function _budget(address u) internal view returns (uint256) {
        return tr.intentBudget(u, uint8(Transmuter.IntentKind.JuniorExit), ETH, true);
    }

    // -----------------------------------------------------------------
    // H3-1 / H3-8 — the executed budget dies at `expire_time`
    // -----------------------------------------------------------------

    /// @dev N10 direction: a depositor wants a right that outlives its
    ///      window (a free standing exit). A right that died EARLY would
    ///      trap an honest exit. H3-2 below pins the other side.
    function test_R25_ExecutedBudget_ExpiresTwoDaysAfterTheNotice() public {
        _enterJunior(ALICE, 1_000e18);
        uint256 id = _request(ALICE, 1_000e18);
        vm.warp(T0 + NOTICE);
        tr.executeSwitch(id);
        assertEq(_budget(ALICE), 1_000e18, "executed: the right is live");

        vm.warp(T0 + NOTICE + 3 days); // one day past `expire_time`
        _expectExitReverts(ALICE, 1_000e18);
    }

    // -----------------------------------------------------------------
    // H3-2 — an exit inside the window is paid in full
    // -----------------------------------------------------------------

    function test_R25_ExitInsideTheWindow_PaysTheShareValue() public {
        _enterJunior(ALICE, 1_000e18);
        _enterJunior(BOB, 3_000e18);
        uint256 id = _request(ALICE, 1_000e18);
        vm.warp(T0 + NOTICE);
        tr.executeSwitch(id);

        (uint256 supply, uint256 staked) = _tranche();
        uint256 expected = (1_000e18 * staked) / supply;
        vm.warp(T0 + NOTICE + 1 days);
        uint256 got = _exit(ALICE, 1_000e18);
        assertEq(got, expected, "CDT received equals shares x total_staked / supply");
        assertEq(got, 1_000e18, "and that is the deposit");
        assertEq(tr.userTranches(ALICE, ETH, true), 0, "shares burned");
        assertEq(_budget(ALICE), 0, "the right is spent");

        // The last second of the window still works (`<= expire_time`).
        _enterJunior(CAROL, 500e18);
        // A plain number: under via-IR a `block.timestamp` read after a
        // `vm.warp` can be evaluated late.
        uint256 t1 = T0 + NOTICE + 1 days;
        uint256 id2 = _request(CAROL, 500e18);
        vm.warp(t1 + NOTICE);
        tr.executeSwitch(id2);
        vm.warp(t1 + NOTICE + WINDOW);
        assertEq(_exit(CAROL, 500e18), 500e18, "paid at the last second of the window");
    }

    function _tranche() internal view returns (uint256 supply, uint256 staked) {
        (supply, staked) = tr.trancheStates(ETH, true);
    }

    // -----------------------------------------------------------------
    // H3-3 — a request above the balance is refused
    // -----------------------------------------------------------------

    function test_R25_RequestAboveTheBalance_Reverts() public {
        _enterJunior(ALICE, 1_000e18);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InsufficientShares.selector, 1_000e18 + 1, 1_000e18));
        tr.requestSwitch(Transmuter.IntentKind.JuniorExit, abi.encode(ETH, 1_000e18 + 1, ALICE));

        // An account with no shares cannot arm a right at all.
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InsufficientShares.selector, 1e18, 0));
        tr.requestSwitch(Transmuter.IntentKind.JuniorExit, abi.encode(ETH, 1e18, BOB));
    }

    // -----------------------------------------------------------------
    // H3-4 — at every time at most one right is live for a seat
    // -----------------------------------------------------------------

    /// @dev The rolling notice: a request every 2 days would otherwise keep
    ///      some window always open from day 14 on.
    function test_R25_SecondRequestWhileOneIsLive_Reverts() public {
        _enterJunior(ALICE, 1_000e18);
        uint256 idA = _request(ALICE, 500e18);

        // While A is pending.
        vm.warp(T0 + 2 days);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSignature("ExitRightAlreadyLive(bytes32,bool)", ETH, true));
        tr.requestSwitch(Transmuter.IntentKind.JuniorExit, abi.encode(ETH, 500e18, ALICE));

        // While A's executed budget is unexpired.
        vm.warp(T0 + NOTICE);
        tr.executeSwitch(idA);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSignature("ExitRightAlreadyLive(bytes32,bool)", ETH, true));
        tr.requestSwitch(Transmuter.IntentKind.JuniorExit, abi.encode(ETH, 500e18, ALICE));

        // After A's window: a new request is accepted and starts a FULL notice.
        vm.warp(T0 + NOTICE + WINDOW + 1);
        uint256 idB = _request(ALICE, 500e18);
        assertEq(_budget(ALICE), 0, "the dead budget is gone");
        _expectExitReverts(ALICE, 500e18);
        vm.expectRevert(Transmuter.IntentNotReady.selector);
        tr.executeSwitch(idB);
    }

    /// @dev Cancelling frees the seat. The new request waits the full notice.
    function test_R25_CancelFreesTheSeat_NewRequestRestartsTheNotice() public {
        _enterJunior(ALICE, 1_000e18);
        uint256 idA = _request(ALICE, 1_000e18);
        vm.warp(T0 + 13 days);
        vm.prank(ALICE);
        tr.cancelSwitch(idA);
        uint256 idB = _request(ALICE, 1_000e18);
        vm.warp(T0 + NOTICE);
        vm.expectRevert(Transmuter.IntentNotReady.selector);
        tr.executeSwitch(idB);
        vm.warp(T0 + 13 days + NOTICE);
        tr.executeSwitch(idB);
        assertEq(_exit(ALICE, 1_000e18), 1_000e18, "exit after the second, full notice");
    }

    // -----------------------------------------------------------------
    // H3-5 — a right covers only shares held since the request
    // -----------------------------------------------------------------

    /// @dev The R25 PoC shape (R40 review F3). Bob arms a right on a small
    ///      balance. Alice's fresh shares reach Bob the day before. They must
    ///      not leave on Bob's right.
    function test_R25_SharesThatArriveLater_AreNotCovered() public {
        _enterJunior(BOB, 100e18);
        uint256 id = _request(BOB, 100e18);

        vm.warp(T0 + 13 days);
        _enterJunior(ALICE, 1_000_000e18);
        vm.prank(ALICE);
        tr.transferDepositOwnership(ALICE, BOB, ETH, true, 1_000_000e18);

        vm.warp(T0 + NOTICE);
        tr.executeSwitch(id);
        assertEq(_budget(BOB), 100e18, "the right is what Bob held at the request");
        _expectExitReverts(BOB, 1_000_100e18);
        _expectExitReverts(BOB, 100e18 + 1);
        assertEq(_exit(BOB, 100e18), 100e18, "Bob's own 100 leave");
        _expectExitReverts(BOB, 1);
    }

    /// @dev The same shares cannot back two rights. Bob requests, hands the
    ///      shares to Carol, who requests too, and hands them back.
    function test_R25_SharesMovedOut_LowerTheRight_AndDoNotRestoreIt() public {
        _enterJunior(BOB, 100e18);
        uint256 idBob = _request(BOB, 100e18);

        vm.prank(BOB);
        tr.transferDepositOwnership(BOB, CAROL, ETH, true, 100e18);
        uint256 idCarol = _request(CAROL, 100e18);
        vm.prank(CAROL);
        tr.transferDepositOwnership(CAROL, BOB, ETH, true, 100e18);

        vm.warp(T0 + NOTICE);
        tr.executeSwitch(idBob);
        tr.executeSwitch(idCarol);
        assertEq(_budget(BOB), 0, "Bob's right fell to zero when the shares left");
        assertEq(_budget(CAROL), 0, "Carol's right fell to zero when the shares left");
        _expectExitReverts(BOB, 100e18);
    }

    // -----------------------------------------------------------------
    // H3-6 — half inside the window, the rest after it
    // -----------------------------------------------------------------

    function test_R25_HalfInsideTheWindow_RestAfterIt_Reverts() public {
        _enterJunior(ALICE, 1_000e18);
        uint256 id = _request(ALICE, 1_000e18);
        vm.warp(T0 + NOTICE);
        tr.executeSwitch(id);

        assertEq(_exit(ALICE, 500e18), 500e18, "first half inside the window");
        vm.warp(T0 + NOTICE + WINDOW + 1);
        _expectExitReverts(ALICE, 500e18);
    }

    // -----------------------------------------------------------------
    // H3-7 — the kinds whose budget nothing read are refused
    // -----------------------------------------------------------------

    function test_R25_DeadIntentKinds_AreRefused() public {
        _enterJunior(ALICE, 1_000e18);
        vm.startPrank(ALICE);
        vm.expectRevert(Transmuter.UnknownIntentKind.selector);
        tr.requestSwitch(Transmuter.IntentKind.JuniorToSenior, abi.encode(ETH, uint256(1_000e18)));
        vm.expectRevert(Transmuter.UnknownIntentKind.selector);
        tr.requestSwitch(Transmuter.IntentKind.RemoveAsset, abi.encode(ETH, ALICE));
        vm.stopPrank();
    }
}
