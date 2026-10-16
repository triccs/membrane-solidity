// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {ICollateral} from "../../contracts/interfaces/IPhaseD.sol";

/// @notice Collateral stub: every asset valid except the global-senior key
///         (production Collateral refuses to register it), no onboarding lock.
contract R40Collateral is ICollateral {
    function requireWithdrawAllowed(bytes32 a) external pure {
        require(a != bytes32(type(uint256).max), "not registered"); // GLOBAL_SENIOR_KEY
    }
    function requireBorrowAllowed(bytes32, uint256, uint256, uint256) external pure {}

    function currentMaxLTV(bytes32) external pure returns (uint256) {
        return 0;
    }

    function isAssetInOnboarding(bytes32) external pure returns (bool) {
        return false;
    }

    function isValidCollateral(bytes32 a) external pure returns (bool) {
        return a != bytes32(type(uint256).max); // GLOBAL_SENIOR_KEY
    }
}

/// @title  R40 regression — "zombie senior shares" (board R40, 2026-10-12)
/// @notice Instance regression for N1. Each test drives the R40 attack and
///         asserts the SAFE outcome, so it is RED on the broken code and GREEN
///         on the fix.
///
///         The broken path moved junior shares into senior BY COUNT and moved
///         no `total_staked`. Into an empty or wiped senior tranche (T == 0)
///         the rate check returned early and the move succeeded. The next
///         senior `enterVault` minted 1:1 (it ignored the existing supply S),
///         and the mover exited senior with most of the new deposit.
///
///         The legacy 7-argument `requestTrancheUpdate` is called by RAW
///         SELECTOR, so this file compiles against both the broken and the
///         fixed contract. On the fix that selector does not exist, so the
///         instant path is gone, and the delayed path is value-neutral.
contract R40ZombieSeniorTest is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    MembraneToken internal paired;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant REVDIST = address(0xDDD);
    address internal constant ATTACKER = address(0xBAD);
    address internal constant VICTIM = address(0xF00D);
    address internal constant HONEST = address(0xCAFE);

    bytes32 internal constant ASSET = bytes32("eth");

    /// @dev The legacy instant entrypoint. Its removal is part of the fix.
    bytes4 internal constant LEGACY_UPDATE =
        bytes4(keccak256("requestTrancheUpdate(address,bytes32[],bool[],uint256[],bytes32[],bool[],uint256[])"));

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        paired = new MembraneToken("USDC", "USDC", OWNER);
        R40Collateral coll = new R40Collateral();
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
            switching_period: 7 days,
            switching_execution_window: 2 days
        });
        tr = new Transmuter(OWNER, GOV, cfg, IERC20(address(cdt)), IERC20(address(paired)));
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.grantRole(cdt.BURNER_ROLE(), address(tr));
        cdt.mint(ATTACKER, 1_000_000e18);
        cdt.mint(VICTIM, 1_000_000e18);
        cdt.mint(HONEST, 1_000_000e18);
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

    function _enter(address u, bool junior, uint256 amt) internal returns (bool ok) {
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _one(ASSET, junior, amt);
        vm.startPrank(u);
        cdt.approve(address(tr), amt);
        try tr.enterVault(u, amt, 0, a, j, v, bytes32(0)) {
            ok = true;
        } catch {}
        vm.stopPrank();
    }

    function _exitSenior(address u, uint256 vt) internal returns (uint256 got) {
        (bytes32[] memory a, bool[] memory j, uint256[] memory v) = _one(ASSET, false, vt);
        uint256 pre = cdt.balanceOf(u);
        vm.prank(u);
        tr.exitVault(u, u, a, j, v, Transmuter.WithdrawAs.CDT);
        got = cdt.balanceOf(u) - pre;
    }

    /// @dev Senior claim value of `u` at the current rate (unwired ledger).
    function _seniorClaim(address u) internal view returns (uint256) {
        (uint256 s, uint256 t) = tr.trancheStates(ASSET, false);
        if (s == 0) return 0;
        return (tr.userTranches(u, ASSET, false) * t) / s;
    }

    /// @dev Try the LEGACY instant junior->senior move of `vt` shares.
    function _legacyMoveJuniorToSenior(address u, uint256 vt) internal returns (bool ok) {
        (bytes32[] memory addA, bool[] memory addJ, uint256[] memory addV) = _one(ASSET, false, vt);
        (bytes32[] memory remA, bool[] memory remJ, uint256[] memory remV) = _one(ASSET, true, vt);
        vm.prank(u);
        (ok,) = address(tr).call(abi.encodeWithSelector(LEGACY_UPDATE, u, addA, addJ, addV, remA, remJ, remV));
    }

    // -----------------------------------------------------------------
    // R40 PoC: 1 CDT of cheap junior shares takes the next senior deposit
    // -----------------------------------------------------------------

    /// @notice The board PoC. The attacker holds 1 CDT of value in 5e23 cheap
    ///         junior shares (junior was nearly wiped). The broken code let
    ///         them plant those shares in the EMPTY senior tranche, and
    ///         take 998 CDT of the victim's 1,000 CDT deposit.
    ///         Attacker direction: the attacker wants their senior claim UP
    ///         and the victim's DOWN. Both bounds are asserted.
    function test_R40_cheapJuniorSharesCannotCaptureNextSeniorDeposit() public {
        // Junior: attacker 500,000 CDT, then a CDP loss leaves 1 CDT.
        assertTrue(_enter(ATTACKER, true, 500_000e18));
        vm.prank(CDP);
        tr.absorbFromJunior(ASSET, 499_999e18);
        (uint256 jS, uint256 jT) = tr.trancheStates(ASSET, true);
        assertEq(jT, 1e18, "junior holds 1 CDT");
        assertEq(jS, 500_000e18, "junior shares unchanged by the slash");

        // Senior is EMPTY. The broken code accepts the instant by-count move.
        bool moved = _legacyMoveJuniorToSenior(ATTACKER, 500_000e18);

        // Victim deposits 1,000 CDT into senior (or is refused — also safe).
        bool entered = _enter(VICTIM, false, 1_000e18);

        uint256 attackerSenior = tr.userTranches(ATTACKER, ASSET, false);
        uint256 victimClaim = entered ? _seniorClaim(VICTIM) : 0;
        uint256 attackerTake = attackerSenior == 0 ? 0 : _exitSenior(ATTACKER, attackerSenior);

        emit log_named_uint("legacy instant move accepted", moved ? 1 : 0);
        emit log_named_uint("attacker senior take (wei)", attackerTake);
        emit log_named_uint("victim senior claim (wei)", victimClaim);

        // SAFE: the attacker takes NOTHING from the victim's deposit, and
        // the victim keeps (at most 1 wei of rounding below) the full 1,000.
        assertEq(attackerTake, 0, "R40: attacker captured part of the victim's senior deposit");
        if (entered) {
            assertGe(victimClaim + 1, 1_000e18, "R40: victim's senior claim was diluted");
            assertLe(victimClaim, 1_000e18, "victim claim cannot exceed the deposit");
        }
        assertFalse(moved, "R40: the instant by-count tranche move must not exist");
    }

    // -----------------------------------------------------------------
    // R40 reach: a WIPED senior tranche leaks without any tranche move
    // -----------------------------------------------------------------

    /// @notice A full senior wipe leaves T == 0 with S > 0. The broken
    ///         `enterVault` minted 1:1 into that supply, so the wiped
    ///         holders' worthless shares took half of the next deposit.
    ///         Safe outcomes: the deposit reverts, OR the old holders get 0
    ///         of it. Attacker (old holder) direction: claim UP.
    function test_R40_wipedSeniorZombieSharesCannotClaimNextDeposit() public {
        assertTrue(_enter(HONEST, false, 1_000e18));
        // Full wipe: T -> 0, S stays 1,000e18, residual opens a haircut epoch.
        vm.prank(CDP);
        tr.absorbFromSenior(ASSET, 1_500e18);
        (uint256 sS, uint256 sT) = tr.trancheStates(ASSET, false);
        assertEq(sT, 0, "senior wiped");
        assertEq(sS, 1_000e18, "zombie supply remains");

        bool entered = _enter(VICTIM, false, 1_000e18);
        uint256 zombieClaim = _seniorClaim(HONEST);
        uint256 victimClaim = entered ? _seniorClaim(VICTIM) : 0;
        emit log_named_uint("deposit into wiped senior accepted", entered ? 1 : 0);
        emit log_named_uint("zombie claim on new deposit (wei)", zombieClaim);

        assertEq(zombieClaim, 0, "R40: wiped shares claimed value from a later deposit");
        if (entered) assertEq(victimClaim, 1_000e18, "R40: victim diluted by wiped shares");
    }

    /// @notice Zero-share mint (inflation side effect named in R40): a deposit
    ///         that would mint 0 shares must revert, never vanish into T.
    ///         Attacker (sole holder of a 1-wei supply) direction: the
    ///         victim's shares DOWN to 0.
    function test_R40_depositThatMintsZeroSharesReverts() public {
        assertTrue(_enter(ATTACKER, true, 1)); // S = 1 wei, T = 1 wei
        vm.startPrank(ATTACKER);
        cdt.approve(address(tr), 10_000e18);
        tr.addRevenue(ASSET, true, 10_000e18); // T = 10,000e18 + 1, S = 1
        vm.stopPrank();
        uint256 pre = cdt.balanceOf(VICTIM);
        bool entered = _enter(VICTIM, true, 5_000e18); // would mint floor(0.49..) = 0
        if (entered) {
            assertGt(tr.userTranches(VICTIM, ASSET, true), 0, "R40: deposit minted zero shares");
        } else {
            assertEq(cdt.balanceOf(VICTIM), pre, "reverted deposit keeps the funds");
        }
    }
}
