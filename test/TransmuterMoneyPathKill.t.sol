// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

// L7 kill tests for the money-paths-2 Transmuter campaign
// (scripts/targeted-mut-transmuter.sh, docs/MUT2-MONEY-PATHS-REPORT.md).
// Each test names the surviving mutant(s) it kills. Every assertion is a
// BALANCE or STATE delta (validation-and-qa section 7.3), not a return value.
// Standalone fixture on purpose: inheriting TransmuterTest would re-run its
// ~300 tests a second time under this file.

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {MembraneToken} from "../contracts/lib/Tokenfactory.sol";
import {ICapController} from "../contracts/interfaces/ICapController.sol";

contract KillUsdc6 is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amt) external {
        _mint(to, amt);
    }
}

contract KillCap is ICapController {
    uint256 public cap;

    constructor(uint256 c) {
        cap = c;
    }

    function updateOnSwap(uint256, uint256) external override {}

    function getCurrentCap() external view override returns (uint256) {
        return cap;
    }

    function getCdtSideAllocation() external view override returns (uint256) {
        return cap;
    }

    function getStateView() external view override returns (uint256, uint256, uint256, uint256, bool) {
        return (cap, 0, 0, 0, true);
    }
}

contract KillRegistry {
    mapping(address => bool) public isListed;

    function setListed(address v, bool l) external {
        isListed[v] = l;
    }
}

