// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DeployFullSystem} from "../../script/DeployFullSystem.s.sol";
import {FounderRevenue} from "../../contracts/FounderRevenue.sol";
import {Vesting} from "../../contracts/Vesting.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {DeployFullSystemAtSender} from "./DeployPegBorrowWiring.t.sol";

/// @notice INSTANCE REGRESSIONS on the REAL `DeployFullSystem` script (board
///         Q94), run the way the CI deploy-conformance simulation runs it.
///
///         R75, as the owner corrected it on 2026-11-19: "the Treasury address
///         should be created at deploy since no one owns it." Before, the
///         script read `PROTOCOL_TREASURY` from the environment, so the
///         treasury was whatever account the deployer named.
///
///         Founder migration, same ruling: "Allow the founder address to be
///         able to migrate itself through a 2 step process." The two steps
///         exist already (`Vesting`, `FounderRevenue`). These tests prove that
///         they still work after every organ is renounced, and that the money
///         follows the new address.
contract DeployQ94ConformanceTest is Test {
    address internal constant SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;
    /// @dev An account the deployer might have named. It must NOT become the treasury.
    address internal constant ENV_TREASURY = 0x00000000000000000000000000000000DeaDBeef;
    address internal constant NEW_FOUNDER = address(0xF0F0F0F0);
    address internal constant STRANGER = address(0x5757);
    bytes32 internal constant WETH = bytes32("WETH");

    DeployFullSystem.Sys internal s;
    address[] internal created;

    function setUp() public {
        // If the script still reads this value, the treasury is this account.
        vm.setEnv("PROTOCOL_TREASURY", vm.toString(ENV_TREASURY));
        vm.etch(SENDER, address(new DeployFullSystemAtSender()).code);
        uint64 nonceBefore = vm.getNonce(SENDER);
        DeployFullSystemAtSender(SENDER).deploySelf();
        uint64 nonceAfter = vm.getNonce(SENDER);
        s = DeployFullSystemAtSender(SENDER).deployed();
        for (uint64 n = nonceBefore; n < nonceAfter; ++n) {
            created.push(vm.computeCreateAddress(SENDER, n));
        }
    }

    // -----------------------------------------------------------------
    // R75 — the treasury is a contract created at deploy that nobody owns
    // -----------------------------------------------------------------

    /// @dev Attacker direction: whoever can name the treasury receives every
    ///      unsold frozen custody clone. Nobody may name it.
    function test_R75_DeployedTreasury_IsCreatedByTheDeploy_NotNamedByAnyone() public view {
        address treasury = s.cdp.protocolTreasury();
        assertTrue(treasury != ENV_TREASURY, "the environment must not choose the treasury");
        assertGt(treasury.code.length, 0, "the treasury is a contract");
        bool byDeploy;
        for (uint256 i = 0; i < created.length; ++i) {
            if (created[i] == treasury) byDeploy = true;
        }
        assertTrue(byDeploy, "the deploy itself created the treasury");
    }

    /// @dev The treasury is bound to this Cdp and has no owner of its own.
    function test_R75_DeployedTreasury_IsBoundToTheCdp_AndHasNoOwner() public view {
        address treasury = s.cdp.protocolTreasury();
        (bool ok, bytes memory ret) = treasury.staticcall(abi.encodeWithSignature("cdp()"));
        assertTrue(ok && ret.length == 32, "treasury.cdp() exists");
        assertEq(abi.decode(ret, (address)), address(s.cdp), "treasury is bound to the deployed Cdp");
        (ok, ret) = treasury.staticcall(abi.encodeWithSignature("owner()"));
        assertFalse(ok && ret.length == 32, "the treasury has no owner");
        (ok, ret) = treasury.staticcall(abi.encodeWithSignature("governance()"));
        assertFalse(ok && ret.length == 32, "the treasury has no governance");
    }

    // -----------------------------------------------------------------
    // Founder migration, after every organ is renounced
    // -----------------------------------------------------------------

    /// @dev Renounce every created contract that the deployer still owns.
    ///      Returns how many were renounced.
    function _renounceEveryOrgan() internal returns (uint256 renounced) {
        for (uint256 i = 0; i < created.length; ++i) {
            address a = created[i];
            if (a.code.length == 0) continue;
            (bool ok, bytes memory ret) = a.staticcall(abi.encodeWithSignature("owner()"));
            if (!ok || ret.length != 32 || abi.decode(ret, (address)) != SENDER) continue;
            vm.prank(SENDER);
            (bool done,) = a.call(abi.encodeWithSignature("renounceOwnership()"));
            if (!done) {
                // Known and open: board defect R23. `TwalOracle`,
                // `UniswapV3SellWallRouter` and `DeploymentVaultFactory` never
                // set `_initialized`, so they cannot be renounced. The
                // `OracleTemplateFactory` owner is immutable by design and
                // loses its power at `freezeRegistration`. None of the four
                // is on a path that pays the founder.
                emit log_named_address("cannot be renounced (R23 or by design)", a);
                continue;
            }
            ++renounced;
        }
    }

    function _moveFounder(address from, address to) internal {
        // Step 1 of 2, on each contract: the current founder proposes.
        vm.startPrank(from);
        s.vesting.proposeFounderTransfer(to);
        s.founderRevenue.proposeOwnerTransfer(to);
        vm.stopPrank();
        assertEq(s.vesting.founder(), from, "one step alone moves nothing (vest)");
        assertEq(s.founderRevenue.owner(), from, "one step alone moves nothing (revenue)");
        // Step 2 of 2: the new address accepts.
        vm.startPrank(to);
        s.vesting.acceptFounderTransfer();
        s.founderRevenue.acceptOwnerTransfer();
        vm.stopPrank();
    }

    /// @dev Effect, not announcement: after the move the vested MBRN and the
    ///      revenue skim reach the NEW address, and the old one gets nothing.
    ///      Attacker direction: a third party wants to take the founder seat,
    ///      and the old key wants to keep drawing after it handed over.
    function test_Founder_MovesItself_InTwoSteps_AfterEveryOrganIsRenounced() public {
        address oldFounder = s.vesting.founder();
        assertEq(s.founderRevenue.owner(), oldFounder, "one founder address at deploy");
        assertEq(s.revdist.founderRevenueRecipient(), address(s.founderRevenue), "the skim pays the vault");

        // A supply and some revenue, set up while the deployer is still the token admin.
        vm.startPrank(SENDER);
        s.mbrn.grantRole(s.mbrn.MINTER_ROLE(), SENDER);
        s.mbrn.mint(address(0xCAFE), 1_000_000e18);
        s.cdt.grantRole(s.cdt.MINTER_ROLE(), SENDER);
        s.cdt.mint(address(s.revdist), 10_000e18);
        vm.stopPrank();

        uint256 renounced = _renounceEveryOrgan();
        assertGe(renounced, 14, "the organs were renounced");
        // Every organ that holds or pays founder money is renounced.
        assertEq(s.vesting.owner(), address(0), "vesting is renounced");
        assertEq(s.revdist.owner(), address(0), "the revenue distributor is renounced");
        assertEq(s.cdp.owner(), address(0), "the Cdp is renounced");
        assertEq(s.debt.owner(), address(0), "Debt is renounced");
        assertEq(s.transmuter.owner(), address(0), "the Transmuter is renounced");
        assertEq(s.disco.owner(), address(0), "the Disco is renounced");

        // A stranger cannot take the seat. The deployer cannot either.
        vm.prank(STRANGER);
        vm.expectRevert(Vesting.NotFounder.selector);
        s.vesting.proposeFounderTransfer(STRANGER);
        vm.prank(SENDER);
        vm.expectRevert(FounderRevenue.NotOwner.selector);
        s.founderRevenue.proposeOwnerTransfer(SENDER);
        vm.prank(STRANGER);
        vm.expectRevert(Vesting.NotPendingFounder.selector);
        s.vesting.acceptFounderTransfer();

        _moveFounder(oldFounder, NEW_FOUNDER);
        assertEq(s.vesting.founder(), NEW_FOUNDER, "vest recipient moved");
        assertEq(s.founderRevenue.owner(), NEW_FOUNDER, "revenue vault owner moved");
        assertEq(s.vesting.pendingFounder(), address(0), "no pending founder left");
        assertEq(s.founderRevenue.pendingOwner(), address(0), "no pending owner left");

        // (1) The vest: MBRN is minted to the NEW founder. The old one is refused.
        vm.warp(uint256(s.vesting.founderVestStart()) + 365 days);
        uint256 expected = s.vesting.unlockedFounderFor(block.timestamp);
        assertGt(expected, 0, "something is unlocked after one year");
        vm.prank(oldFounder);
        vm.expectRevert(Vesting.NotFounder.selector);
        s.vesting.withdrawFounderUnlocked();
        uint256 oldMbrn = s.mbrn.balanceOf(oldFounder);
        vm.prank(NEW_FOUNDER);
        s.vesting.withdrawFounderUnlocked();
        assertEq(s.mbrn.balanceOf(NEW_FOUNDER), expected, "the new founder received the vested MBRN");
        assertEq(s.mbrn.balanceOf(oldFounder), oldMbrn, "the old founder received nothing");

        // (2) The skim: the REAL distributor pays 1 % to the vault, and only
        //     the new founder can take it out.
        vm.prank(address(s.cdp));
        s.revdist.recordRevenue(WETH, 10_000e18);
        uint256 vaultBefore = s.cdt.balanceOf(address(s.founderRevenue));
        s.revdist.distribute(WETH);
        uint256 skim = s.cdt.balanceOf(address(s.founderRevenue)) - vaultBefore;
        assertEq(skim, 10_000e18 * MembraneConstants.FOUNDER_REVENUE_RATIO / 1e18, "the skim reached the vault");
        assertGt(skim, 0, "and it is not zero");

        vm.prank(oldFounder);
        vm.expectRevert(FounderRevenue.NotOwner.selector);
        s.founderRevenue.withdrawToken(IERC20(address(s.cdt)), oldFounder, skim);
        uint256 oldCdt = s.cdt.balanceOf(oldFounder);
        vm.prank(NEW_FOUNDER);
        s.founderRevenue.withdrawToken(IERC20(address(s.cdt)), NEW_FOUNDER, skim);
        assertEq(s.cdt.balanceOf(NEW_FOUNDER), skim, "the new founder received the skim");
        assertEq(s.cdt.balanceOf(oldFounder), oldCdt, "the old founder received nothing");

        // (3) No contract the deploy created still names the old founder in
        //     any of the getters that can hold a person's address.
        string[7] memory getters = [
            "founder()",
            "pendingFounder()",
            "owner()",
            "pendingOwner()",
            "governance()",
            "founderRevenueRecipient()",
            "protocolTreasury()"
        ];
        for (uint256 i = 0; i < created.length; ++i) {
            address a = created[i];
            if (a.code.length == 0) continue;
            for (uint256 g = 0; g < getters.length; ++g) {
                (bool ok, bytes memory ret) = a.staticcall(abi.encodeWithSignature(getters[g]));
                if (ok && ret.length == 32) {
                    assertTrue(abi.decode(ret, (address)) != oldFounder, "a contract still names the old founder");
                }
            }
        }
    }
}
