// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {MembraneConstants} from "../contracts/lib/Constants.sol";

/// @dev Real 6-decimal ERC20 (USDC shape). NOT a stand-in for a contracts/
///      type — it is the external paired token the Transmuter must handle.
contract Token6 is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amt) external {
        _mint(to, amt);
    }
}

contract Token24 is ERC20 {
    constructor() ERC20("Wide", "W24") {}

    function decimals() public pure override returns (uint8) {
        return 24;
    }
}

/// @dev A token surface with no `decimals()` — must fail construction, never
///      silently default to 18 (decimals memo cross-cutting note 2).
contract NoDecimals {
    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }
}

/// @notice G1 (2026-09-27): tranche accounting with a 6-dec paired asset.
///         Before the fix `enterVault` summed `fundsCdt + fundsPaired` raw, so
///         $100 of USDC was credited 1e-12 of $100 of CDT, and a paired exit
///         paid a CDT-scaled stake in USDC base units.
contract TransmuterPairedDecimalsTest is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    Token6 internal usdc;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant SWAPPER = address(0x5555);
    bytes32 internal constant ETH = bytes32("eth");
    bytes32 internal constant GS = MembraneConstants.GLOBAL_SENIOR_KEY;

    function _cfg() internal pure returns (Transmuter.TConfig memory) {
        return Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(0),
            acquisition_contract: address(0),
            revenue_distributor: address(0xDDD),
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16,
            affiliate_fee: 0,
            send_swap_fee: false,
            revenue_distributor_fee_percentage: 1e17,
            max_management_fee: 1e17,
            switching_period: 14 days,
            switching_execution_window: 2 days
        });
    }

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        usdc = new Token6();
        tr = new Transmuter(OWNER, GOV, _cfg(), IERC20(address(cdt)), IERC20(address(usdc)));
        bytes32 minter = cdt.MINTER_ROLE();
        vm.prank(OWNER);
        cdt.grantRole(minter, OWNER);
        vm.startPrank(OWNER);
        cdt.mint(ALICE, 1_000_000e18);
        cdt.mint(CDP, 1_000_000e18);
        vm.stopPrank();
        usdc.mint(BOB, 1_000_000e6);
        usdc.mint(SWAPPER, 1_000_000e6);
    }

    function _enter(address u, uint256 fCdt, uint256 fUsdc, bytes32 asset, uint256 stakeCdtUnits) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        v[0] = stakeCdtUnits;
        vm.startPrank(u);
        cdt.approve(address(tr), fCdt);
        usdc.approve(address(tr), fUsdc);
        tr.enterVault(u, fCdt, fUsdc, a, j, v, bytes32(0));
        vm.stopPrank();
    }

    function _exit(address u, bytes32 asset, uint256 vt, Transmuter.WithdrawAs how) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = asset;
        v[0] = vt;
        vm.prank(u);
        tr.exitVault(u, u, a, j, v, how);
    }

    function test_pairedScale() public view {
        assertEq(tr.pairedScale(), 1e12);
    }

    /// Attacker direction: a paired depositor wants MORE stake per dollar than
    /// a CDT depositor (then exits in CDT); a CDT depositor wants the reverse.
    /// Equal dollars must mint exactly equal shares.
    function test_equalDollarsMintEqualShares() public {
        _enter(ALICE, 100e18, 0, ETH, 100e18);
        _enter(BOB, 0, 100e6, ETH, 100e18); // stake is in CDT units
        assertEq(tr.userTranches(ALICE, ETH, false), tr.userTranches(BOB, ETH, false));
        assertEq(tr.totalTrancheStaked(), 200e18);
        assertEq(tr.pairedSideTotal(), 100e18, "tallies in CDT units");
        assertEq(tr.cdtSideTotal(), 100e18);
        assertEq(tr.cumulativePairedDeposited(), 100e6, "paired-only accumulator stays in USDC units");
    }

    function test_rawPairedSumIsRejected() public {
        // The pre-fix encoding (stake == raw fundsPaired) no longer sums.
        bytes32[] memory a = new bytes32[](1);
        a[0] = ETH;
        uint256[] memory v = new uint256[](1);
        v[0] = 100e6;
        vm.startPrank(BOB);
        usdc.approve(address(tr), 100e6);
        vm.expectRevert(Transmuter.WindowMalformed.selector);
        tr.enterVault(BOB, 0, 100e6, a, new bool[](1), v, bytes32(0));
        vm.stopPrank();
    }

    function test_untranchedUsdcDeposit() public {
        vm.startPrank(BOB);
        usdc.approve(address(tr), 250e6);
        tr.enterVault(BOB, 0, 250e6, new bytes32[](0), new bool[](0), new uint256[](0), bytes32(0));
        vm.stopPrank();
        assertEq(tr.userStakeCdt(BOB, GS, false), 250e18);
    }

    function test_exitPaired_paysUsdcBaseUnits() public {
        _enter(BOB, 0, 100e6, ETH, 100e18);
        uint256 b0 = usdc.balanceOf(BOB);
        _exit(BOB, ETH, 40e18, Transmuter.WithdrawAs.PAIRED);
        assertEq(usdc.balanceOf(BOB) - b0, 40e6, "40 USDC, not 40e18 base units");
    }

    function test_exitCdt_fallsBackToScaledPaired() public {
        _enter(BOB, 0, 100e6, ETH, 100e18); // pool holds only USDC
        uint256 b0 = usdc.balanceOf(BOB);
        _exit(BOB, ETH, 100e18, Transmuter.WithdrawAs.CDT);
        assertEq(usdc.balanceOf(BOB) - b0, 100e6);
    }

    function test_exitProportional_valueConserved() public {
        _enter(ALICE, 300e18, 0, ETH, 300e18);
        _enter(BOB, 0, 100e6, ETH, 100e18);
        uint256 c0 = cdt.balanceOf(BOB);
        uint256 u0 = usdc.balanceOf(BOB);
        _exit(BOB, ETH, 100e18, Transmuter.WithdrawAs.PROPORTIONAL);
        uint256 cdtOut = cdt.balanceOf(BOB) - c0;
        uint256 usdcOut = usdc.balanceOf(BOB) - u0;
        assertEq(cdtOut, 75e18);
        assertEq(usdcOut, 25e6);
        // Two-sided: value paid never exceeds the stake, and falls short by
        // less than one USDC base unit (floor dust stays in the pool).
        uint256 paid = cdtOut + usdcOut * 1e12;
        assertLe(paid, 100e18);
        assertGt(paid + 1e12, 100e18);
    }

    function test_exitShortfallGuardCountsPairedValue() public {
        _enter(BOB, 0, 100e6, ETH, 100e18);
        // Remove half the USDC from the pool behind the ledger's back.
        vm.prank(address(tr));
        usdc.transfer(address(0xdead), 50e6);
        bytes32[] memory a = new bytes32[](1);
        a[0] = ETH;
        uint256[] memory v = new uint256[](1);
        v[0] = 100e18;
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.ExitPayoutShortfall.selector, 100e18, 50e18));
        tr.exitVault(BOB, BOB, a, new bool[](1), v, Transmuter.WithdrawAs.PAIRED);
    }

    /// Public paired→CDT swap: 100 USDC buys 99 CDT (1% fee), not 99e-12 CDT.
    function test_transmute_pairedToCdtScalesUp() public {
        _enter(ALICE, 500e18, 0, ETH, 500e18);
        _enter(BOB, 0, 500e6, ETH, 500e18); // LP floor budget 500 USDC
        uint256 c0 = cdt.balanceOf(SWAPPER);
        vm.startPrank(SWAPPER);
        usdc.approve(address(tr), 100e6);
        tr.transmute(false, 100e6, SWAPPER);
        vm.stopPrank();
        assertEq(cdt.balanceOf(SWAPPER) - c0, 99e18);
    }

    /// CDP-side CDT→paired: 50 CDT buys 50 USDC base-unit-correct; dust below
    /// one USDC base unit cannot buy anything.
    function test_transmute_cdtToPairedScalesDown() public {
        _enter(BOB, 0, 500e6, ETH, 500e18);
        uint256 u0 = usdc.balanceOf(CDP);
        vm.startPrank(CDP);
        cdt.approve(address(tr), type(uint256).max);
        tr.transmute(true, 50e18 + 5e11, CDP); // + half a USDC base unit
        assertEq(usdc.balanceOf(CDP) - u0, 50e6, "floored to whole USDC units");
        // Q89 merge: `master` reverted `InvalidSwapFunds` on dust below one
        // USDC base unit. The curator line's normalizer form is the merged
        // one: the call returns (0, 0) and moves nothing.
        uint256 c1 = cdt.balanceOf(CDP);
        uint256 u1 = usdc.balanceOf(CDP);
        (uint256 got, uint256 fee) = tr.transmute(true, 1e12 - 1, CDP);
        assertEq(got, 0, "dust buys nothing");
        assertEq(fee, 0, "dust pays no fee");
        assertEq(cdt.balanceOf(CDP), c1, "dust CDT stays with the caller");
        assertEq(usdc.balanceOf(CDP), u1, "no USDC leaves on dust");
        vm.stopPrank();
    }

    /// The alignment gate compares dollars. Pool is 50/50 in DOLLARS; a
    /// 10-CDT top-up lands at 52.4% (inside 50% ± 10%). Pre-fix, raw units
    /// read the pool as ~100% CDT and rejected the deposit as moving further
    /// from target.
    function test_alignmentGateComparesDollars() public {
        _enter(ALICE, 100e18, 0, ETH, 100e18);
        _enter(BOB, 0, 100e6, ETH, 100e18);
        vm.prank(OWNER);
        tr.setCompositionTarget(5e17, 1e17);
        _enter(ALICE, 10e18, 0, ETH, 10e18);
        assertEq(tr.totalTrancheStaked(), 210e18);
        // And a deposit that really does breach it still reverts.
        bytes32[] memory a = new bytes32[](1);
        a[0] = ETH;
        uint256[] memory v = new uint256[](1);
        v[0] = 100e18;
        vm.startPrank(ALICE);
        cdt.approve(address(tr), 100e18);
        vm.expectRevert();
        tr.enterVault(ALICE, 100e18, 0, a, new bool[](1), v, bytes32(0));
        vm.stopPrank();
    }

    /// Q89 merge: `master` rejected a paired asset wider than 18 decimals.
    /// The merged Transmuter uses the curator line's `DecimalNormalizer`,
    /// which converts wider tokens by dividing, so the constructor accepts
    /// one and records its decimals.
    function test_ctor_acceptsWiderPairedDecimals() public {
        Token24 w = new Token24();
        Transmuter t = new Transmuter(OWNER, GOV, _cfg(), IERC20(address(cdt)), IERC20(address(w)));
        assertEq(t.pairedAssetDecimals(), 24, "wider decimals recorded");
    }

    function test_ctor_rejectsPairedWithoutDecimals() public {
        NoDecimals n = new NoDecimals();
        vm.expectRevert();
        new Transmuter(OWNER, GOV, _cfg(), IERC20(address(cdt)), IERC20(address(n)));
    }

    function test_ctor_eighteenDecimalPairedIsIdentity() public {
        MembraneToken p18 = new MembraneToken("P", "P", OWNER);
        Transmuter t = new Transmuter(OWNER, GOV, _cfg(), IERC20(address(cdt)), IERC20(address(p18)));
        assertEq(t.pairedScale(), 1);
        Transmuter t0 = new Transmuter(OWNER, GOV, _cfg(), IERC20(address(cdt)), IERC20(address(0)));
        assertEq(t0.pairedScale(), 1);
    }
}