contract TransmuterMoneyPathKillTest is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    MembraneToken internal paired;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant REVDIST = address(0xDDD);
    address internal constant ALICE = address(0x1111);
    address internal constant BOB = address(0x2222);
    address internal constant VENUE = address(0x7E7E);
    address internal constant VAULT = address(0x7A17);
    bytes32 internal constant ASSET = bytes32("eth");

    function _cfg() internal pure returns (Transmuter.TConfig memory) {
        return Transmuter.TConfig({
            discounts_contract: address(0),
            cdp_contract: CDP,
            collateral_contract: address(0),
            acquisition_contract: address(0),
            revenue_distributor: REVDIST,
            cdt_denom: bytes32("CDT"),
            paired_asset_denom: bytes32("USDC"),
            usage_fee: 1e16, // 1%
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
        paired = new MembraneToken("USDC", "USDC", OWNER);
        tr = new Transmuter(OWNER, GOV, _cfg(), IERC20(address(cdt)), IERC20(address(paired)));
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        paired.grantRole(paired.MINTER_ROLE(), OWNER);
        cdt.mint(ALICE, 1_000_000e18);
        cdt.mint(BOB, 1_000_000e18);
        cdt.mint(VENUE, 1_000_000e18);
        paired.mint(ALICE, 1_000_000e18);
        paired.mint(BOB, 1_000_000e18);
        paired.mint(VENUE, 1_000_000e18);
        vm.stopPrank();
        vm.prank(ALICE);
        cdt.approve(address(tr), type(uint256).max);
        vm.prank(ALICE);
        paired.approve(address(tr), type(uint256).max);
        vm.prank(BOB);
        cdt.approve(address(tr), type(uint256).max);
        vm.prank(BOB);
        paired.approve(address(tr), type(uint256).max);
        vm.prank(VENUE);
        cdt.approve(address(tr), type(uint256).max);
        vm.prank(VENUE);
        paired.approve(address(tr), type(uint256).max);
    }

    function _enter(address who, uint256 fundsCdt, uint256 fundsPaired) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        v[0] = fundsCdt + fundsPaired * tr.pairedScale();
        vm.prank(who);
        tr.enterVault(who, fundsCdt, fundsPaired, a, j, v, bytes32(0));
    }

    // ------------------------------------------------------------------
    // _distributeFeeFromSwap with send_swap_fee = true (TM17 / TM18 / TM19)
    // ------------------------------------------------------------------

    /// @notice Kills TM17 (`fee * pct` -> `fee + pct`), TM18 (remainder = fee,
    ///         the RevDist slice is double-counted into the pending pot) and
    ///         TM19 (RevDist paid in the wrong denom). The suite only ever ran
    ///         with `send_swap_fee = false`, so the routed branch was dark.
    function test_Kill_SwapFeeRouted_SplitsInFeeDenom() public {
        // 20% of every swap fee goes to RevDist.
        vm.prank(OWNER);
        tr.updateOperationalConfig(1e16, 0, true, 2e17, 1e17, 14 days, 2 days);
        vm.prank(OWNER);
        cdt.mint(address(tr), 1_000e18); // CDT inventory for the swap

        uint256 revPairedBefore = paired.balanceOf(REVDIST);
        uint256 revCdtBefore = cdt.balanceOf(REVDIST);
        vm.prank(ALICE);
        tr.transmute(false, 100e18, ALICE); // fee = 1e18 paired

        assertEq(paired.balanceOf(REVDIST) - revPairedBefore, 0.2e18, "RevDist gets 20% of the fee, in paired");
        assertEq(cdt.balanceOf(REVDIST), revCdtBefore, "RevDist gets no CDT for a paired-denominated fee");
        assertEq(tr.pendingPairedRevenue(), 0.8e18, "only the 80% remainder stays pending");
        assertEq(paired.balanceOf(address(tr)), 100e18 - 0.2e18, "contract keeps exactly amount - routed slice");
    }

    // ------------------------------------------------------------------
    // LP-floor accumulator is charged NET of fee (TM14)
    // ------------------------------------------------------------------

    /// @notice Kills TM14 (`cumulativePairedSwappedIn += amount`). The floor
    ///         budget is the USDC that actually entered the swap pool
    ///         (amount - fee). Charging the gross amount burns LP-floor
    ///         headroom the pool still has.
    function test_Kill_LpFloorAccumulator_ChargesNetOfFee() public {
        _enter(ALICE, 0, 1_000e18); // cumulativePairedDeposited = 1000
        vm.prank(OWNER);
        cdt.mint(address(tr), 1_000e18);
        vm.prank(BOB);
        (, uint256 fee) = tr.transmute(false, 100e18, BOB);
        assertGt(fee, 0, "precondition: public swap pays a fee");
        assertEq(tr.cumulativePairedSwappedIn(), 100e18 - fee, "accumulator = USDC net of fee");
    }

    // ------------------------------------------------------------------
    // STEP-4 CDT availability boundary (TM12)
    // ------------------------------------------------------------------

    /// @notice Kills TM12 (`cdtAvail < received` -> `<=`). A swap that takes
    ///         EXACTLY the free CDT must succeed and empty the free inventory.
    function test_Kill_SwapExactlyAllFreeCdt_Succeeds() public {
        vm.prank(OWNER);
        tr.setSwapAllowlisted(ALICE, true); // no fee: received == amount
        vm.prank(OWNER);
        cdt.mint(address(tr), 50e18);
        uint256 before = cdt.balanceOf(ALICE);
        vm.prank(ALICE);
        tr.transmute(false, 50e18, ALICE);
        assertEq(cdt.balanceOf(ALICE) - before, 50e18, "full free CDT delivered");
        assertEq(cdt.balanceOf(address(tr)), 0, "free inventory exhausted");
    }

    // ------------------------------------------------------------------
    // Deployment-venue paired accounting (TM16; TM15 is in the 6-dec test)
    // ------------------------------------------------------------------

    /// @notice Kills TM16 (venue RETURN no longer decrements
    ///         `deployedPairedAsset`). A venue that draws 100 paired and
    ///         returns 40 must leave 60 recorded as deployed. A stale-high
    ///         value inflates `_effectiveCdtTargetRatio` (P-19 floor) forever.
    function test_Kill_VenueReturn_DecrementsDeployedPaired() public {
        vm.startPrank(OWNER);
        tr.setDeploymentVenue(CDP, true); // only the CDP may go CDT->paired (STEP 1)
        paired.mint(address(tr), 1_000e18);
        cdt.mint(address(tr), 1_000e18);
        cdt.mint(CDP, 100e18);
        paired.mint(CDP, 40e18);
        vm.stopPrank();
        vm.startPrank(CDP);
        cdt.approve(address(tr), type(uint256).max);
        paired.approve(address(tr), type(uint256).max);
        tr.transmute(true, 100e18, CDP); // CDP is fee-exempt
        assertEq(tr.deployedPairedAsset(), 100e18, "outflow recorded");
        tr.transmute(false, 40e18, CDP);
        vm.stopPrank();
        assertEq(tr.deployedPairedAsset(), 60e18, "return of 40 decrements deployed paired");
    }

    // ------------------------------------------------------------------
    // CapController gate in enterVault (TM27 / TM28)
    // ------------------------------------------------------------------

    function _wireCap(uint256 c) internal {
        KillCap cap = new KillCap(c);
        vm.prank(OWNER);
        tr.initialize(address(0), address(cap));
    }

    /// @notice Kills TM27 (`>` -> `<` in the cap comparison). With a 50% cap
    ///         and 100 paired in, a CDT deposit up to the cap is admitted and
    ///         one past it is refused - so CDT-side LP cannot outgrow the cap.
    function test_Kill_CapGate_AdmitsAtCap_RefusesPastCap() public {
        _wireCap(0.5e18);
        _enter(ALICE, 0, 100e18); // paired side 100
        _enter(ALICE, 50e18, 0); // cdt 50 vs 0.5 * 100 = at cap: admitted
        assertEq(tr.cdtSideTotal(), 50e18, "deposit at the cap lands");

        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        v[0] = 1e18;
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.CapExceeded.selector, 51e18, 100e18, 0.5e18));
        tr.enterVault(BOB, 1e18, 0, a, j, v, bytes32(0));
        assertEq(tr.cdtSideTotal(), 50e18, "nothing past the cap");
    }

    /// @notice Kills TM28 (`pairedAfter = pairedSideTotal + funds`, i.e. the
    ///         deposit's own CDT counted as paired). A pure-CDT deposit equal to
    ///         the paired side must be refused at a 50% cap.
    function test_Kill_CapGate_CdtDepositNotCountedAsPaired() public {
        _wireCap(0.5e18);
        _enter(ALICE, 0, 100e18);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        v[0] = 100e18;
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.CapExceeded.selector, 100e18, 100e18, 0.5e18));
        tr.enterVault(BOB, 100e18, 0, a, j, v, bytes32(0));
    }

    // ------------------------------------------------------------------
    // HP-13 utilization clamp (TM23)
    // ------------------------------------------------------------------

    /// @notice Kills TM23 (the `u > wad` clamp dropped). The comment calls the
    ///         clamp "defensive (floor guarantees u <= 1e18)", but the STEP-2b
    ///         floor only applies once `cumulativePairedDeposited > 0`. Public
    ///         swaps made BEFORE the first paired LP deposit grow
    ///         `cumulativePairedSwappedIn` unbounded; a later small deposit
    ///         makes u = swappedIn / deposited > 1. Without the clamp the
    ///         quoted fee exceeds MAX_USAGE_FEE (u = 9.9 -> ~4.6e17 = 46%).
    function test_Kill_UtilizationFee_ClampedWhenSwapsPrecedeFirstLpDeposit() public {
        vm.prank(OWNER);
        cdt.mint(address(tr), 1_000e18);
        vm.prank(BOB);
        tr.transmute(false, 100e18, BOB); // deposited == 0: no floor, accumulator += 99
        _enter(ALICE, 0, 10e18); // deposited = 10 < swappedIn = 99 -> u = 9.9
        assertGt(tr.cumulativePairedSwappedIn(), tr.cumulativePairedDeposited(), "precondition: u > 1");
        assertEq(tr.currentUtilizationFeeWad(), 5e16, "fee quote clamps at MAX_USAGE_FEE");
    }

    // ------------------------------------------------------------------
    // _burnShares over-burn guard (TM35)
    // ------------------------------------------------------------------

    /// @notice Kills TM35 (`vt > userBal` -> `vt > userBal + 1`). Exiting one
    ///         share more than held must fail with the guard's own error, not
    ///         an incidental underflow further down.
    function test_Kill_ExitOneMoreShareThanHeld_RevertsInsufficientShares() public {
        _enter(ALICE, 100e18, 0);
        uint256 held = tr.userTranches(ALICE, ASSET, false);
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = ASSET;
        v[0] = held + 1;
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.InsufficientShares.selector, held + 1, held));
        tr.exitVault(ALICE, ALICE, a, j, v, Transmuter.WithdrawAs.CDT);
    }
}

