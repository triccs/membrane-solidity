// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RealWiringFixture, RW_Oracle} from "./RealWiringFixture.sol";
import {Transmuter} from "../contracts/Transmuter.sol";
import {CuratorRegistry} from "../contracts/CuratorRegistry.sol";
import {CuratorAllocator} from "../contracts/CuratorAllocator.sol";
import {CuratorVaultFactory} from "../contracts/CuratorVaultFactory.sol";
import {CuratorVault} from "../contracts/vaults/CuratorVault.sol";
import {RedemptionEngine} from "../contracts/RedemptionEngine.sol";

/// @dev An Oracle whose every read reverts (a bricked feed).
contract RevertingOracle {
    function getPrice(bytes32) external pure returns (uint256, uint256) {
        revert("oracle down");
    }

    function isPriceSafe(bytes32) external pure returns (bool) {
        revert("oracle down");
    }
}

/// @title  TransmuterDepegBreakerTest
/// @notice Owner ruling T25 (2026-10-10): public USDC→CDT closes while USDC is
///         more than 1% under peg, or its price is unsafe or unavailable. Carry
///         recalls are never blocked and stay fee-free. CAPITAL_LOSS_SURFACE
///         T25-A1 / T25-A2.
///
///         Real Transmuter + real CuratorVault (factory-minted, listed in a real
///         CuratorRegistry) — the recall leg is NOT a mock seam. The breaker
///         reads the fixture's `RW_Oracle`, keyed by the address-cast of USDC.
///
///         N10 direction: an attacker wants the breaker OPEN during a depeg (buy
///         $0.87 USDC's worth of LP CDT at par). Every "closed" test below drives
///         that direction and asserts the CDT the attacker would have received
///         did not move. The opposite failure (breaker blocks a recall) is
///         driven by `test_T25_recall_passesDuringDepeg_feeFree`.
contract TransmuterDepegBreakerTest is RealWiringFixture {
    CuratorRegistry internal registry;
    CuratorAllocator internal allocator;
    CuratorVaultFactory internal curatorFactory;
    RedemptionEngine internal redemptionEngine;
    CuratorVault internal vault;

    address internal constant LP = address(0x1F1F);
    address internal constant BUYER = address(0xB1B1);
    address internal constant CAROL = address(0xCA201);
    bytes32 internal usdcKey;

    function setUp() public override {
        super.setUp();
        usdcKey = bytes32(uint256(uint160(address(usdc))));

        curatorFactory = new CuratorVaultFactory();
        registry = new CuratorRegistry(OWNER, GOV, IERC20(address(cdt)));
        allocator = new CuratorAllocator(registry, address(cdt), address(usdc));
        CuratorVault.CoreParams memory p = CuratorVault.CoreParams({
            owner: OWNER,
            asset: address(usdc),
            name: "Curator USDC Vault",
            symbol: "cvUSDC",
            cdt: address(cdt),
            registry: address(registry),
            drawTracker: address(transmuter),
            revenueDistributor: address(revdist),
            timelock: 1 days,
            bufferTargetWad: 1e17
        });
        vault = CuratorVault(payable(curatorFactory.createCuratorVault(p, bytes32(uint256(1)))));
        redemptionEngine =
            new RedemptionEngine(address(registry), address(cdt), address(usdc), address(transmuter));

        vm.startPrank(OWNER);
        registry.initialize(
            address(revdist), address(curatorFactory), address(redemptionEngine), address(allocator)
        );
        transmuter.setCuratorRegistry(address(registry));
        vault.setCdpContract(address(cdp));
        vm.stopPrank();
        registry.list(address(vault));

        // Deep inventory on both sides: CDT for buyers, USDC LP for floor room.
        _seedTranche(LP, WETH, false, 1_000_000e18);
        _seedPairedInventory(LP, WETH, 1_000_000e18);

        vm.prank(OWNER);
        usdc.mint(BUYER, 1_000e18);
        vm.prank(BUYER);
        usdc.approve(address(transmuter), type(uint256).max);
    }

    function _wire() internal {
        vm.prank(OWNER);
        transmuter.setPairedPriceOracle(address(oracle));
    }

    function _breaker(uint256 price) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(Transmuter.PairedDepegBreaker.selector, price);
    }

    /// @dev Public buy that must revert with `err`; asserts no CDT and no USDC
    ///      moved (the attacker's gain is zero, not merely "a revert happened").
    function _assertBuyBlocked(bytes memory err) internal {
        uint256 cdtBefore = cdt.balanceOf(BUYER);
        uint256 usdcBefore = usdc.balanceOf(BUYER);
        uint256 swappedBefore = transmuter.cumulativePairedSwappedIn();
        vm.prank(BUYER);
        vm.expectRevert(err);
        transmuter.transmute(false, 100e18, BUYER);
        assertEq(cdt.balanceOf(BUYER), cdtBefore, "no CDT left the pool");
        assertEq(usdc.balanceOf(BUYER), usdcBefore, "no USDC entered the pool");
        assertEq(transmuter.cumulativePairedSwappedIn(), swappedBefore, "floor accumulator unchanged");
    }

    // =================================================================
    // Artifact 1 — a depegged USDC price blocks a public buy
    // =================================================================

    /// @notice SVB case (USDC $0.87, 2023-03-11) and the 1% edge: closed below
    ///         0.99, open at exactly 0.99.
    function test_T25_publicBuy_revertsBelowFloor() public {
        _wire();
        oracle.setPrice(usdcKey, 0.87e18);
        _assertBuyBlocked(_breaker(0.87e18));

        oracle.setPrice(usdcKey, 0.99e18 - 1);
        _assertBuyBlocked(_breaker(0.99e18 - 1));
    }

    function test_T25_publicBuy_openAtFloorAndAbove() public {
        _wire();
        uint256[2] memory prices = [uint256(0.99e18), 1e18];
        for (uint256 i = 0; i < 2; i++) {
            oracle.setPrice(usdcKey, prices[i]);
            uint256 cdtBefore = cdt.balanceOf(BUYER);
            vm.prank(BUYER);
            (uint256 received, uint256 fee) = transmuter.transmute(false, 100e18, BUYER);
            assertGt(fee, 0, "public buy still pays the usage fee");
            assertEq(received + fee, 100e18, "1:1 less fee");
            assertEq(cdt.balanceOf(BUYER) - cdtBefore, received, "CDT balance delta == received");
        }
    }

    /// @notice Q10: an unsafe price closes the breaker even when it reads par.
    function test_T25_publicBuy_revertsWhenUnsafe() public {
        _wire();
        oracle.setPrice(usdcKey, 1e18);
        oracle.setSafe(false);
        _assertBuyBlocked(_breaker(0));
    }

    /// @notice Fail-closed: no oracle wired ⇒ no price ⇒ closed.
    function test_T25_publicBuy_revertsWhenUnwired() public {
        assertEq(transmuter.pairedPriceOracle(), address(0));
        _assertBuyBlocked(_breaker(0));
    }

    /// @notice A bricked feed (every read reverts) closes, never opens.
    function test_T25_publicBuy_revertsWhenOracleReverts() public {
        RevertingOracle bad = new RevertingOracle();
        vm.prank(OWNER);
        transmuter.setPairedPriceOracle(address(bad));
        _assertBuyBlocked(_breaker(0));
    }

    /// @notice The breaker gates only USDC→CDT. The CDP's CDT→USDC leg is not a
    ///         depeg channel and stays open.
    function test_T25_cdtToPaired_unaffected() public {
        _wire();
        oracle.setPrice(usdcKey, 0.87e18);
        vm.prank(OWNER);
        cdt.mint(address(cdp), 100e18);
        uint256 before = usdc.balanceOf(BOB);
        vm.startPrank(address(cdp));
        cdt.approve(address(transmuter), 100e18);
        transmuter.transmute(true, 100e18, BOB);
        vm.stopPrank();
        assertEq(usdc.balanceOf(BOB) - before, 100e18, "CDP CDT->USDC fee-free and open");
    }

    // =================================================================
    // Artifact 2 — a recall still passes during a depeg
    // =================================================================

    /// @notice The LE recall on a real paired CuratorVault converts through
    ///         `convertForCarry`: not breaker-gated, fee-free (usage_fee is 1%
    ///         in the fixture), CDT to the LE at 1:1, and it still counts
    ///         against the LP floor.
    function test_T25_recall_passesDuringDepeg_feeFree() public {
        _wire();
        oracle.setPrice(usdcKey, 0.87e18);
        _assertBuyBlocked(_breaker(0.87e18)); // the public side IS closed

        vm.prank(OWNER);
        usdc.mint(ALICE, 1_000e18);
        vm.startPrank(ALICE);
        usdc.approve(address(allocator), 1_000e18);
        allocator.allocate(address(vault), 1_000e18);
        vm.stopPrank();

        address le = vault.liquidationEngine();
        uint256 leBefore = cdt.balanceOf(le);
        uint256 swappedBefore = transmuter.cumulativePairedSwappedIn();
        uint256 trUsdcBefore = usdc.balanceOf(address(transmuter));
        uint256 sharesBefore = vault.balanceOf(ALICE);

        vm.prank(le);
        vault.repayUserDebt(ALICE, 100e18);

        assertEq(cdt.balanceOf(le) - leBefore, 100e18, "recall delivered in full, no usage fee");
        assertEq(usdc.balanceOf(address(transmuter)) - trUsdcBefore, 100e18, "USDC entered the pool");
        assertEq(
            transmuter.cumulativePairedSwappedIn() - swappedBefore, 100e18, "LP floor accumulator charged"
        );
        assertLt(vault.balanceOf(ALICE), sharesBefore, "user's shares burned for the recall");
    }

    /// @notice The seam itself, called by the listed vault in a deep depeg:
    ///         fee-free 1:1 with a 1% usage fee configured, CDT to the vault.
    ///         `settleProtocolPayment` uses this same call.
    function test_T25_convertForCarry_listedVault_feeFreeInDepeg() public {
        _wire();
        oracle.setPrice(usdcKey, 0.5e18);
        vm.prank(OWNER);
        usdc.mint(address(vault), 10e18);
        uint256 before = cdt.balanceOf(address(vault));
        vm.startPrank(address(vault));
        usdc.approve(address(transmuter), 10e18);
        uint256 out = transmuter.convertForCarry(10e18);
        vm.stopPrank();
        assertEq(out, 10e18, "fee-free 1:1");
        assertEq(cdt.balanceOf(address(vault)) - before, 10e18, "CDT to the vault, not elsewhere");
    }

    // =================================================================
    // The carry seam's own gates (N12: arbitrary caller reverts)
    // =================================================================

    function test_T25_convertForCarry_arbitraryCallerReverts() public {
        vm.prank(BUYER);
        vm.expectRevert(abi.encodeWithSelector(Transmuter.NotListedVault.selector, BUYER));
        transmuter.convertForCarry(1e18);
    }

    /// @notice The seam keeps the STEP-2b LP floor (it has no drawnOf budget).
    function test_T25_convertForCarry_respectsLpFloor() public {
        uint256 room = transmuter.cumulativePairedDeposited() - transmuter.cumulativePairedSwappedIn();
        vm.prank(OWNER);
        usdc.mint(address(vault), room + 1);
        vm.startPrank(address(vault));
        usdc.approve(address(transmuter), room + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                Transmuter.ExceedsUsdcLpFloor.selector,
                transmuter.cumulativePairedSwappedIn() + room + 1,
                transmuter.cumulativePairedDeposited()
            )
        );
        transmuter.convertForCarry(room + 1);
        vm.stopPrank();
    }

    // =================================================================
    // T26 / R32 — the over-proportional CDT leg of an exit
    // =================================================================

    /// @notice In a depeg, `WithdrawAs.CDT` settles PROPORTIONAL (it does not
    ///         revert — TrancheVault/LqBidderVault exit with CDT); with USDC on
    ///         peg it pays all CDT. Attacker direction: deposit $0.87 USDC,
    ///         exit at par in LP CDT (R32). Asserted on balance deltas.
    function test_T26_exitCdt_settlesProportionalInDepeg() public {
        _wire();
        // Pool: 1,000,000 CDT + 1,000,000 USDC (setUp). CAROL enters with USDC.
        _seedPairedInventory(CAROL, WETH, 1_000e18);
        uint256 vt = transmuter.userTranches(CAROL, WETH, false);

        oracle.setPrice(usdcKey, 0.87e18);
        uint256 cdtBefore = cdt.balanceOf(CAROL);
        uint256 usdcBefore = usdc.balanceOf(CAROL);
        _exit(CAROL, vt / 2);
        uint256 gotCdt = cdt.balanceOf(CAROL) - cdtBefore;
        uint256 gotUsdc = usdc.balanceOf(CAROL) - usdcBefore;
        assertApproxEqAbs(gotCdt + gotUsdc, 500e18, 2, "full stake delivered");
        assertLt(gotCdt, 500e18, "depeg: no all-CDT exit");
        assertGt(gotUsdc, 0, "depeg: the paired share is paid in USDC");
        // proportional: CDT share ~= cdtFree / (cdtFree + paired) ~= 1/2
        assertApproxEqRel(gotCdt, 250e18, 0.01e18, "depeg: CDT leg is the proportional share");

        oracle.setPrice(usdcKey, 1e18);
        cdtBefore = cdt.balanceOf(CAROL);
        usdcBefore = usdc.balanceOf(CAROL);
        _exit(CAROL, transmuter.userTranches(CAROL, WETH, false));
        assertApproxEqAbs(cdt.balanceOf(CAROL) - cdtBefore, 500e18, 2, "peg: all-CDT exit");
        assertEq(usdc.balanceOf(CAROL), usdcBefore, "peg: no USDC paid");
    }

    function _exit(address who, uint256 vt) internal {
        bytes32[] memory a = new bytes32[](1);
        bool[] memory j = new bool[](1);
        uint256[] memory v = new uint256[](1);
        a[0] = WETH;
        v[0] = vt;
        vm.prank(who);
        transmuter.exitVault(who, who, a, j, v, Transmuter.WithdrawAs.CDT);
    }

    // =================================================================
    // Wiring: SET-ONCE, owner-only, no zero
    // =================================================================

    function test_T25_setPairedPriceOracle_setOnceOwnerOnly() public {
        vm.prank(BUYER);
        vm.expectRevert();
        transmuter.setPairedPriceOracle(address(oracle));

        vm.prank(OWNER);
        vm.expectRevert();
        transmuter.setPairedPriceOracle(address(0));

        _wire();
        assertEq(transmuter.pairedPriceOracle(), address(oracle));

        RW_Oracle other = new RW_Oracle();
        vm.prank(OWNER);
        vm.expectRevert(Transmuter.AlreadyWired.selector);
        transmuter.setPairedPriceOracle(address(other));
    }

    function test_T25_floorConstant() public view {
        assertEq(transmuter.PAIRED_DEPEG_FLOOR_WAD(), 0.99e18);
    }
}
