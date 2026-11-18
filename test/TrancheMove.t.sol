// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {SacrificeLedger} from "../contracts/SacrificeLedger.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";
import {ICollateral} from "../contracts/interfaces/IPhaseD.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";
import {TrancheVault} from "../contracts/vaults/TrancheVault.sol";
import {MockPoints} from "./Transmuter.t.sol";
import {MockRegistry, MockToken} from "./TrancheVault.t.sol";

/// @notice Collateral stub: every asset valid except the global-senior key
///         (production Collateral refuses to register it); onboarding toggled
///         per asset.
contract TMCollateral is ICollateral {
    mapping(bytes32 => bool) public onboarding;

    function setOnboarding(bytes32 a, bool on) external {
        onboarding[a] = on;
    }

    function requireWithdrawAllowed(bytes32 a) external view {
        require(a != MembraneConstants.GLOBAL_SENIOR_KEY, "not registered");
        require(!onboarding[a], "asset in onboarding");
    }

    function requireBorrowAllowed(bytes32, uint256, uint256, uint256) external pure {}

    function currentMaxLTV(bytes32) external pure returns (uint256) {
        return 0;
    }

    function isAssetInOnboarding(bytes32 a) external view returns (bool) {
        return onboarding[a];
    }

    function isValidCollateral(bytes32 a) external pure returns (bool) {
        return a != MembraneConstants.GLOBAL_SENIOR_KEY;
    }
}