/// @notice 6-decimal paired asset (USDC). With pairedScale = 1e12, a mutant
///         that books CDT units where paired units belong is off by 1e12 -
///         invisible to every 18-decimal fixture.
contract TransmuterMoneyPathKill6DecTest is Test {
    Transmuter internal tr;
    MembraneToken internal cdt;
    KillUsdc6 internal usdc;
    KillRegistry internal reg;

    address internal constant OWNER = address(0xA11CE);
    address internal constant GOV = address(0xB0B);
    address internal constant CDP = address(0xCDD);
    address internal constant VAULT = address(0x7A17);

    function setUp() public {
        vm.warp(1 days);
        cdt = new MembraneToken("CDT", "CDT", OWNER);
        usdc = new KillUsdc6();
        Transmuter.TConfig memory c = Transmuter.TConfig({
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
        tr = new Transmuter(OWNER, GOV, c, IERC20(address(cdt)), IERC20(address(usdc)));
        reg = new KillRegistry();
        vm.startPrank(OWNER);
        cdt.grantRole(cdt.MINTER_ROLE(), OWNER);
        cdt.mint(CDP, 1_000e18);
        cdt.mint(VAULT, 1_000e18);
        tr.setCuratorRegistry(address(reg));
        vm.stopPrank();
        reg.setListed(VAULT, true);
        usdc.mint(address(tr), 10_000e6);
        vm.prank(CDP);
        cdt.approve(address(tr), type(uint256).max);
        vm.prank(VAULT);
        cdt.approve(address(tr), type(uint256).max);
    }

    /// @notice Kills TM25 (`drawnOf += cdtIn`). The HP-12/23 retire budget is
    ///         kept in PAIRED units; booking the CDT amount inflates a 6-dec
    ///         vault's budget by 1e12x.
    function test_Kill_DrawBudget_BookedInPairedUnits() public {
        uint256 before = usdc.balanceOf(VAULT);
        vm.prank(VAULT);
        tr.drawForVault(100e18);
        assertEq(usdc.balanceOf(VAULT) - before, 100e6, "vault receives 100 USDC");
        assertEq(tr.drawnOf(VAULT), 100e6, "budget booked in paired units");
    }

    /// @notice Kills TM15 (`deployedPairedAsset += amount`). Deployed paired is
    ///         paired units; the CDT input amount is 1e12x larger at 6 dec.
    function test_Kill_VenueOutflow_BookedInPairedUnits() public {
        vm.prank(OWNER);
        tr.setDeploymentVenue(CDP, true);
        vm.prank(CDP);
        tr.transmute(true, 100e18, CDP);
        assertEq(usdc.balanceOf(CDP), 100e6, "venue receives 100 USDC");
        assertEq(tr.deployedPairedAsset(), 100e6, "deployed paired in paired units");
    }
}
