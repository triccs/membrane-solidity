// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {KeeperScheduledWorkBinding as Binding} from "../contracts/lib/KeeperScheduledWorkBinding.sol";
import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IKeeperWorkRootLedger} from "../contracts/interfaces/IKeeperWorkRootLedger.sol";
import {ScheduledOneShot4626} from "../contracts/vaults/ScheduledOneShot4626.sol";
import {ScheduledOneShot4626Factory} from "../contracts/vaults/ScheduledOneShot4626Factory.sol";
import {KeeperWorkRootLedger} from "../contracts/vaults/KeeperWorkRootLedger.sol";
import {
    KeeperScheduledWorkExecutionHarness,
    KeeperScheduledBindingProbe
} from "./helpers/KeeperScheduledWorkExecutionHarness.sol";
import {SOSToken, SOSVenue} from "./ScheduledOneShot4626Family.t.sol";

/// @dev External token boundary double; callback attempts do not replace an in-repo contract.
contract BindingCallbackAsset is ERC20 {
    address public callbackTarget;
    bytes public callbackData;
    bool private _calling;
    bool public blocked;
    bytes4 public failure;

    constructor() ERC20("Callback asset", "CB") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function arm(address target, bytes calldata data) external {
        callbackTarget = target;
        callbackData = data;
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);
        if (callbackTarget != address(0) && !_calling) {
            _calling = true;
            (bool ok, bytes memory result) = callbackTarget.call(callbackData);
            blocked = !ok;
            if (result.length >= 4) failure = bytes4(result);
            _calling = false;
        }
    }
}

/// @dev External venue boundary only: the inherited request burns its caller's shares.
///      Hooking that existing ERC20 burn avoids copying the venue request implementation.
contract BindingRequestCallbackVenue is SOSVenue {
    address public callbackTarget;
    bytes public callbackData;
    bool private _calling;
    bool public blocked;
    bytes4 public failure;

    constructor(IERC20 underlying_) SOSVenue(underlying_) {}

    function arm(address target, bytes calldata data) external {
        callbackTarget = target;
        callbackData = data;
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);
        if (from != address(0) && to == address(0) && callbackTarget != address(0) && !_calling) {
            _calling = true;
            (bool ok, bytes memory result) = callbackTarget.call(callbackData);
            blocked = !ok;
            if (result.length >= 4) failure = bytes4(result);
            _calling = false;
        }
    }
}

