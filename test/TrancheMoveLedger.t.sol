// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {SacrificeLedger} from "../contracts/SacrificeLedger.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {PointsSystem} from "../contracts/PointsSystem.sol";
import {MockPoints} from "./Transmuter.t.sol";
import {TMCollateral} from "./TrancheMove.t.sol";

/// @notice R40 I1 with the tithe ledger WIRED: random sacrifice ratios on
///         every holder (sacrificers on source AND target), revenue before and
///         after partial losses, then one delayed move. Strict, two-sided per
///         N10 — attacker (mover) direction is OTHER claims DOWN and their own
///         UP: no other holder's claim may FALL, and the mover may not gain
///         more than 1 wei. Contributed by the independent R40 review pass
///         (it found the earlier ledger test's `approxEqAbs(.., 2)` admitted a
///         fall). Fixed 5,000 runs.
contract TrancheMoveLedgerFuzzTest is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    MockPoints internal mp;
    SacrificeLedger internal led;

    address internal constant OWNER = address(0xA11CE);
    address internal constant CDP = address(0xCDD);
    address internal constant REVDIST = address(0xDDD);

    bytes32 internal constant ETH = bytes32("eth");
    bytes32 internal constant BTC = bytes32("btc");

    function setUp() public {
        vm.warp(10 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        MembraneToken paired = new MembraneToken("USDC", "USDC", OWNER);
        Transmuter.TConfig memory cfg = Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(new TMCollateral()),
            acquisition_contract: address(0),
            revenue_distributor: REVDIST,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 7 days,
            switching_execution_window: 2 days
        });
        tr = new Transmuter(OWNER, address(0xB0B), cfg, IERC20(address(cdt)), IERC20(address(paired)));
        mp = new MockPoints();
        led = new SacrificeLedger();
        // Q89 merge: the curator line's Transmuter accepts a ledger only when
        // the ledger is already bound to it, so the ledger is wired first.
        led.initialize(address(tr), address(mp));
        vm.startPrank(OWNER);
        tr.setPointsSystem(address(mp));
        tr.setSacrificeLedger(address(led));
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        for (uint160 i = 1; i <= 3; i++) {
            cdt.mint(address(i * 0x1111), 1e30);
        }
        cdt.mint(REVDIST, 1e30);
        vm.stopPrank();
    }

    function _enter(address u, bytes32 a, bool j, uint256 amt) internal {
        bytes32[] memory as_ = new bytes32[](1);
        bool[] memory js = new bool[](1);
        uint256[] memory vs = new uint256[](1);
        as_[0] = a;
        js[0] = j;
        vs[0] = amt;
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        tr.enterVault(u, amt, 0, as_, js, vs, bytes32(0));
        vm.stopPrank();
    }

    function _claim(address u, bytes32 a, bool j) internal view returns (uint256 v) {
        (, v,) = tr.previewSettledBalance(u, a, j);
    }

    /// forge-config: default.fuzz.runs = 5000
    function testFuzz_ledgerWired_moveNeverLowersOthers(
        uint256[9] memory amts,
        uint256[3] memory ratios,
        uint256 revSeed,
        uint256 lossSeed,
        uint8 fromIdx,
        uint8 toIdx,
        uint8 moverIdx,
        uint256 vtFrac
    ) public {
        address[3] memory users = [address(0x1111), address(0x2222), address(0x3333)];
        bytes32[3] memory as_ = [ETH, ETH, BTC];
        bool[3] memory js = [true, false, false];
        for (uint256 u = 0; u < 3; u++) {
            mp.setSacrifice(users[u], PointsSystem.Class.Lender, bound(ratios[u], 0, 1e18));
        }
        for (uint256 u = 0; u < 3; u++) {
            for (uint256 k = 0; k < 3; k++) {
                uint256 amt = bound(amts[u * 3 + k], 0, 1_000_000e18);
                if (amt != 0) _enter(users[u], as_[k], js[k], amt);
            }
        }
        for (uint256 k = 0; k < 3; k++) {
            (, uint256 t) = tr.trancheStates(as_[k], js[k]);
            if (t == 0) continue;
            uint256 rev = bound(uint256(keccak256(abi.encode(revSeed, k))), 0, t * 3);
            if (rev != 0) {
                vm.startPrank(REVDIST);
                cdt.approve(address(tr), rev);
                tr.addRevenue(as_[k], js[k], rev);
                vm.stopPrank();
            }
            (, t) = tr.trancheStates(as_[k], js[k]);
            uint256 loss = bound(uint256(keccak256(abi.encode(lossSeed, k))), 0, (t * 9) / 10);
            if (loss != 0) {
                vm.prank(CDP);
                if (js[k]) tr.absorbFromJunior(as_[k], loss);
                else tr.absorbFromSenior(as_[k], loss);
            }
            // a second revenue so tithes accrue AFTER the loss too
            rev = bound(uint256(keccak256(abi.encode(revSeed, k, 2))), 0, t);
            if (rev != 0) {
                vm.startPrank(REVDIST);
                cdt.approve(address(tr), rev);
                tr.addRevenue(as_[k], js[k], rev);
                vm.stopPrank();
            }
        }
        uint256 f = bound(fromIdx, 0, 2);
        uint256 t_ = bound(toIdx, 0, 2);
        vm.assume(f != t_);
        address mover = users[bound(moverIdx, 0, 2)];
        uint256 bal = tr.userTranches(mover, as_[f], js[f]);
        vm.assume(bal != 0);
        uint256 vt = bound(vtFrac, 1, bal);

        uint256[9] memory before;
        for (uint256 u = 0; u < 3; u++) {
            for (uint256 k = 0; k < 3; k++) {
                before[u * 3 + k] = _claim(users[u], as_[k], js[k]);
            }
        }
        vm.prank(mover);
        uint256 id = tr.requestTrancheUpdate(as_[f], js[f], as_[t_], js[t_], vt);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.prank(mover);
        try tr.executeSwitch(id) {}
        catch {
            return; // value 0 / zero-share mint / wiped target: refused, nothing moved
        }
        uint256 mb;
        uint256 ma;
        for (uint256 u = 0; u < 3; u++) {
            for (uint256 k = 0; k < 3; k++) {
                uint256 a = _claim(users[u], as_[k], js[k]);
                uint256 b = before[u * 3 + k];
                if (users[u] == mover) {
                    mb += b;
                    ma += a;
                    continue;
                }
                assertGe(a, b, "I1 (ledger): another holder's claim FELL");
            }
        }
        assertLe(ma, mb + 1, "I1 (ledger): mover gained more than 1 wei");
    }
}
