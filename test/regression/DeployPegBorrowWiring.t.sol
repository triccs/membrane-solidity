// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DeployFullSystem} from "../../script/DeployFullSystem.s.sol";
import {Cdp} from "../../contracts/Cdp.sol";
import {Oracle} from "../../contracts/Oracle.sol";
import {Transmuter} from "../../contracts/Transmuter.sol";
import {MembraneToken} from "../../contracts/lib/Tokenfactory.sol";
import {CdpInternal} from "../../contracts/lib/CdpInternal.sol";
import {IUniswapV3Pool} from "../../contracts/interfaces/IUniswapV3.sol";

/// @dev The REAL deploy script, run from the CI `--sender` address. Its code
///      is etched AT that address and `run()` is entered by an external
///      self-call, so (a) the script's `msg.sender` / `owner` is the sender and
///      (b) every CREATE comes from the sender's nonce, which is what the
///      script's Debt->CDP address prediction assumes. Neither holds when the
///      script runs from its own address inside `forge test`: under
///      `dynamic_test_linking` a `new X` is a `vm.deployCode`, which CREATEs
///      from the calling contract rather than the broadcaster; and
///      `vm.startBroadcast` refuses to run under a prank.
contract DeployFullSystemAtSender is DeployFullSystem {
    function deploySelf() external {
        this.run();
    }
}

/// @dev A V3 pool whose `observe` always reverts, so the REAL Oracle drops to
///      its operator-fallback tier (`_readUniswap`'s try/catch). Stands in for
///      checklist item C (real V3 pools), which the sim cannot encode.
contract ObserveRevertsPool {
    function observe(uint32[] calldata) external pure returns (int56[] memory, uint160[] memory) {
        revert("no pool in sim");
    }
}

/// @notice Q26-V1 / Q41-M1 (board 2026-10-28): `DeployFullSystem` never called
///         `Cdp.setTransmuterForPeg`, so on every deployment the script
///         produced, `increaseDebt(..., pegDebt=true)` reverted
///         `TransmuterNotWired` (Cdp `_increaseDebt` STEP 1).
///
///         INSTANCE REGRESSION (bug-to-hardening N1). Runs the REAL deploy
///         script, not a fixture that mirrors it. `RealWiringFixture` called
///         `setTransmuterForPeg` itself to make the seam testable, which is
///         exactly how the script's omission stayed invisible to
///         `forge test`. The class detector is the `_assertConformance`
///         require in the script, run in CI by the deploy-conformance sim.
///
///         The only things added on top of the deploy are the checklist
///         steps the script says it cannot encode: a price source for the
///         collateral (C), token balances (A/I) and Transmuter LP inventory.
///         Every contract on the borrow path is the deployed one.
contract DeployPegBorrowWiringTest is Test {
    /// @dev The `--sender` CI passes to the deploy-conformance sim.
    address internal constant SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;
    address internal constant ALICE = address(0xA11CE);
    address internal constant LP = address(0x1B);
    bytes32 internal constant WETH = bytes32("WETH");

    DeployFullSystem.Sys internal s;
    MembraneToken internal usdc;

    function setUp() public {
        vm.etch(SENDER, address(new DeployFullSystemAtSender()).code);
        DeployFullSystemAtSender(SENDER).deploySelf();
        s = DeployFullSystemAtSender(SENDER).deployed();
        usdc = MembraneToken(s.pairedAsset);

        // Checklist C: a price for the collateral through the REAL Oracle's
        // operator-fallback tier.
        address pool = address(new ObserveRevertsPool());
        vm.prank(SENDER);
        s.oracle.addAsset(
            WETH,
            Oracle.OracleSource({
                uniswapPool: IUniswapV3Pool(pool),
                twapSecs: 3600,
                uniswapInverted: false,
                decimals: 18,
                isUsdPar: false
            })
        );
        vm.prank(s.oracle.governance());
        s.oracle.setFallbackPrice(WETH, 2000e18);

        // Checklist A/I: balances. The deployer is the mock tokens' admin.
        vm.startPrank(SENDER);
        s.wethToken.grantRole(s.wethToken.MINTER_ROLE(), SENDER);
        usdc.grantRole(usdc.MINTER_ROLE(), SENDER);
        s.wethToken.mint(ALICE, 100e18);
        usdc.mint(LP, 200_000e18);
        vm.stopPrank();

        // Transmuter paired-side inventory: an LP enters the senior WETH
        // tranche with USDC, the way a real LP would.
        vm.startPrank(LP);
        usdc.approve(address(s.transmuter), type(uint256).max);
        bytes32[] memory assets = new bytes32[](1);
        bool[] memory juniors = new bool[](1);
        uint256[] memory amounts = new uint256[](1);
        assets[0] = WETH;
        amounts[0] = 200_000e18;
        s.transmuter.enterVault(LP, 0, 200_000e18, assets, juniors, amounts, bytes32(0));
        vm.stopPrank();
    }

    function test_DeployedSystem_WiresPegTransmuter() public view {
        assertEq(address(s.cdp.transmuterForPeg()), address(s.transmuter), "deploy wired the peg Transmuter");
    }

    /// @dev N10 direction: there is no attacker here; the failure is a
    ///      liveness loss (every peg borrow reverts). Both sides of the swap
    ///      are asserted so a borrow that "succeeds" without the CDT actually
    ///      crossing into the Transmuter would also fail this test.
    function test_DeployedSystem_PegBorrow_EndToEnd() public {
        uint256 borrow = 50_000e18;

        vm.startPrank(ALICE);
        s.wethToken.approve(address(s.cdp), type(uint256).max);
        CdpInternal.Fund[] memory funds = new CdpInternal.Fund[](1);
        funds[0] = CdpInternal.Fund({denom: WETH, amount: 100e18});
        uint256 pid = s.cdp.deposit(0, ALICE, funds);
        vm.stopPrank();

        uint256 aliceUsdcBefore = usdc.balanceOf(ALICE);
        uint256 aliceCdtBefore = s.cdt.balanceOf(ALICE);
        uint256 tmCdtBefore = s.cdt.balanceOf(address(s.transmuter));
        uint256 tmUsdcBefore = usdc.balanceOf(address(s.transmuter));

        vm.prank(ALICE);
        s.cdp.increaseDebt(pid, WETH, borrow, /*pegDebt=*/ true);

        // CDP minted CDT to itself and swapped it through the deployed
        // Transmuter fee-exempt (caller is `config.cdp_contract`); the
        // borrower is paid in the paired asset, 1:1 (both 18 decimals here).
        assertEq(usdc.balanceOf(ALICE), aliceUsdcBefore + borrow, "borrower received paired asset");
        assertEq(s.cdt.balanceOf(ALICE), aliceCdtBefore, "borrower received no CDT on the peg path");
        assertEq(s.cdt.balanceOf(address(s.cdp)), 0, "CDP kept no CDT");
        assertEq(s.cdt.balanceOf(address(s.transmuter)), tmCdtBefore + borrow, "Transmuter absorbed the CDT");
        assertEq(usdc.balanceOf(address(s.transmuter)), tmUsdcBefore - borrow, "Transmuter paid out paired");
        assertEq(s.cdp.positionDebt(pid), borrow, "debt booked at face value");
    }
}