/// @notice Test-authorized demand/basis, not a production demand producer or economic policy.
contract KeeperScheduledWorkBindingTest is Test {
    bytes32 private constant D = keccak256("authenticated-demand");
    bytes32 private constant D2 = keccak256("another-authenticated-demand");
    address private constant KEEPER = address(0xBEEF);
    SOSToken private asset;
    SOSVenue private venue;
    ScheduledOneShot4626Factory private factory;
    KeeperScheduledWorkExecutionHarness private controller;
    ScheduledOneShot4626 private child;
    IAsyncExitLedger private ledger;

    function setUp() public {
        vm.warp(1_000_000);
        asset = new SOSToken();
        venue = new SOSVenue(asset);
        factory = new ScheduledOneShot4626Factory(keccak256("scheduled-family"), 1);
        controller = new KeeperScheduledWorkExecutionHarness(address(factory), address(venue), address(asset));
        child = ScheduledOneShot4626(factory.createTerminal(address(controller), address(venue), address(asset)));
        controller.activate();
        ledger = IAsyncExitLedger(child.asyncExitLedger());
        asset.mint(address(this), 1000e18);
        asset.approve(address(controller), 1000e18);
        controller.fundAndDeposit(1000e18);
    }

    function test_ConstructorPinsActivationAndStableRootExcludeBindings() public {
        assertEq(controller.child(), address(child));
        assertTrue(factory.isFactoryTerminal(address(child)));
        assertEq(child.controller(), address(controller));
        assertEq(ledger.vault(), address(child));
        assertEq(controller.work().vault(), address(controller));
        (bytes32 root, bool added) = controller.admit(D, 700e18, 600e18);
        assertTrue(added);
        assertEq(
            root,
            keccak256(
                abi.encode(keccak256("membrane.keeper-scheduled-work.root.v1"), block.chainid, address(controller), D)
            )
        );
        assertFalse(controller.work().root(root).exists);
        vm.expectRevert(Binding.AlreadyConfigured.selector);
        controller.activate();
    }

    function test_AdmissionExactOnceConflictsAndKeeperCannotChooseBasis() public {
        (bytes32 root,) = controller.admit(D, 700e18, 600e18);
        (bytes32 same, bool added) = controller.admit(D, 700e18, 600e18);
        assertEq(root, same);
        assertFalse(added);
        bytes32 beforeHash = keccak256(abi.encode(controller.demand(D)));
        vm.expectRevert(Binding.DemandConflict.selector);
        controller.admit(D, 701e18, 600e18);
        vm.expectRevert(Binding.DemandConflict.selector);
        controller.admit(D, 700e18, 601e18);
        vm.prank(KEEPER);
        vm.expectRevert(KeeperScheduledWorkExecutionHarness.OnlyTestAuthorizer.selector);
        controller.admit(D2, 1, 1);
        assertEq(beforeHash, keccak256(abi.encode(controller.demand(D))));
        assertEq(ledger.ticketCount(), 0);
    }

    function test_OpaqueZeroDemandIdentityAndZeroBasisAreNotNewPolicy() public {
        controller.admit(bytes32(0), 1e18, 0);
        Binding.Evidence memory e = controller.start(bytes32(0));
        assertEq(e.principalBasis, 0);
        assertEq(ledger.ticket(e.ticketId).reservedPrincipalBasis, 0);
        assertTrue(controller.hasActiveDemand());
    }

    function test_StartBindsRealTicketSharesBasisAndActualActionKey() public {
        controller.admit(D, 700e18, 600e18);
        vm.prank(KEEPER);
        Binding.Evidence memory e = controller.start(D);
        IAsyncExitLedger.Ticket memory t = ledger.ticket(e.ticketId);
        assertEq(e.ticketId, 1);
        assertEq(e.requestEpoch, 1);
        assertEq(e.externalKey, child.activeExternalKey());
        assertEq(t.retiredReceiptUnits, 700e18);
        assertEq(t.reservedPrincipalBasis, 600e18);
        assertEq(t.beneficiary, address(controller));
        assertEq(uint256(t.state), uint256(IAsyncExitLedger.State.PENDING));
        assertEq(child.balanceOf(address(controller)), 300e18);
        assertEq(e.executingCaller, KEEPER);
        assertEq(e.actionKey, controller.work().actionKey(e.rootId, IKeeperWorkRootLedger.Stage.START, 0));
        assertEq(e.bindingHash, controller.bindingHash());
        assertFalse(controller.work().action(e.rootId, IKeeperWorkRootLedger.Stage.START, 0).paid);
        assertFalse(controller.entered());
    }

    function test_DuplicateUnknownAndCompetingStartCannotCreateAnotherTicket() public {
        controller.admit(D, 700e18, 600e18);
        controller.admit(D2, 1e18, 1e18);
        controller.start(D);
        vm.expectRevert(Binding.InvalidPhase.selector);
        controller.start(D);
        vm.expectRevert(Binding.ActiveDemand.selector);
        controller.start(D2);
        vm.expectRevert(Binding.InvalidDemand.selector);
        controller.start(keccak256("unknown"));
        assertEq(ledger.ticketCount(), 1);
        assertEq(venue.requestCalls(), 1);
        assertEq(uint256(controller.demand(D2).phase), uint256(Binding.Phase.COMMITTED));
    }

    function test_UnboundNativeRequestCannotBeAdoptedAsDemandStart() public {
        controller.admit(D, 700e18, 600e18);
        controller.unboundRequest(100e18, 90e18);
        vm.expectRevert(Binding.InvalidTransition.selector);
        controller.start(D);
        assertEq(ledger.ticketCount(), 1);
        assertEq(uint256(controller.demand(D).phase), uint256(Binding.Phase.COMMITTED));
        assertFalse(controller.entered());
    }

    function test_EarlyFinalizeRetryUsesSameRootThenRecordsActualSettlement() public {
        Binding.Evidence memory start = _start();
        uint256 unlock = venue.unlock(address(child));
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.RequestNotMature.selector, unlock, block.timestamp));
        controller.finalize(D);
        assertEq(controller.demand(D).rootId, start.rootId);
        assertEq(child.activeTicketId(), start.ticketId);
        assertFalse(controller.entered());
        vm.warp(unlock);
        uint256 beforeBalance = asset.balanceOf(address(controller));
        vm.prank(KEEPER);
        Binding.Evidence memory e = controller.finalize(D);
        assertEq(uint256(e.kind), uint256(Binding.Kind.FINALIZE_EXECUTED));
        assertEq(e.rootId, start.rootId);
        assertEq(e.ticketId, start.ticketId);
        assertEq(e.executingCaller, KEEPER);
        assertEq(asset.balanceOf(address(controller)) - beforeBalance, 700e18);
        assertEq(e.terminalReceipt, 700e18);
        assertEq(e.realizedYield, 100e18);
        assertEq(e.realizedLoss, 0);
        assertEq(e.actionKey, controller.work().actionKey(e.rootId, IKeeperWorkRootLedger.Stage.FINALIZE, 0));
        assertEq(e.principalBasis + e.realizedYield, e.terminalReceipt + e.realizedLoss);
        assertFalse(controller.hasActiveDemand());
        assertFalse(controller.work().root(e.rootId).exists);
        assertFalse(controller.work().action(e.rootId, IKeeperWorkRootLedger.Stage.FINALIZE, 0).paid);
    }

    function test_ObjectivelyFinalZeroReceiptBindsExecutionAndEntireBasisLoss() public {
        Binding.Evidence memory started = _start();
        venue.setZeroPayout(true);
        vm.warp(venue.unlock(address(child)));
        uint256 beforeBalance = asset.balanceOf(address(controller));
        vm.prank(KEEPER);
        Binding.Evidence memory e = controller.finalize(D);
        IAsyncExitLedger.Ticket memory t = ledger.ticket(started.ticketId);
        assertEq(uint256(e.kind), uint256(Binding.Kind.FINALIZE_EXECUTED));
        assertEq(e.rootId, started.rootId);
        assertEq(e.ticketId, started.ticketId);
        assertEq(e.externalKey, started.externalKey);
        assertEq(e.actionKey, controller.work().actionKey(e.rootId, IKeeperWorkRootLedger.Stage.FINALIZE, 0));
        assertEq(e.executingCaller, KEEPER);
        assertEq(uint256(t.state), uint256(IAsyncExitLedger.State.SETTLED));
        assertEq(venue.pending(address(child)), 0);
        assertEq(child.activeTicketId(), 0);
        assertEq(e.terminalReceipt, 0);
        assertEq(t.cumulativeTerminalReceipts, 0);
        assertEq(e.realizedYield, 0);
        assertEq(t.realizedLoss, 600e18);
        assertEq(e.realizedLoss, e.principalBasis);
        assertEq(asset.balanceOf(address(controller)), beforeBalance);
        assertEq(uint256(controller.demand(D).phase), uint256(Binding.Phase.SETTLED_EXECUTED));
        KeeperWorkRootLedger.Action memory action =
            controller.work().action(e.rootId, IKeeperWorkRootLedger.Stage.FINALIZE, 0);
        assertFalse(action.paid);
        assertEq(action.baseSpent, 0);
        assertEq(action.supplementSpent, 0);
        assertFalse(controller.work().root(e.rootId).exists);
        assertEq(asset.balanceOf(KEEPER), 0);
    }

    function test_DirectFinalizeRaceIsObservationNeverKeeperExecutionAttribution() public {
        Binding.Evidence memory start = _start();
        vm.warp(venue.unlock(address(child)));
        vm.prank(address(0xCAFE));
        child.finalizeExit();
        vm.prank(KEEPER);
        Binding.Evidence memory observed = controller.finalize(D);
        assertEq(uint256(observed.kind), uint256(Binding.Kind.EXTERNAL_SETTLEMENT_OBSERVED));
        assertEq(observed.executingCaller, address(0));
        assertEq(observed.rootId, start.rootId);
        assertEq(observed.ticketId, start.ticketId);
        assertEq(uint256(controller.demand(D).phase), uint256(Binding.Phase.SETTLED_OBSERVED));
        Binding.Evidence memory replay = controller.reconcile(D);
        assertEq(keccak256(abi.encode(observed)), keccak256(abi.encode(replay)));
        vm.expectRevert(Binding.InvalidPhase.selector);
        controller.finalize(D);
        assertEq(asset.balanceOf(KEEPER), 0);
    }

    function test_PendingObservationAndExternallyReopenedTicketFailClosed() public {
        Binding.Evidence memory e = _start();
        vm.expectRevert(Binding.InvalidTransition.selector);
        controller.reconcile(D);
        vm.warp(venue.unlock(address(child)));
        child.finalizeExit();
        (uint256 secondTicket,) = controller.unboundRequest(1e18, 1e18);
        vm.expectRevert(Binding.InvalidTransition.selector);
        controller.reconcile(D);
        vm.warp(venue.unlock(address(child)));
        child.finalizeExit();

        assertEq(e.ticketId, 1);
        assertEq(secondTicket, 2);
        assertEq(ledger.ticketCount(), 2);
        assertEq(uint256(ledger.ticket(e.ticketId).state), uint256(IAsyncExitLedger.State.SETTLED));
        assertEq(uint256(ledger.ticket(secondTicket).state), uint256(IAsyncExitLedger.State.SETTLED));
        assertEq(child.activeTicketId(), 0);
        assertEq(child.activeExternalKey(), bytes32(0));
        assertEq(child.requestEpoch(), 2);
        assertEq(controller.demand(D).requestEpoch, 1);
        assertEq(controller.demand(D).rootId, e.rootId);
        assertEq(controller.demand(D).ticketId, e.ticketId);
        assertEq(uint256(controller.demand(D).phase), uint256(Binding.Phase.STARTED));
        assertTrue(controller.hasActiveDemand());
        assertFalse(controller.entered());

        bytes32 demandBefore = keccak256(abi.encode(controller.demand(D)));
        bytes32 ticketOneBefore = keccak256(abi.encode(ledger.ticket(e.ticketId)));
        bytes32 ticketTwoBefore = keccak256(abi.encode(ledger.ticket(secondTicket)));
        bytes32 childBefore = keccak256(
            abi.encode(
                child.activeTicketId(), child.activeExternalKey(), child.requestEpoch(),
                child.balanceOf(address(controller)), asset.balanceOf(address(controller)),
                venue.pending(address(child)), ledger.ticketCount()
            )
        );
        vm.expectRevert(Binding.InvalidTransition.selector);
        controller.reconcile(D);
        assertEq(keccak256(abi.encode(controller.demand(D))), demandBefore);
        assertTrue(controller.hasActiveDemand());
        assertFalse(controller.entered());
        assertEq(keccak256(abi.encode(ledger.ticket(e.ticketId))), ticketOneBefore);
        assertEq(keccak256(abi.encode(ledger.ticket(secondTicket))), ticketTwoBefore);
        assertEq(
            keccak256(
                abi.encode(
                    child.activeTicketId(), child.activeExternalKey(), child.requestEpoch(),
                    child.balanceOf(address(controller)), asset.balanceOf(address(controller)),
                    venue.pending(address(child)), ledger.ticketCount()
                )
            ),
            childBefore
        );
    }

    function test_LaterDemandHasNewTicketWithoutResettingEarlierIdentity() public {
        Binding.Evidence memory first = _start();
        vm.warp(venue.unlock(address(child)));
        controller.finalize(D);
        bytes32 oldHash = keccak256(abi.encode(controller.demand(D)));
        controller.admit(D2, 100e18, 100e18);
        Binding.Evidence memory next = controller.start(D2);
        assertEq(next.ticketId, 2);
        assertEq(next.requestEpoch, 2);
        assertTrue(next.rootId != first.rootId);
        assertTrue(next.externalKey != first.externalKey);
        controller.reconcile(D);
        assertEq(keccak256(abi.encode(controller.demand(D))), oldHash);
    }

    function test_MalformedNativeRequestRollsBackBindingChildAndLedger() public {
        controller.admit(D, 700e18, 600e18);
        venue.setRequestFaults(true, false);
        vm.expectRevert();
        controller.start(D);
        assertEq(ledger.ticketCount(), 0);
        assertEq(child.requestEpoch(), 0);
        assertEq(child.balanceOf(address(controller)), 1000e18);
        assertEq(venue.requestCalls(), 0);
        assertEq(uint256(controller.demand(D).phase), uint256(Binding.Phase.COMMITTED));
        assertFalse(controller.entered());
        venue.setRequestFaults(false, false);
        assertEq(controller.start(D).ticketId, 1);
    }

    function test_PartialNativeClaimRollsBackReceiptsAndProgress() public {
        Binding.Evidence memory started = _start();
        uint256 unlockAt = venue.unlock(address(child));
        vm.warp(unlockAt);
        venue.setClaimFault(3);
        vm.expectRevert(abi.encodeWithSelector(
            ScheduledOneShot4626.NativeRequestNotTerminal.selector, unlockAt, 350e18
        ));
        controller.finalize(D);
        assertEq(venue.pending(address(child)), 700e18);
        assertEq(asset.balanceOf(address(controller)), 0);
        assertEq(ledger.ticket(1).cumulativeTerminalReceipts, 0);
        assertEq(uint256(ledger.ticket(1).state), uint256(IAsyncExitLedger.State.PENDING));
        assertEq(uint256(controller.demand(D).phase), uint256(Binding.Phase.STARTED));
        assertFalse(controller.entered());
        assertEq(venue.unlock(address(child)), unlockAt);
        assertTrue(controller.hasActiveDemand());
        assertEq(child.activeTicketId(), started.ticketId);
        assertEq(child.activeExternalKey(), started.externalKey);

        venue.setClaimFault(0);
        vm.prank(KEEPER);
        Binding.Evidence memory e = controller.finalize(D);
        IAsyncExitLedger.Ticket memory t = ledger.ticket(started.ticketId);
        assertEq(uint256(e.kind), uint256(Binding.Kind.FINALIZE_EXECUTED));
        assertEq(e.rootId, started.rootId);
        assertEq(e.ticketId, started.ticketId);
        assertEq(e.externalKey, started.externalKey);
        assertEq(e.requestEpoch, started.requestEpoch);
        assertEq(e.executingCaller, KEEPER);
        assertEq(e.terminalReceipt, 700e18);
        assertEq(e.principalBasis, 600e18);
        assertEq(e.realizedYield, 100e18);
        assertEq(e.realizedLoss, 0);
        assertEq(e.actionKey, controller.work().actionKey(e.rootId, IKeeperWorkRootLedger.Stage.FINALIZE, 0));
        assertEq(uint256(t.state), uint256(IAsyncExitLedger.State.SETTLED));
        assertEq(t.cumulativeTerminalReceipts, 700e18);
        assertEq(venue.pending(address(child)), 0);
        assertEq(venue.unlock(address(child)), 0);
        assertEq(child.activeTicketId(), 0);
        assertEq(child.activeExternalKey(), bytes32(0));
        assertEq(child.requestEpoch(), started.requestEpoch);
        assertEq(asset.balanceOf(address(controller)), 700e18);
        assertEq(asset.balanceOf(KEEPER), 0);
        assertEq(uint256(controller.demand(D).phase), uint256(Binding.Phase.SETTLED_EXECUTED));
        assertEq(keccak256(abi.encode(controller.demand(D).terminalEvidence)), keccak256(abi.encode(e)));
        assertFalse(controller.hasActiveDemand());
        assertFalse(controller.entered());
    }

    function test_InstrumentedOuterPostCheckRollbackIsNotHonestFamilyMismatch() public {
        controller.admit(D, 700e18, 600e18);
        controller.setPostCheckFaults(true, false);
        vm.expectRevert(KeeperScheduledWorkExecutionHarness.InstrumentedPostCheck.selector);
        controller.start(D);
        assertEq(ledger.ticketCount(), 0);
        assertEq(child.balanceOf(address(controller)), 1000e18);
        assertEq(uint256(controller.demand(D).phase), uint256(Binding.Phase.COMMITTED));
        controller.setPostCheckFaults(false, true);
        controller.start(D);
        vm.warp(venue.unlock(address(child)));
        vm.expectRevert(KeeperScheduledWorkExecutionHarness.InstrumentedPostCheck.selector);
        controller.finalize(D);
        assertEq(venue.pending(address(child)), 700e18);
        assertEq(ledger.ticket(1).cumulativeTerminalReceipts, 0);
        assertEq(asset.balanceOf(address(controller)), 0);
        assertEq(uint256(controller.demand(D).phase), uint256(Binding.Phase.STARTED));
        assertFalse(controller.entered());
    }

    function test_TokenCallbackCannotReenterAtomicBindingWindow() public {
        BindingCallbackAsset token = new BindingCallbackAsset();
        SOSVenue callbackVenue = new SOSVenue(IERC20(address(token)));
        KeeperScheduledWorkExecutionHarness h =
            new KeeperScheduledWorkExecutionHarness(address(factory), address(callbackVenue), address(token));
        ScheduledOneShot4626 c =
            ScheduledOneShot4626(factory.createTerminal(address(h), address(callbackVenue), address(token)));
        h.activate();
        token.mint(address(this), 10e18);
        token.approve(address(h), 10e18);
        h.fundAndDeposit(10e18);
        h.admit(D, 10e18, 10e18);
        h.start(D);
        token.arm(address(h), abi.encodeCall(KeeperScheduledWorkExecutionHarness.start, (D)));
        vm.warp(callbackVenue.unlock(address(c)));
        h.finalize(D);
        assertTrue(token.blocked());
        assertEq(token.failure(), Binding.ReentrantWork.selector);
        assertFalse(h.entered());
        assertEq(token.balanceOf(address(h)), 10e18);
    }

    function test_VenueRequestBurnCallbackCannotReenterStartWindow() public {
        BindingRequestCallbackVenue requestVenue = new BindingRequestCallbackVenue(asset);
        KeeperScheduledWorkExecutionHarness h =
            new KeeperScheduledWorkExecutionHarness(address(factory), address(requestVenue), address(asset));
        ScheduledOneShot4626 c =
            ScheduledOneShot4626(factory.createTerminal(address(h), address(requestVenue), address(asset)));
        h.activate();
        asset.mint(address(this), 10e18);
        asset.approve(address(h), 10e18);
        h.fundAndDeposit(10e18);
        h.admit(D, 10e18, 9e18);
        requestVenue.arm(address(h), abi.encodeCall(KeeperScheduledWorkExecutionHarness.start, (D)));
        Binding.Evidence memory e = h.start(D);
        assertTrue(requestVenue.blocked());
        assertEq(requestVenue.failure(), Binding.ReentrantWork.selector);
        assertEq(requestVenue.requestCalls(), 1);
        assertEq(IAsyncExitLedger(c.asyncExitLedger()).ticketCount(), 1);
        assertEq(e.ticketId, c.activeTicketId());
        assertEq(e.shares, 10e18);
        assertEq(e.principalBasis, 9e18);
        assertEq(uint256(h.demand(D).phase), uint256(Binding.Phase.STARTED));
        assertFalse(h.entered());
    }

    function test_RealForeignControllerAndLedgerBindingsAreRejected() public {
        KeeperScheduledBindingProbe probe = new KeeperScheduledBindingProbe();
        KeeperWorkRootLedger probeWork = new KeeperWorkRootLedger(address(probe));
        vm.expectRevert(Binding.InvalidBinding.selector);
        probe.configure(
            Binding.Pins(address(factory), address(child), address(probeWork), address(venue), address(asset))
        );
        ScheduledOneShot4626 probeChild =
            ScheduledOneShot4626(factory.createTerminal(address(probe), address(venue), address(asset)));
        address foreignWork = address(controller.work());
        vm.expectRevert(Binding.InvalidBinding.selector);
        probe.configure(
            Binding.Pins(address(factory), address(probeChild), foreignWork, address(venue), address(asset))
        );
        probe.configure(
            Binding.Pins(address(factory), address(probeChild), address(probeWork), address(venue), address(asset))
        );
    }

    /// @dev Arbitrary basis is a trusted-producer assumption, not an AUM or policy constraint.
    function testFuzz_RealLifecyclePreservesDemandBasisAndClassifiesFinalReceipt(
        uint256 rawShares,
        uint256 authenticatedBasis,
        bool zeroPayout
    ) public {
        uint256 shares = bound(rawShares, 1, 1000e18);
        bytes32 id = keccak256(abi.encode("property-demand", rawShares, authenticatedBasis, zeroPayout));
        (bytes32 root, bool added) = controller.admit(id, shares, authenticatedBasis);
        assertTrue(added);
        assertEq(
            root,
            keccak256(
                abi.encode(keccak256("membrane.keeper-scheduled-work.root.v1"), block.chainid, address(controller), id)
            )
        );
        Binding.Evidence memory started = controller.start(id);
        assertEq(started.rootId, root);
        assertEq(started.shares, shares);
        assertEq(started.principalBasis, authenticatedBasis);
        venue.setZeroPayout(zeroPayout);
        vm.warp(venue.unlock(address(child)));
        uint256 beforeBalance = asset.balanceOf(address(controller));
        Binding.Evidence memory finished = controller.finalize(id);
        IAsyncExitLedger.Ticket memory ticket = ledger.ticket(started.ticketId);
        uint256 receipt = zeroPayout ? 0 : shares;
        uint256 expectedYield = receipt > authenticatedBasis ? receipt - authenticatedBasis : 0;
        uint256 expectedLoss = authenticatedBasis > receipt ? authenticatedBasis - receipt : 0;
        assertEq(asset.balanceOf(address(controller)) - beforeBalance, receipt);
        assertEq(finished.rootId, root);
        assertEq(finished.ticketId, started.ticketId);
        assertEq(finished.externalKey, started.externalKey);
        assertEq(finished.requestEpoch, started.requestEpoch);
        assertEq(ticket.externalKey, started.externalKey);
        assertEq(ticket.beneficiary, address(controller));
        assertEq(ticket.retiredReceiptUnits, shares);
        assertEq(ticket.reservedPrincipalBasis, authenticatedBasis);
        assertEq(finished.principalBasis, authenticatedBasis);
        assertEq(ticket.cumulativeTerminalReceipts, receipt);
        assertEq(finished.terminalReceipt, receipt);
        assertEq(ticket.realizedYield, expectedYield);
        assertEq(finished.realizedYield, expectedYield);
        assertEq(ticket.realizedLoss, expectedLoss);
        assertEq(finished.realizedLoss, expectedLoss);
        assertEq(uint256(ticket.state), uint256(IAsyncExitLedger.State.SETTLED));
        assertEq(uint256(finished.kind), uint256(Binding.Kind.FINALIZE_EXECUTED));
        assertEq(uint256(controller.demand(id).phase), uint256(Binding.Phase.SETTLED_EXECUTED));
        assertFalse(controller.entered());
        assertFalse(controller.hasActiveDemand());
        assertEq(child.activeTicketId(), 0);
        assertEq(finished.actionKey, controller.work().actionKey(root, IKeeperWorkRootLedger.Stage.FINALIZE, 0));
        assertFalse(controller.work().root(root).exists);
        assertFalse(controller.work().action(root, IKeeperWorkRootLedger.Stage.START, 0).paid);
        KeeperWorkRootLedger.Action memory payment =
            controller.work().action(root, IKeeperWorkRootLedger.Stage.FINALIZE, 0);
        assertFalse(payment.paid);
        assertEq(payment.baseSpent, 0);
        assertEq(payment.supplementSpent, 0);
        bytes32 completedFacts = keccak256(abi.encode(controller.demand(id)));
        (bytes32 replayRoot, bool replayAdded) = controller.admit(id, shares, authenticatedBasis);
        assertEq(replayRoot, root);
        assertFalse(replayAdded);
        assertEq(keccak256(abi.encode(controller.demand(id))), completedFacts);
        vm.expectRevert(Binding.InvalidPhase.selector);
        controller.start(id);
        assertEq(ledger.ticketCount(), 1);
        assertEq(child.requestEpoch(), 1);
    }

    function _start() private returns (Binding.Evidence memory) {
        controller.admit(D, 700e18, 600e18);
        return controller.start(D);
    }
}
