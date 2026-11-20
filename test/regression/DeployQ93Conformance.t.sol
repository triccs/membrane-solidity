// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import {Test, Vm} from "forge-std/Test.sol";

import {DeployFullSystem} from "../../script/DeployFullSystem.s.sol";
import {Cdp} from "../../contracts/Cdp.sol";
import {ProtocolTreasury} from "../../contracts/ProtocolTreasury.sol";
import {MembraneConstants} from "../../contracts/lib/Constants.sol";
import {DeployFullSystemAtSender} from "./DeployPegBorrowWiring.t.sol";

/// @notice INSTANCE REGRESSIONS for four deploy-script defects (board Q93):
///         R65 (the script passed a 200 % maximum rate), R62 (Vesting had no
///         MBRN mint role, Auction had one and never mints), R75
///         (`protocolTreasury` was never set) and R76 (Staking and Governance
///         were deployed though ruled not in use).
///
///         Every test runs the REAL `DeployFullSystem` script the way the CI
///         deploy-conformance simulation runs it (see
///         `DeployPegBorrowWiring.t.sol` for why the script is etched at the
///         `--sender` address). No fixture mirrors the script here: a fixture
///         that wires the organs itself is how these stayed invisible to
///         `forge test`. The class detector for each is a `require` in the
///         script's `_assertConformance`, which the same simulation runs.
contract DeployQ93ConformanceTest is Test {
    address internal constant SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;
    bytes32 internal constant ROLE_GRANTED = keccak256("RoleGranted(bytes32,address,address)");

    DeployFullSystem.Sys internal s;
    /// @dev Every account the deploy granted MBRN `MINTER_ROLE` to.
    address[] internal mbrnMinters;
    /// @dev Every contract the deploy created from the sender's nonce.
    address[] internal created;

    function setUp() public {
        vm.etch(SENDER, address(new DeployFullSystemAtSender()).code);
        uint64 nonceBefore = vm.getNonce(SENDER);
        vm.recordLogs();
        DeployFullSystemAtSender(SENDER).deploySelf();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint64 nonceAfter = vm.getNonce(SENDER);
        s = DeployFullSystemAtSender(SENDER).deployed();

        bytes32 minter = s.mbrn.MINTER_ROLE();
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(s.mbrn)) continue;
            if (logs[i].topics.length != 4 || logs[i].topics[0] != ROLE_GRANTED) continue;
            if (logs[i].topics[1] != minter) continue;
            mbrnMinters.push(address(uint160(uint256(logs[i].topics[2]))));
        }
        for (uint64 n = nonceBefore; n < nonceAfter; ++n) {
            created.push(vm.computeCreateAddress(SENDER, n));
        }
    }

    // -----------------------------------------------------------------
    // R65 — maximum adaptive rate
    // -----------------------------------------------------------------

    /// @dev Owner, 2026-11-15: "Maximum rate 100 %." The hard cap the
    ///      timelocked path enforces is `MAX_INTEREST_RATE_BPS` (1e18).
    function test_R65_DeployedCdp_MaxRateIsOneHundredPercent() public view {
        (, uint256 maxAdaptiveRate,,) = s.cdp.ratesConfig();
        assertEq(maxAdaptiveRate, 1e18, "deployed maximum adaptive rate");
        assertEq(maxAdaptiveRate, MembraneConstants.MAX_INTEREST_RATE_BPS, "equals the code hard cap");
    }

    /// @dev The class: a constructor argument that skips the cap the
    ///      timelocked setter enforces (`Cdp._applyConfigChange`,
    ///      `cdp.max_adaptive_rate` and `cdp.base_interest_rate`).
    function test_R65_CdpConstructor_RejectsARateAboveTheHardCap() public {
        Cdp.ConstructorParams memory p = _params();
        p.maxAdaptiveRate = MembraneConstants.MAX_INTEREST_RATE_BPS + 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                Cdp.AffiliateFeeAboveCap.selector,
                MembraneConstants.MAX_INTEREST_RATE_BPS + 1,
                MembraneConstants.MAX_INTEREST_RATE_BPS
            )
        );
        new Cdp(p);

        p = _params();
        p.baseInterestRate = MembraneConstants.MAX_INTEREST_RATE_BPS + 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                Cdp.AffiliateFeeAboveCap.selector,
                MembraneConstants.MAX_INTEREST_RATE_BPS + 1,
                MembraneConstants.MAX_INTEREST_RATE_BPS
            )
        );
        new Cdp(p);

        // Positive control: the hard cap itself is accepted.
        p = _params();
        p.maxAdaptiveRate = MembraneConstants.MAX_INTEREST_RATE_BPS;
        Cdp ok = new Cdp(p);
        (, uint256 maxAdaptiveRate,,) = ok.ratesConfig();
        assertEq(maxAdaptiveRate, MembraneConstants.MAX_INTEREST_RATE_BPS, "hard cap accepted");
    }

    function _params() internal pure returns (Cdp.ConstructorParams memory p) {
        p.owner = address(0xA11CE);
        p.governance = address(0xB0B);
        p.collateral = address(0xC011);
        p.debtContract = address(0xDEB7);
        p.systemDiscounts = address(0xD15C);
        p.oracle = address(0x04AC1E);
        p.baseInterestRate = 3e16;
        p.maxAdaptiveRate = 1e18;
    }

    // -----------------------------------------------------------------
    // R62 — MBRN mint role
    // -----------------------------------------------------------------

    /// @dev Effect, not announcement: the founder's MBRN balance must move.
    ///      Before the fix `Vesting` held no `MINTER_ROLE` and this call
    ///      reverted inside the token.
    function test_R62_DeployedVesting_FounderWithdrawalMintsMbrn() public {
        // The founder vest is 9 % of the non-founder supply, so a supply is
        // needed. The deployer is the mock token's admin.
        vm.startPrank(SENDER);
        s.mbrn.grantRole(s.mbrn.MINTER_ROLE(), SENDER);
        s.mbrn.mint(address(0xCAFE), 1_000_000e18);
        vm.stopPrank();

        address founder = s.vesting.founder();
        vm.warp(uint256(s.vesting.founderVestStart()) + 365 days);
        uint256 expected = s.vesting.unlockedFounderFor(block.timestamp);
        assertGt(expected, 0, "something is unlocked after one year");

        uint256 balBefore = s.mbrn.balanceOf(founder);
        uint256 supplyBefore = s.mbrn.totalSupply();
        vm.prank(founder);
        s.vesting.withdrawFounderUnlocked();

        assertEq(s.mbrn.balanceOf(founder) - balBefore, expected, "founder received the unlocked MBRN");
        assertEq(s.mbrn.totalSupply() - supplyBefore, expected, "and it was minted, not moved");
    }

    /// @dev Auction sells MBRN that Disco already holds. It has no mint call,
    ///      so it must hold no mint right.
    function test_R62_DeployedAuction_HoldsNoMbrnMintRole() public view {
        assertFalse(s.mbrn.hasRole(s.mbrn.MINTER_ROLE(), address(s.auction)), "auction must not mint MBRN");
        assertTrue(s.mbrn.hasRole(s.mbrn.MINTER_ROLE(), address(s.vesting)), "vesting mints MBRN");
        assertTrue(s.mbrn.hasRole(s.mbrn.MINTER_ROLE(), address(s.points)), "points mints MBRN");
    }

    // -----------------------------------------------------------------
    // R75 — protocol treasury
    // -----------------------------------------------------------------

    /// @dev `Cdp.routeFrozenToBadDebt` hands an unsold frozen custody clone to
    ///      `protocolTreasury`, or to `owner` when that is unset. After the
    ///      owner renounces, `owner` is zero and `PositionCustody.detach`
    ///      reverts on zero, so the position could never be written off.
    ///      `setProtocolTreasury` is `onlyOwner`: it must be set at deploy.
    function test_R75_DeployedCdp_HasAProtocolTreasury_AndKeepsItAfterRenounce() public {
        address treasury = s.cdp.protocolTreasury();
        assertTrue(treasury != address(0), "deploy set the protocol treasury");

        vm.prank(SENDER);
        s.cdp.renounceOwnership();
        assertEq(s.cdp.owner(), address(0), "owner renounced");
        assertEq(s.cdp.protocolTreasury(), treasury, "treasury survives the renounce");
    }

    /// @dev The class: a recipient that has a simulation default. On chain id
    ///      1 the gate refuses the default founder. Q94 (owner 2026-11-19):
    ///      the treasury is no longer a named recipient. The deploy creates
    ///      it, and `DeployQ94Conformance.t.sol` pins that.
    function test_R75_MainnetGate_RefusesThePlaceholderFounder() public {
        RecipientGateHarness h = new RecipientGateHarness();
        address real = address(0xBEEF);
        // The deploy under test used the default, so this is the live placeholder.
        address simFounder = s.vesting.founder();
        assertEq(simFounder, h.simFounder(), "sim founder is the default");

        h.gate(31337, simFounder); // sims keep the default
        h.gate(1, real);
        vm.expectRevert(bytes("DEPLOY: FOUNDER env unset -- founder is the simulation placeholder"));
        h.gate(1, simFounder);
    }

    /// @dev Q94 class detector: the gate refuses a treasury that a person
    ///      named, a treasury with an owner, and a treasury of another Cdp.
    function test_R75_TreasuryGate_RefusesANamedOrOwnedTreasury() public {
        RecipientGateHarness h = new RecipientGateHarness();
        address cdp = address(s.cdp);
        address treasury = s.cdp.protocolTreasury();
        h.treasuryGate(cdp, treasury, treasury); // the deployed one passes

        vm.expectRevert(bytes("DEPLOY: cdp.protocolTreasury is not the ProtocolTreasury this deploy created"));
        h.treasuryGate(cdp, address(0xBEEF), treasury);
        vm.expectRevert(bytes("DEPLOY: cdp.protocolTreasury is not a contract"));
        h.treasuryGate(cdp, address(0xBEEF), address(0xBEEF));
        // A contract with an owner (the founder vault is one).
        address owned = address(s.founderRevenue);
        vm.expectRevert();
        h.treasuryGate(cdp, owned, owned);
        // A real ProtocolTreasury of ANOTHER Cdp.
        address other = address(new ProtocolTreasury(address(0xC0FFEE)));
        vm.expectRevert(bytes("DEPLOY: ProtocolTreasury is bound to another Cdp"));
        h.treasuryGate(cdp, other, other);
    }

    // -----------------------------------------------------------------
    // R76 — Staking and Governance are not in use
    // -----------------------------------------------------------------

    /// @dev The whole set of MBRN minters, read from the token's own
    ///      `RoleGranted` events during the deploy. A mint right on any
    ///      other contract fails this, whatever the contract is.
    function test_R76_DeployGrantsMbrnMintRole_ToPointsAndVestingOnly() public view {
        assertEq(mbrnMinters.length, 2, "exactly two MBRN minters");
        bool points;
        bool vesting;
        for (uint256 i = 0; i < mbrnMinters.length; ++i) {
            if (mbrnMinters[i] == address(s.points)) points = true;
            if (mbrnMinters[i] == address(s.vesting)) vesting = true;
        }
        assertTrue(points && vesting, "the two minters are PointsSystem and Vesting");
    }

    /// @dev No created contract answers the getter that only `Governance`
    ///      (`stakingVotingPower()`) or only `Staking` (`stakingTotals()`)
    ///      has. `Governance.castVote` takes voting power from the caller, so
    ///      a deployed instance is a vote anyone can win.
    function test_R76_DeployCreatesNoStakingAndNoGovernanceContract() public view {
        assertGt(created.length, 20, "the deploy created the organs from the sender");
        for (uint256 i = 0; i < created.length; ++i) {
            address a = created[i];
            if (a.code.length == 0) continue;
            (bool okG, bytes memory retG) = a.staticcall(abi.encodeWithSignature("stakingVotingPower()"));
            assertFalse(okG && retG.length == 32, "a Governance contract was deployed");
            (bool okS, bytes memory retS) = a.staticcall(abi.encodeWithSignature("stakingTotals()"));
            assertFalse(okS && retS.length >= 32, "a Staking contract was deployed");
        }
    }
}

/// @dev Exposes the script's recipient gates.
contract RecipientGateHarness is DeployFullSystem {
    function gate(uint256 chainId, address founder) external pure {
        _requireRealRecipients(chainId, founder);
    }

    function treasuryGate(address cdp, address treasury, address expected) external view {
        _requireOwnerlessTreasury(cdp, treasury, expected);
    }

    function simFounder() external pure returns (address) {
        return SIM_FOUNDER;
    }
}