/// @title  R40 fix — tranche moves are delayed and by value; wiped tranches
///         refuse mints. Invariants I1-I5 (board R40, owner rulings 2026-10-13).
/// @notice I1 value-neutral: a move never changes another holder's claim
///            (beyond mint/burn rounding dust, which only ever favours them).
///         I2 no zombie claims: in a tranche with T + D == 0 and S > 0, no
///            deposit or move can mint; old shares never claim new stake.
///         I3 every move waits `switching_period` (>= 7 days), both
///            directions, every slot; no instant path, TrancheVault included.
///         I4 populated-tranche enter/exit math is bit-identical.
///         I5 the R40 PoC fails (test/regression/R40ZombieSenior.t.sol, plus
///            the ledger-wired variant here).
contract TrancheMoveTest is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    MembraneToken internal paired;
    TMCollateral internal coll;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant REVDIST = address(0xDDD);
    address internal constant A = address(0x1111);
    address internal constant B = address(0x2222);
    address internal constant C = address(0x3333);

    bytes32 internal constant ETH = bytes32("eth");
    bytes32 internal constant BTC = bytes32("btc");

    uint64 internal constant PERIOD = 7 days;
    uint64 internal constant WINDOW = 2 days;

    bytes4 internal constant LEGACY_UPDATE =
        bytes4(keccak256("requestTrancheUpdate(address,bytes32[],bool[],uint256[],bytes32[],bool[],uint256[])"));

    function setUp() public {
        vm.warp(10 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("USDC", "USDC", OWNER);
        coll = new TMCollateral();
        tr = _deploy();
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(A, 1e30);
        cdt.mint(B, 1e30);
        cdt.mint(C, 1e30);
        cdt.mint(REVDIST, 1e30);
        vm.stopPrank();
    }

    function _deploy() internal returns (Transmuter t) {
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(coll),
            acquisition_contract: address(0),
            revenue_distributor: REVDIST,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: PERIOD,
            switching_execution_window: WINDOW
        });
        t = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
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

    function _enter(address u, bytes32 a, bool j, uint256 amt) internal {
        (bytes32[] memory as_, bool[] memory js, uint256[] memory vs) = _one(a, j, amt);
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        tr.enterVault(u, amt, 0, as_, js, vs, bytes32(0));
        vm.stopPrank();
    }

    function _enterCall(address u, bytes32 a, bool j, uint256 amt) internal returns (bool ok, bytes memory err) {
        (bytes32[] memory as_, bool[] memory js, uint256[] memory vs) = _one(a, j, amt);
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        (ok, err) = address(tr).call(
            abi.encodeCall(tr.enterVault, (u, amt, 0, as_, js, vs, bytes32(0)))
        );
        vm.stopPrank();
    }

    function _revenue(bytes32 a, bool j, uint256 amt) internal {
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), amt);
        tr.addRevenue(a, j, amt);
        vm.stopPrank();
    }

    function _claim(address u, bytes32 a, bool j) internal view returns (uint256 v) {
        (, v,) = tr.previewSettledBalance(u, a, j);
    }

    function _request(address u, bytes32 fa, bool fj, bytes32 ta, bool tj, uint256 vt)
        internal
        returns (uint256 id)
    {
        vm.prank(u);
        id = tr.requestTrancheUpdate(fa, fj, ta, tj, vt);
    }

    function _execute(address u, uint256 id) internal {
        vm.prank(u);
        tr.executeSwitch(id);
    }

    function _rate(bytes32 a, bool j) internal view returns (uint256) {
        (uint256 s, uint256 t) = tr.trancheStates(a, j);
        return s == 0 ? 0 : (t + s - 1) / s; // ceil, in CDT wei per share wei
    }

    // =================================================================
    // I3 — every move waits exactly the unstaking period
    // =================================================================

    function test_I3_switchingPeriodHasTheSevenDayFloor() public view {
        assertEq(MembraneConstants.MIN_SWITCHING_PERIOD_S, 7 days, "floor constant");
        (,,,,,,,,,,,, uint64 period, uint64 window) = tr.config();
        assertGe(period, MembraneConstants.MIN_SWITCHING_PERIOD_S, "config honours the floor");
        assertEq(period, PERIOD);
        assertEq(window, WINDOW);
    }

    /// @notice Every direction and slot: junior->senior, senior->junior,
    ///         cross-asset senior->senior and junior->junior. Nothing moves at
    ///         request; one second before unlock reverts; at unlock it applies.
    function test_I3_everyDirectionWaitsThePeriod() public {
        _enter(A, ETH, true, 100e18);
        _enter(A, ETH, false, 100e18);
        _enter(A, BTC, false, 100e18);
        _enter(A, BTC, true, 100e18);
        bytes32[4] memory fa = [ETH, ETH, ETH, BTC];
        bool[4] memory fj = [true, false, false, true];
        bytes32[4] memory ta = [ETH, ETH, BTC, ETH];
        bool[4] memory tj = [false, true, false, true];
        for (uint256 k = 0; k < 4; k++) {
            uint256 srcBefore = tr.userTranches(A, fa[k], fj[k]);
            uint256 dstBefore = tr.userTranches(A, ta[k], tj[k]);
            uint256 t0 = vm.getBlockTimestamp();
            uint256 id = _request(A, fa[k], fj[k], ta[k], tj[k], 10e18);
            assertEq(tr.userTranches(A, fa[k], fj[k]), srcBefore, "no instant debit");
            assertEq(tr.userTranches(A, ta[k], tj[k]), dstBefore, "no instant credit");
            vm.warp(t0 + PERIOD - 1);
            vm.prank(A);
            vm.expectRevert(Transmuter.IntentNotReady.selector);
            tr.executeSwitch(id);
            vm.warp(t0 + PERIOD);
            _execute(A, id);
            assertEq(tr.userTranches(A, fa[k], fj[k]), srcBefore - 10e18, "source debited");
            assertGt(tr.userTranches(A, ta[k], tj[k]), dstBefore, "target credited");
        }
    }

    function testFuzz_I3_noExecutionBeforeUnlock(uint256 dt) public {
        dt = bound(dt, 0, PERIOD - 1);
        _enter(A, ETH, true, 100e18);
        uint256 t0 = vm.getBlockTimestamp();
        uint256 id = _request(A, ETH, true, ETH, false, 50e18);
        vm.warp(t0 + dt);
        vm.prank(A);
        vm.expectRevert(Transmuter.IntentNotReady.selector);
        tr.executeSwitch(id);
    }

    function test_I3_expiredOrCancelledMoveNeverApplies() public {
        _enter(A, ETH, true, 100e18);
        uint256 id1 = _request(A, ETH, true, ETH, false, 10e18);
        uint256 id2 = _request(A, ETH, true, ETH, false, 10e18);
        vm.prank(A);
        tr.cancelSwitch(id2);
        vm.warp(vm.getBlockTimestamp() + PERIOD + WINDOW + 1);
        vm.prank(A);
        vm.expectRevert(Transmuter.IntentExpired.selector);
        tr.executeSwitch(id1);
        vm.prank(A);
        vm.expectRevert(Transmuter.IntentNotFound.selector);
        tr.executeSwitch(id2);
        assertEq(tr.userTranches(A, ETH, true), 100e18);
    }

    function test_I3_onlyTheOwnerAppliesAMove() public {
        _enter(A, ETH, true, 100e18);
        uint256 id = _request(A, ETH, true, ETH, false, 10e18);
        vm.warp(vm.getBlockTimestamp() + PERIOD);
        vm.prank(B);
        vm.expectRevert(Transmuter.NotIntentOwner.selector);
        tr.executeSwitch(id);
    }

    function test_I3_legacyInstantEntrypointIsGone() public {
        _enter(A, ETH, true, 100e18);
        (bytes32[] memory aa, bool[] memory aj, uint256[] memory av) = _one(ETH, false, 10e18);
        (bytes32[] memory ra, bool[] memory rj, uint256[] memory rv) = _one(ETH, true, 10e18);
        vm.prank(A);
        (bool ok,) = address(tr).call(abi.encodeWithSelector(LEGACY_UPDATE, A, aa, aj, av, ra, rj, rv));
        assertFalse(ok, "legacy 7-arg selector must not exist");
        vm.prank(A);
        vm.expectRevert(Transmuter.UnknownIntentKind.selector);
        tr.requestSwitch(Transmuter.IntentKind.TrancheMove, abi.encode(ETH, true, ETH, false, uint256(1)));
        assertEq(tr.userTranches(A, ETH, false), 0);
    }

    // =================================================================
    // I1 — value-neutral moves
    // =================================================================

    /// @notice Fuzzed populated book: three holders on four tranches, random
    ///         revenue and partial losses, then a random move.
    ///         Attacker direction: the mover wants OTHER claims DOWN (to take
    ///         value) and their own UP. Both are bounded, two-sided:
    ///           others:  before <= after <= before + dust
    ///           mover:   before - dust <= after <= before
    ///         where dust < one target share's value (mint floor) + 2 wei.
    function testFuzz_I1_moveIsValueNeutral(
        uint256[12] memory amts,
        uint256 revSeed,
        uint256 lossSeed,
        uint8 fromIdx,
        uint8 toIdx,
        uint8 moverIdx,
        uint256 vtFrac
    ) public {
        address[3] memory users = [A, B, C];
        bytes32[4] memory as_ = [ETH, ETH, BTC, BTC];
        bool[4] memory js = [true, false, true, false];
        for (uint256 u = 0; u < 3; u++) {
            for (uint256 k = 0; k < 4; k++) {
                uint256 amt = bound(amts[u * 4 + k], 0, 1_000_000e18);
                if (amt != 0) _enter(users[u], as_[k], js[k], amt);
            }
        }
        // Revenue (rate up) and partial loss (rate down, never a full wipe).
        for (uint256 k = 0; k < 4; k++) {
            (, uint256 t) = tr.trancheStates(as_[k], js[k]);
            if (t == 0) continue;
            uint256 rev = bound(uint256(keccak256(abi.encode(revSeed, k))), 0, t * 3);
            if (rev != 0) _revenue(as_[k], js[k], rev);
            (, t) = tr.trancheStates(as_[k], js[k]);
            uint256 loss = bound(uint256(keccak256(abi.encode(lossSeed, k))), 0, (t * 9) / 10);
            if (loss != 0) {
                vm.prank(CDP);
                if (js[k]) tr.absorbFromJunior(as_[k], loss);
                else tr.absorbFromSenior(as_[k], loss);
            }
        }
        uint256 f = bound(fromIdx, 0, 3);
        uint256 t_ = bound(toIdx, 0, 3);
        vm.assume(f != t_);
        address mover = users[bound(moverIdx, 0, 2)];
        uint256 bal = tr.userTranches(mover, as_[f], js[f]);
        vm.assume(bal != 0);
        uint256 vt = bound(vtFrac, 1, bal);
        // A move worth 0, or one that would mint 0 target shares, reverts by
        // design (I2 / ZeroSharesMinted); skip those draws.
        (uint256 fs, uint256 ft) = tr.trancheStates(as_[f], js[f]);
        uint256 value = (vt * ft) / fs;
        vm.assume(value != 0);
        (uint256 ts, uint256 tt) = tr.trancheStates(as_[t_], js[t_]);
        vm.assume(ts == 0 || (tt != 0 && (value * ts) / tt != 0));

        uint256[12] memory before;
        for (uint256 u = 0; u < 3; u++) {
            for (uint256 k = 0; k < 4; k++) {
                before[u * 4 + k] = _claim(users[u], as_[k], js[k]);
            }
        }
        uint256 dust = _rate(as_[t_], js[t_]) + 2;

        uint256 id = _request(mover, as_[f], js[f], as_[t_], js[t_], vt);
        vm.warp(vm.getBlockTimestamp() + PERIOD);
        _execute(mover, id);

        uint256 moverBefore;
        uint256 moverAfter;
        for (uint256 u = 0; u < 3; u++) {
            for (uint256 k = 0; k < 4; k++) {
                uint256 a = _claim(users[u], as_[k], js[k]);
                uint256 b = before[u * 4 + k];
                if (users[u] == mover) {
                    moverBefore += b;
                    moverAfter += a;
                    continue;
                }
                assertGe(a, b, "I1: another holder's claim fell (attacker direction)");
                assertLe(a, b + dust, "I1: another holder gained more than rounding dust");
            }
        }
        assertLe(moverAfter, moverBefore + 1, "I1: mover gained value");
        assertGe(moverAfter + 2 * dust, moverBefore, "I1: mover lost more than rounding dust");
        // Ledger-level conservation: total stake is unchanged by a move.
        uint256 sumT;
        for (uint256 k = 0; k < 4; k++) {
            (, uint256 tk) = tr.trancheStates(as_[k], js[k]);
            sumT += tk;
        }
        assertEq(sumT, tr.totalTrancheStaked(), "sum T == totalTrancheStaked");
    }

    /// @notice I1 with the tithe ledger wired and an active sacrificer moving.
    ///         The source leg settles the tithe like an exit (rho invariant),
    ///         so the non-sacrificer's claim does not change.
    function test_I1_withSacrificeLedger_sacrificerMoveIsNeutral() public {
        MockPoints mp = new MockPoints();
        SacrificeLedger led = new SacrificeLedger();
        // Q89 merge: the curator line's Transmuter accepts a ledger only when
        // the ledger is already bound to it, so the ledger is wired first.
        led.initialize(address(tr), address(mp));
        vm.startPrank(OWNER);
        tr.setPointsSystem(address(mp));
        tr.setSacrificeLedger(address(led));
        vm.stopPrank();
        mp.setSacrifice(A, PointsSystem.Class.Lender, 1e18);
        _enter(A, ETH, false, 1_000e18);
        _enter(B, ETH, false, 1_000e18);
        _revenue(ETH, false, 200e18); // A tithes her gain: D > 0
        assertGt(led.currentD(ETH, false), 0, "tithe outstanding");
        _enter(C, ETH, true, 500e18);

        uint256 bSenior = _claim(B, ETH, false);
        uint256 cJunior = _claim(C, ETH, true);
        uint256 aSenior = _claim(A, ETH, false);

        uint256 id = _request(A, ETH, false, ETH, true, 1_000e18);
        vm.warp(vm.getBlockTimestamp() + PERIOD);
        _execute(A, id);

        assertApproxEqAbs(_claim(B, ETH, false), bSenior, 2, "non-sacrificer unchanged");
        assertGe(_claim(B, ETH, false), bSenior, "non-sacrificer never diluted");
        assertApproxEqAbs(_claim(C, ETH, true), cJunior, 2, "junior holder unchanged");
        assertGe(_claim(C, ETH, true), cJunior, "junior holder never diluted");
        assertApproxEqAbs(_claim(A, ETH, true), aSenior, 2, "mover keeps her NET claim");
    }

    // =================================================================
    // I2 — no zombie claims in a wiped tranche
    // =================================================================

    /// @notice Full wipe of either tranche: T == 0, S > 0. Every mint into it
    ///         (deposit or move) reverts `TrancheWiped`; the old shares keep a
    ///         claim of 0. Attacker (old holder) direction: claim UP.
    function testFuzz_I2_wipedTrancheRefusesEveryMint(uint256 amt, uint256 extra, bool junior, uint256 dep)
        public
    {
        amt = bound(amt, 1, 1e27);
        extra = bound(extra, 0, 1e27);
        dep = bound(dep, 1, 1e27);
        _enter(A, ETH, junior, amt);
        vm.prank(CDP);
        if (junior) tr.absorbFromJunior(ETH, amt + extra);
        else tr.absorbFromSenior(ETH, amt + extra);
        (uint256 s, uint256 t) = tr.trancheStates(ETH, junior);
        assertEq(t, 0, "wiped");
        assertEq(s, amt, "zombie supply");

        (bool ok, bytes memory err) = _enterCall(B, ETH, junior, dep);
        assertFalse(ok, "I2: deposit into a wiped tranche must revert");
        assertEq(bytes4(err), Transmuter.TrancheWiped.selector);

        _enter(B, BTC, false, dep);
        uint256 id = _request(B, BTC, false, ETH, junior, dep);
        vm.warp(vm.getBlockTimestamp() + PERIOD);
        vm.prank(B);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.TrancheWiped.selector, ETH, junior));
        tr.executeSwitch(id);
        assertEq(_claim(A, ETH, junior), 0, "I2: zombie claim stays 0");
    }

    /// @notice Reopening: once every old holder exits (at 0 value) S == 0 and
    ///         the next deposit mints 1:1 with no zombie. Revenue also reopens
    ///         it at a fair price: the old holders get that revenue, never
    ///         the new deposit.
    function test_I2_wipedTrancheReopensWithoutLeak() public {
        _enter(A, ETH, false, 1_000e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ETH, 2_000e18);
        // Path 1: revenue of 1 CDT revives the price.
        _revenue(ETH, false, 1e18);
        _enter(B, ETH, false, 1_000e18);
        assertApproxEqAbs(_claim(B, ETH, false), 1_000e18, 1, "depositor keeps the deposit");
        assertLe(_claim(A, ETH, false), 1e18, "old holders hold only the revenue");

        // Path 2: wipe again; all holders exit at 0; tranche resets.
        vm.prank(CDP);
        tr.absorbFromSenior(ETH, 10_000e18);
        (bytes32[] memory a1, bool[] memory j1, uint256[] memory v1) =
            _one(ETH, false, tr.userTranches(A, ETH, false));
        vm.prank(A);
        tr.exitVault(A, A, a1, j1, v1, Transmuter.WithdrawAs.CDT);
        (a1, j1, v1) = _one(ETH, false, tr.userTranches(B, ETH, false));
        vm.prank(B);
        tr.exitVault(B, B, a1, j1, v1, Transmuter.WithdrawAs.CDT);
        (uint256 s,) = tr.trancheStates(ETH, false);
        assertEq(s, 0, "reset");
        _enter(C, ETH, false, 500e18);
        assertEq(_claim(C, ETH, false), 500e18, "fresh 1:1");
    }

    /// @notice Partial wipe down to dust (T > 0): a deposit prices at T/S, so
    ///         the old holders' gain from it is at most mint rounding.
    function testFuzz_I2_dustTranchePricesFairly(uint256 amt, uint256 leftover, uint256 dep) public {
        amt = bound(amt, 1e18, 1e27);
        // Above the 1e-9 price floor (below it the mint reverts, see
        // test_I2_dustPriceBelowFloorRefusesMint), down to 10% left.
        leftover = bound(leftover, amt / 1e9 + 1, amt / 10);
        dep = bound(dep, 1e18, 1e27);
        _enter(A, ETH, false, amt);
        vm.prank(CDP);
        tr.absorbFromSenior(ETH, amt - leftover);
        uint256 oldBefore = _claim(A, ETH, false);
        _enter(B, ETH, false, dep);
        uint256 oldAfter = _claim(A, ETH, false);
        uint256 dust = _rate(ETH, false) + 1;
        assertLe(oldAfter, oldBefore + dust, "I2: old shares claimed part of the deposit");
        assertGe(_claim(B, ETH, false) + dust, dep, "I2: depositor diluted");
    }

    /// @notice The untranched GLOBAL senior path shares the mint, so a wiped
    ///         global senior tranche refuses deposits too. The wipe runs the
    ///         real path: RevDist revenue gives G exposure to ETH, then a CDP
    ///         loss larger than s + E drains both senior layers.
    function test_I2_wipedGlobalSeniorRefusesDeposit() public {
        bytes32[] memory none = new bytes32[](0);
        bool[] memory noneJ = new bool[](0);
        uint256[] memory noneV = new uint256[](0);
        vm.startPrank(A);
        cdt.approve(address(tr), 100e18);
        tr.enterVault(A, 100e18, 0, none, noneJ, noneV, bytes32(0));
        vm.stopPrank();
        _enter(B, ETH, false, 100e18);
        _revenue(ETH, false, 10e18); // RevDist revenue: G gains exposure to ETH
        bytes32 g = MembraneConstants.GLOBAL_SENIOR_KEY;
        assertGt(tr.globalSeniorExposure(ETH), 0, "G exposed to ETH");
        vm.prank(CDP);
        tr.absorbFromSenior(ETH, 1_000e18);
        (uint256 s, uint256 t) = tr.trancheStates(g, false);
        assertEq(t, 0, "G wiped");
        assertEq(s, 100e18, "G zombie supply");
        vm.startPrank(B);
        cdt.approve(address(tr), 100e18);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.TrancheWiped.selector, g, false));
        tr.enterVault(B, 100e18, 0, none, noneJ, noneV, bytes32(0));
        vm.stopPrank();
    }

    /// @notice A dust price (below 1e-9 per share) counts as wiped: minting at
    ///         it would explode the share count until `vt * T` overflows and
    ///         every exit from the tranche reverts.
    function test_I2_dustPriceBelowFloorRefusesMint() public {
        _enter(A, ETH, false, 1_000_000e18);
        vm.prank(CDP);
        tr.absorbFromSenior(ETH, 1_000_000e18 - 1e14); // price 1e-10 per share
        (bool ok, bytes memory err) = _enterCall(B, ETH, false, 1_000e18);
        assertFalse(ok, "dust-price tranche refuses the mint");
        assertEq(bytes4(err), Transmuter.TrancheWiped.selector);
        // At the floor exactly (price 1e-9) it accepts again.
        _revenue(ETH, false, 9e14); // T = 1e15 on S = 1e24 -> price 1e-9
        _enter(B, ETH, false, 1_000e18);
        assertApproxEqAbs(_claim(B, ETH, false), 1_000e18, 1e9, "fair price at the floor");
    }

    /// @notice A deposit that would mint 0 shares reverts (it never vanishes
    ///         into T). Attacker (sole 1-wei holder + donor) direction: the
    ///         victim's shares DOWN to 0.
    function test_I2_zeroShareMintReverts() public {
        _enter(A, ETH, true, 1);
        _revenue(ETH, true, 10_000e18);
        (bool ok, bytes memory err) = _enterCall(B, ETH, true, 5_000e18);
        assertFalse(ok);
        assertEq(bytes4(err), Transmuter.ZeroSharesMinted.selector);
    }

    // =================================================================
    // I4 — populated-tranche enter/exit math is unchanged
    // =================================================================

    function testFuzz_I4_populatedMintAndBurnAreLegacy(uint256 seed, uint256 rev, uint256 loss, uint256 dep)
        public
    {
        seed = bound(seed, 1e18, 1e27);
        _enter(A, ETH, false, seed);
        rev = bound(rev, 0, seed * 5);
        if (rev != 0) _revenue(ETH, false, rev);
        (, uint256 t0) = tr.trancheStates(ETH, false);
        // Keep the tranche populated: T > 0 and above the 1e-9 price floor.
        loss = bound(loss, 0, (t0 * 999) / 1000);
        if (loss != 0) {
            vm.prank(CDP);
            tr.absorbFromSenior(ETH, loss);
        }
        (uint256 s, uint256 t) = tr.trancheStates(ETH, false);
        dep = bound(dep, 1, 1e27);
        uint256 expectShares = (dep * s) / t; // legacy formula, T > 0 && S > 0
        vm.assume(expectShares != 0);
        _enter(B, ETH, false, dep);
        assertEq(tr.userTranches(B, ETH, false), expectShares, "I4: mint formula unchanged");

        (uint256 s2, uint256 t2) = tr.trancheStates(ETH, false);
        uint256 expectStake = (expectShares * t2) / s2; // legacy exit price
        uint256 pre = cdt.balanceOf(B);
        (bytes32[] memory a1, bool[] memory j1, uint256[] memory v1) = _one(ETH, false, expectShares);
        vm.prank(B);
        tr.exitVault(B, B, a1, j1, v1, Transmuter.WithdrawAs.CDT);
        assertEq(cdt.balanceOf(B) - pre, expectStake, "I4: exit price unchanged");
    }

    // =================================================================
    // I5 — the R40 PoC through the NEW path (and with the ledger wired)
    // =================================================================

    /// @notice The R40 shape through the delayed move: the attacker holds
    ///         1 CDT of value in 5e23 cheap junior shares and moves them into
    ///         the EMPTY senior tranche. By value, they arrive as 1 CDT of
    ///         senior. The victim's later 1,000 CDT deposit stays theirs.
    function test_I5_R40ThroughDelayedMove_attackerMovesOnlyTheirValue() public {
        _enter(A, ETH, true, 500_000e18);
        vm.prank(CDP);
        tr.absorbFromJunior(ETH, 499_999e18);
        uint256 id = _request(A, ETH, true, ETH, false, 500_000e18);
        vm.warp(vm.getBlockTimestamp() + PERIOD);
        _execute(A, id);
        assertEq(_claim(A, ETH, false), 1e18, "attacker carries exactly 1 CDT");
        _enter(B, ETH, false, 1_000e18);
        assertEq(_claim(B, ETH, false), 1_000e18, "victim keeps the full deposit");
        assertEq(_claim(A, ETH, false), 1e18, "attacker takes nothing");
    }

    function test_I5_R40WithLedgerWired() public {
        MockPoints mp = new MockPoints();
        SacrificeLedger led = new SacrificeLedger();
        // Q89 merge: the curator line's Transmuter accepts a ledger only when
        // the ledger is already bound to it, so the ledger is wired first.
        led.initialize(address(tr), address(mp));
        vm.startPrank(OWNER);
        tr.setPointsSystem(address(mp));
        tr.setSacrificeLedger(address(led));
        vm.stopPrank();
        test_I5_R40ThroughDelayedMove_attackerMovesOnlyTheirValue();
    }

    // =================================================================
    // Review F1 — orphan stake (S == 0, T > 0) is never captured by a mint
    // =================================================================

    /// @notice Yield into a tranche with no shares goes to the swap-fee pot,
    ///         not into the empty tranche. Before the review fix RevDist junior
    ///         revenue landed in an EMPTY junior and a 10 CDT senior→junior
    ///         move came out worth 1,010 CDT. (Refusing it instead let a 1-wei
    ///         holder collect it from RevDist's held balance: F1b, see
    ///         test/regression/R40OrphanRevenue.t.sol.)
    ///         Attacker (mover) direction: their value UP.
    function test_F1_noYieldIntoEmptyTranche_moveCannotCaptureIt() public {
        _enter(A, ETH, false, 10e18);
        uint256 potBefore = tr.undistributedFees();
        vm.startPrank(REVDIST);
        cdt.approve(address(tr), 1_000e18);
        tr.addRevenue(ETH, true, 1_000e18);
        vm.stopPrank();
        (, uint256 jT) = tr.trancheStates(ETH, true);
        assertEq(jT, 0, "no stake booked on the share-less junior");
        assertEq(tr.undistributedFees(), potBefore + 1_000e18, "pooled for all holders");
        uint256 before = _claim(A, ETH, false) + _claim(A, ETH, true);
        uint256 id = _request(A, ETH, false, ETH, true, tr.userTranches(A, ETH, false));
        vm.warp(vm.getBlockTimestamp() + PERIOD);
        _execute(A, id);
        uint256 afterV = _claim(A, ETH, false) + _claim(A, ETH, true);
        assertEq(afterV, before, "mover carries exactly their value");
    }

    /// @notice A last holder's burn can still leave a rounding residue on a
    ///         share-less tranche (here: a liquidation draw that burns the only
    ///         share of an inflated 1-wei supply). The next mint must not take
    ///         it: it goes to the swap-fee pot and the minter gets `amount`.
    function test_F1_orphanResidueGoesToFeePotNotMinter() public {
        address liq = address(0x11D);
        vm.prank(OWNER);
        tr.setLiquidationConsumer(liq);
        _enter(A, ETH, false, 1); // S = 1 wei
        _revenue(ETH, false, 500e18); // T = 500e18 + 1 on that one share
        vm.prank(liq);
        uint256 drawn = tr.drawForLiquidation(A, ETH, false, 1); // burns the share for 1 wei
        assertEq(drawn, 1);
        (uint256 s0, uint256 t0) = tr.trancheStates(ETH, false);
        assertEq(s0, 0, "no shares left");
        assertEq(t0, 500e18, "orphan residue");
        uint256 feesBefore = tr.undistributedFees();
        _enter(B, ETH, false, 10e18);
        assertEq(_claim(B, ETH, false), 10e18, "minter gets exactly its deposit");
        assertEq(tr.undistributedFees(), feesBefore + 500e18, "residue to the fee pot");
        (uint256 s1, uint256 t1) = tr.trancheStates(ETH, false);
        assertEq(s1, 10e18);
        assertEq(t1, 10e18);
    }

    /// @notice The global-senior key is not a registered collateral, so it can
    ///         be neither the source nor the target of a move.
    function test_I3_globalSeniorCannotBeMoved() public {
        _enter(A, ETH, false, 10e18);
        bytes32 g = MembraneConstants.GLOBAL_SENIOR_KEY;
        vm.prank(A);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InvalidCollateralAsset.selector, g));
        tr.requestTrancheUpdate(ETH, false, g, false, 1e18);
    }

    // =================================================================
    // TrancheVault on the REAL Transmuter (mock-tautology rule, §7.2)
    // =================================================================

    function _vault() internal returns (TrancheVault v, address curator) {
        MockToken mbrn = new MockToken("MBRN");
        MockRegistry reg = new MockRegistry();
        curator = address(0xC0FFEE);
        v = new TrancheVault(
            TrancheVault.CoreParams({
                owner: OWNER,
                cdt: address(cdt),
                name: "Tranche CDT",
                symbol: "tCDT",
                registry: address(reg),
                transmuter: address(tr),
                mbrn: address(mbrn),
                trancheAsset: ETH
            })
        );
        vm.prank(OWNER);
        v.setCurator(curator);
    }

    /// @notice The vault's curator moves are delayed intents on the real
    ///         Transmuter, applied by value: TVL unchanged, the other junior
    ///         holder's claim unchanged, nothing moves before the period.
    function test_TrancheVault_realTransmuter_moveIsDelayedAndNeutral() public {
        (TrancheVault v, address curator) = _vault();
        vm.startPrank(A);
        cdt.approve(address(v), 1_000e18);
        v.deposit(1_000e18, A);
        vm.stopPrank();
        _enter(B, ETH, true, 500e18);
        _revenue(ETH, true, 100e18); // junior rate 1.2
        uint256 bJunior = _claim(B, ETH, true);
        uint256 tvl = v.totalAssets();

        uint256 seniorVt = tr.userTranches(address(v), ETH, false);
        vm.prank(curator);
        uint256 id = v.moveToJunior(seniorVt / 2);
        assertEq(tr.userTranches(address(v), ETH, true), 0, "no instant move via the vault");
        vm.warp(vm.getBlockTimestamp() + PERIOD - 1);
        vm.prank(curator);
        vm.expectRevert(Transmuter.IntentNotReady.selector);
        v.executeMove(id);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(curator);
        v.executeMove(id);

        assertApproxEqAbs(v.totalAssets(), tvl, 2, "vault TVL unchanged by the move");
        assertLe(v.totalAssets(), tvl, "vault never gains from a move");
        assertApproxEqAbs(v.juniorPosition(), 500e18, 2, "half moved by value");
        assertGe(_claim(B, ETH, true), bJunior, "other junior never diluted");
        assertApproxEqAbs(_claim(B, ETH, true), bJunior, 2, "other junior unchanged");
    }

    /// @notice Only the vault owns its intent: a stranger cannot apply it
    ///         directly on the Transmuter.
    function test_TrancheVault_realTransmuter_strangerCannotApplyVaultMove() public {
        (TrancheVault v, address curator) = _vault();
        vm.startPrank(A);
        cdt.approve(address(v), 1_000e18);
        v.deposit(1_000e18, A);
        vm.stopPrank();
        vm.prank(curator);
        uint256 id = v.moveToJunior(100e18);
        vm.warp(vm.getBlockTimestamp() + PERIOD);
        vm.prank(C);
        vm.expectRevert(Transmuter.NotIntentOwner.selector);
        tr.executeSwitch(id);
        vm.prank(curator);
        v.cancelMove(id);
        vm.prank(curator);
        vm.expectRevert(Transmuter.IntentNotFound.selector);
        v.executeMove(id);
    }
}
