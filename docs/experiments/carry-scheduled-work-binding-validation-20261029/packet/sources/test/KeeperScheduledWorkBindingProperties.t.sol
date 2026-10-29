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
import {KeeperScheduledWorkExecutionHarness} from "./helpers/KeeperScheduledWorkExecutionHarness.sol";

// External token boundary only. No in-repo contract is doubled.
contract BindingPropertyAsset is ERC20 {
    constructor() ERC20("Binding property asset", "BPA") {}

    function mint(address receiver, uint256 amount) external {
        _mint(receiver, amount);
    }
}

// External native venue boundary: exact 1:1 shares and a one-day account-based exit.
// This fixture supplies the venue assumption; it is not venue ABI/auth conformance evidence.
contract BindingPropertyVenue is ERC20 {
    IERC20 public immutable underlying;
    mapping(address => uint256) public unlock;
    mapping(address => uint256) public pending;

    constructor(IERC20 token) ERC20("Binding property venue", "BPV") {
        underlying = token;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function convertToShares(uint256 amount) external pure returns (uint256) {
        return amount;
    }

    function previewDeposit(uint256 amount) external pure returns (uint256) {
        return amount;
    }

    function previewRedeem(uint256 amount) external pure returns (uint256) {
        return amount;
    }

    function deposit(uint256 amount, address receiver) external returns (uint256) {
        require(underlying.transferFrom(msg.sender, address(this), amount));
        _mint(receiver, amount);
        return amount;
    }

    function request(uint256 shares) external returns (uint256) {
        require(pending[msg.sender] == 0);
        _burn(msg.sender, shares);
        pending[msg.sender] = shares;
        unlock[msg.sender] = block.timestamp + 1 days;
        return shares;
    }

    function status(address account) external view returns (uint256, uint256) {
        return (unlock[account], pending[account]);
    }

    function claim(address receiver) external {
        require(block.timestamp >= unlock[msg.sender] && pending[msg.sender] != 0);
        uint256 receipt = pending[msg.sender];
        delete pending[msg.sender];
        delete unlock[msg.sender];
        require(underlying.transfer(receiver, receipt));
    }
}

/// @dev Shared actual-library entrypoint checks for Foundry and Halmos. NOT RUN at authoring.
/// Upstream assumptions: authenticated demand/basis producer, trusted factory selection,
/// and the existing test controller's atomic begin/child/complete orchestration.
/// The fixed test authorizer does not prove production provenance or economic-job uniqueness.
/// Hash assumptions: equal inputs are deterministic. Different facts conflict ONLY under
/// explicit digest separation below. No cryptographic injectivity theorem is claimed.
/// Halmos abstracts keccak symbolically; deployment CREATE2/runtime identity and storage hashing
/// rely on its hash/address abstraction. Retain solver warnings and any unsupported opcodes.
/// Terminal checks bound shares to uint64+1, basis to uint96, with one exact-payout native exit.
abstract contract KeeperScheduledWorkBindingPropertyBase is Test {
    bytes32 internal constant FACT_DOMAIN = keccak256("membrane.keeper-scheduled-work.facts.v1");
    BindingPropertyAsset internal asset;
    BindingPropertyVenue internal venue;
    KeeperScheduledWorkExecutionHarness internal controller;
    ScheduledOneShot4626 internal child;
    IAsyncExitLedger internal ledger;

    function setUp() public virtual {
        vm.warp(1_000_000);
        asset = new BindingPropertyAsset();
        venue = new BindingPropertyVenue(asset);
        ScheduledOneShot4626Factory factory = new ScheduledOneShot4626Factory(keccak256("binding-properties"), 1);
        controller = new KeeperScheduledWorkExecutionHarness(address(factory), address(venue), address(asset));
        child = ScheduledOneShot4626(factory.createTerminal(address(controller), address(venue), address(asset)));
        controller.activate();
        ledger = IAsyncExitLedger(child.asyncExitLedger());
        asset.mint(address(this), 1e24);
        asset.approve(address(controller), 1e24);
        controller.fundAndDeposit(1e24);
    }

    // Exact admission replay preserves every stored demand field and creates no work or ticket.
    function _admissionReplay(bytes32 id, uint96 sharesSeed, uint96 basis) internal {
        uint256 shares = uint256(sharesSeed) + 1;
        (bytes32 root, bool added) = controller.admit(id, shares, basis);
        assertTrue(added);
        Binding.Demand memory beforeDemand = controller.demand(id);
        (bytes32 retryRoot, bool retryAdded) = controller.admit(id, shares, basis);
        assertFalse(retryAdded);
        assertEq(root, retryRoot);
        assertEq(
            root,
            keccak256(
                abi.encode(keccak256("membrane.keeper-scheduled-work.root.v1"), block.chainid, address(controller), id)
            )
        );
        assertEq(beforeDemand.shares, shares);
        assertEq(beforeDemand.principalBasis, basis);
        assertEq(uint256(beforeDemand.phase), uint256(Binding.Phase.COMMITTED));
        _sameDemand(beforeDemand, controller.demand(id));
        _noWork(root, 0);
    }

    // Conditional rejection: a new commitment with a DIFFERENT DIGEST must revert atomically.
    function _changedCommitment(bytes32 id, uint96 a, uint96 basis, uint96 b, uint96 newBasis) internal {
        uint256 shares = uint256(a) + 1;
        uint256 newShares = uint256(b) + 1;
        (bytes32 root,) = controller.admit(id, shares, basis);
        Binding.Demand memory beforeDemand = controller.demand(id);
        bytes32 replacement =
            keccak256(abi.encode(FACT_DOMAIN, controller.bindingHash(), root, id, newShares, newBasis));
        vm.assume(beforeDemand.factsHash != replacement);
        _mustRevert(
            abi.encodeCall(controller.admit, (id, newShares, uint256(newBasis))), Binding.DemandConflict.selector
        );
        _sameDemand(beforeDemand, controller.demand(id));
        _noWork(root, 0);
    }

    // All unknown-ID lifecycle entrypoints revert without admission, tickets or economic roots.
    function _unknownCalls(bytes32 id) internal {
        Binding.Demand memory beforeDemand = controller.demand(id);
        assertFalse(beforeDemand.exists);
        _mustRevert(abi.encodeCall(controller.start, (id)), Binding.InvalidDemand.selector);
        _mustRevert(abi.encodeCall(controller.finalize, (id)), Binding.InvalidDemand.selector);
        _mustRevert(abi.encodeCall(controller.reconcile, (id)), Binding.InvalidDemand.selector);
        _sameDemand(beforeDemand, controller.demand(id));
        bytes32 root = keccak256(
            abi.encode(keccak256("membrane.keeper-scheduled-work.root.v1"), block.chainid, address(controller), id)
        );
        _noWork(root, 0);
        assertFalse(controller.hasActiveDemand());
    }

    // COMMITTED cannot finalize/reconcile before the actual request creates a ticket.
    function _committedCalls(bytes32 id, uint64 seed, uint96 basis) internal {
        (bytes32 root,) = controller.admit(id, uint256(seed) + 1, basis);
        Binding.Demand memory beforeDemand = controller.demand(id);
        _mustRevert(abi.encodeCall(controller.finalize, (id)), Binding.InvalidPhase.selector);
        _mustRevert(abi.encodeCall(controller.reconcile, (id)), Binding.InvalidPhase.selector);
        _sameDemand(beforeDemand, controller.demand(id));
        _noWork(root, 0);
    }

    // STARTED replay cannot create a second native request or mutate committed evidence.
    function _startedCalls(bytes32 id, uint64 seed, uint96 basis) internal {
        Binding.Evidence memory started = _start(id, seed, basis);
        Binding.Demand memory beforeDemand = controller.demand(id);
        _mustRevert(abi.encodeCall(controller.start, (id)), Binding.InvalidPhase.selector);
        _mustRevert(abi.encodeCall(controller.reconcile, (id)), Binding.InvalidTransition.selector);
        _sameDemand(beforeDemand, controller.demand(id));
        (bytes32 retryRoot, bool added) = controller.admit(id, uint256(seed) + 1, basis);
        assertFalse(added);
        assertEq(retryRoot, started.rootId);
        _sameDemand(beforeDemand, controller.demand(id));
        _noWork(started.rootId, 1);
        assertTrue(controller.hasActiveDemand());
    }

    // After real controller execution, a different reconciler cannot overwrite executor history.
    function _executedHistory(bytes32 id, uint64 seed, uint96 basis, address executor, address observer) internal {
        vm.assume(executor != address(0) && observer != address(0) && executor != observer);
        Binding.Evidence memory started = _start(id, seed, basis);
        bytes32 expectedBeforeHash = keccak256(abi.encode(ledger.ticket(1), uint256(1), uint256(1)));
        vm.warp(venue.unlock(address(child)));
        vm.prank(executor);
        Binding.Evidence memory executed = controller.finalize(id);
        assertEq(executed.beforeHash, expectedBeforeHash);
        assertEq(executed.executingCaller, executor);
        assertEq(uint256(executed.kind), uint256(Binding.Kind.FINALIZE_EXECUTED));
        Binding.Demand memory beforeDemand = controller.demand(id);
        vm.prank(observer);
        Binding.Evidence memory replay = controller.reconcile(id);
        _sameEvidence(executed, replay);
        (bytes32 retryRoot, bool added) = controller.admit(id, uint256(seed) + 1, basis);
        assertFalse(added);
        assertEq(retryRoot, started.rootId);
        _sameDemand(beforeDemand, controller.demand(id));
        assertEq(uint256(beforeDemand.phase), uint256(Binding.Phase.SETTLED_EXECUTED));
        _sameEvidence(started, beforeDemand.startEvidence);
        _terminalFacts(executed, id, seed, basis);
        _mustRevert(abi.encodeCall(controller.start, (id)), Binding.InvalidPhase.selector);
        _mustRevert(abi.encodeCall(controller.finalize, (id)), Binding.InvalidPhase.selector);
        _noWork(started.rootId, 1);
    }

    // Direct real-child settlement produces observation with zero executor on both reconciliation paths.
    function _observedHistory(bytes32 id, uint64 seed, uint96 basis, address outsider, bool viaFinalize) internal {
        vm.assume(outsider != address(0));
        Binding.Evidence memory started = _start(id, seed, basis);
        vm.warp(venue.unlock(address(child)));
        vm.prank(outsider);
        child.finalizeExit();
        vm.prank(address(0xBEEF));
        Binding.Evidence memory observed = viaFinalize ? controller.finalize(id) : controller.reconcile(id);
        assertEq(observed.beforeHash, keccak256(abi.encode(ledger.ticket(1), uint256(1))));
        assertEq(observed.executingCaller, address(0));
        assertEq(uint256(observed.kind), uint256(Binding.Kind.EXTERNAL_SETTLEMENT_OBSERVED));
        Binding.Demand memory beforeDemand = controller.demand(id);
        vm.prank(address(0xCAFE));
        _sameEvidence(observed, controller.reconcile(id));
        (bytes32 retryRoot, bool added) = controller.admit(id, uint256(seed) + 1, basis);
        assertFalse(added);
        assertEq(retryRoot, started.rootId);
        _sameDemand(beforeDemand, controller.demand(id));
        assertEq(uint256(beforeDemand.phase), uint256(Binding.Phase.SETTLED_OBSERVED));
        _sameEvidence(started, beforeDemand.startEvidence);
        _terminalFacts(observed, id, seed, basis);
        _mustRevert(abi.encodeCall(controller.finalize, (id)), Binding.InvalidPhase.selector);
        _noWork(started.rootId, 1);
    }

    function _start(bytes32 id, uint64 seed, uint96 basis) internal returns (Binding.Evidence memory started) {
        uint256 shares = uint256(seed) + 1;
        (bytes32 root, bool added) = controller.admit(id, shares, basis);
        assertTrue(added);
        assertEq(root, _expectedRoot(id));
        started = controller.start(id);
        _boundFacts(started, id, shares, basis, IKeeperWorkRootLedger.Stage.START);
        Binding.Demand memory d = controller.demand(id);
        assertEq(uint256(d.phase), uint256(Binding.Phase.STARTED));
        _sameEvidence(started, d.startEvidence);
        Binding.Evidence memory emptyEvidence;
        _sameEvidence(emptyEvidence, d.terminalEvidence);
        assertEq(uint256(started.kind), uint256(Binding.Kind.START_EXECUTED));
        assertEq(started.executingCaller, address(this));
        assertEq(started.terminalReceipt, 0);
        assertEq(started.realizedYield, 0);
        assertEq(started.realizedLoss, 0);
        assertEq(started.beforeHash, keccak256(abi.encode(uint256(0), uint256(0), uint256(1e24), uint256(1e24))));
        IAsyncExitLedger.Ticket memory t = ledger.ticket(1);
        assertEq(started.afterHash, keccak256(abi.encode(t, uint256(1), uint256(1))));
        assertEq(uint256(t.state), uint256(IAsyncExitLedger.State.PENDING));
        assertEq(t.cumulativeTerminalReceipts, 0);
        assertEq(t.realizedYield, 0);
        assertEq(t.realizedLoss, 0);
        assertEq(child.activeTicketId(), 1);
        assertEq(child.activeExternalKey(), _expectedExternalKey());
        assertTrue(controller.hasActiveDemand());
        assertFalse(controller.entered());
        assertEq(child.balanceOf(address(controller)), 1e24 - shares);
        assertEq(child.totalSupply(), 1e24 - shares);
    }

    // Expectations come from fixed fixture inputs and the authentic child/ledger,
    // independently of the returned evidence and its stored copy. Factory/venue
    // authenticity and hash abstraction remain the trusted boundaries in the header.
    function _boundFacts(
        Binding.Evidence memory e,
        bytes32 id,
        uint256 shares,
        uint96 basis,
        IKeeperWorkRootLedger.Stage stage
    ) internal view {
        bytes32 root = _expectedRoot(id);
        bytes32 binding = _expectedBindingHash();
        bytes32 key = _expectedExternalKey();
        assertEq(e.demandId, id);
        assertEq(e.rootId, root);
        assertEq(e.bindingHash, binding);
        assertEq(e.ticketId, 1);
        assertEq(e.externalKey, key);
        assertEq(e.requestEpoch, 1);
        assertEq(e.shares, shares);
        assertEq(e.principalBasis, basis);
        bytes32 action = keccak256(abi.encode(address(controller), root, stage, uint256(0)));
        assertEq(e.actionKey, action);
        assertEq(controller.work().actionKey(root, stage, 0), action);
        assertEq(controller.bindingHash(), binding);
        Binding.Demand memory d = controller.demand(id);
        assertTrue(d.exists);
        assertEq(d.factsHash, keccak256(abi.encode(FACT_DOMAIN, binding, root, id, shares, uint256(basis))));
        assertEq(d.rootId, root);
        assertEq(d.shares, shares);
        assertEq(d.principalBasis, basis);
        assertEq(d.ticketId, 1);
        assertEq(d.externalKey, key);
        assertEq(d.requestEpoch, 1);
        assertEq(child.requestEpoch(), 1);
        assertEq(ledger.ticketCount(), 1);
        assertEq(ledger.vault(), address(child));
        assertTrue(ledger.externalKeyUsed(address(venue), key));
        IAsyncExitLedger.Ticket memory t = ledger.ticket(1);
        assertEq(t.externalKey, key);
        assertEq(t.venue, address(venue));
        assertEq(t.terminalAsset, address(asset));
        assertEq(t.beneficiary, address(controller));
        assertEq(t.retiredReceiptUnits, shares);
        assertEq(t.reservedPrincipalBasis, basis);
        assertEq(uint256(t.capabilities), uint256(0x03));
        assertEq(t.intermediateAsset, address(0));
        assertEq(t.bridgeAsset, address(0));
        assertEq(t.attempts, 1);
        assertEq(t.staleAt, 0);
        assertEq(t.immediateTerminalReceipt, 0);
        assertEq(t.bridgeAdvance, 0);
        assertEq(t.cumulativeIntermediateReceipts, 0);
        assertEq(t.cumulativeIntermediateConsumed, 0);
        assertEq(t.returnedReceiptUnits, 0);
        assertEq(t.restoredPrincipalBasis, 0);
    }

    function _expectedRoot(bytes32 id) internal view returns (bytes32) {
        return keccak256(
            abi.encode(keccak256("membrane.keeper-scheduled-work.root.v1"), block.chainid, address(controller), id)
        );
    }

    function _expectedExternalKey() internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("membrane.scheduled-one-shot.external-key.v1"),
                block.chainid,
                address(child),
                address(venue),
                uint256(1)
            )
        );
    }

    function _expectedBindingHash() internal view returns (bytes32) {
        ScheduledOneShot4626Factory factory = ScheduledOneShot4626Factory(controller.factory());
        Binding.Pins memory pins =
            Binding.Pins(address(factory), address(child), address(controller.work()), address(venue), address(asset));
        return keccak256(
            abi.encode(
                keccak256("membrane.keeper-scheduled-work.binding.v1"),
                block.chainid,
                address(controller),
                pins,
                child.binding(),
                factory.terminalRuntimeCodehash(address(child))
            )
        );
    }

    function _terminalFacts(Binding.Evidence memory e, bytes32 id, uint64 seed, uint96 basis) internal view {
        uint256 shares = uint256(seed) + 1;
        _boundFacts(e, id, shares, basis, IKeeperWorkRootLedger.Stage.FINALIZE);
        IAsyncExitLedger.Ticket memory t = ledger.ticket(1);
        _sameEvidence(e, controller.demand(id).terminalEvidence);
        assertEq(e.terminalReceipt, shares);
        assertEq(t.cumulativeTerminalReceipts, shares);
        assertEq(asset.balanceOf(address(controller)), shares);
        assertEq(asset.balanceOf(address(venue)), 1e24 - shares);
        assertEq(asset.balanceOf(address(child)), 0);
        assertEq(child.balanceOf(address(controller)), 1e24 - shares);
        assertEq(child.totalSupply(), 1e24 - shares);
        assertEq(e.realizedYield, shares > basis ? shares - basis : 0);
        assertEq(e.realizedLoss, basis > shares ? basis - shares : 0);
        assertEq(t.realizedYield, e.realizedYield);
        assertEq(t.realizedLoss, e.realizedLoss);
        assertEq(e.principalBasis + e.realizedYield, e.terminalReceipt + e.realizedLoss);
        assertEq(e.afterHash, keccak256(abi.encode(t, uint256(0), uint256(1))));
        assertEq(uint256(t.state), uint256(IAsyncExitLedger.State.SETTLED));
        assertEq(child.activeTicketId(), 0);
        assertEq(child.activeExternalKey(), bytes32(0));
        assertFalse(controller.hasActiveDemand());
        assertFalse(controller.entered());
    }

    function _noWork(bytes32 root, uint256 tickets) internal view {
        assertEq(ledger.ticketCount(), tickets);
        assertFalse(controller.entered());
        assertFalse(controller.work().root(root).exists);
        KeeperWorkRootLedger.Action memory start = controller.work().action(root, IKeeperWorkRootLedger.Stage.START, 0);
        KeeperWorkRootLedger.Action memory finish =
            controller.work().action(root, IKeeperWorkRootLedger.Stage.FINALIZE, 0);
        assertFalse(start.paid);
        assertFalse(finish.paid);
        assertEq(start.baseBudget + start.supplementBudget + start.baseSpent + start.supplementSpent, 0);
        assertEq(finish.baseBudget + finish.supplementBudget + finish.baseSpent + finish.supplementSpent, 0);
    }

    function _mustRevert(bytes memory payload, bytes4 selector) internal {
        (bool ok, bytes memory reason) = address(controller).call(payload);
        assertFalse(ok);
        assertEq(reason.length, 4);
        assertEq(bytes4(reason), selector);
        assertFalse(controller.entered());
    }

    function _sameDemand(Binding.Demand memory a, Binding.Demand memory b) internal pure {
        assertEq(a.exists, b.exists);
        assertEq(a.factsHash, b.factsHash);
        assertEq(a.rootId, b.rootId);
        assertEq(a.shares, b.shares);
        assertEq(a.principalBasis, b.principalBasis);
        assertEq(uint256(a.phase), uint256(b.phase));
        assertEq(a.requestEpoch, b.requestEpoch);
        assertEq(a.ticketId, b.ticketId);
        assertEq(a.externalKey, b.externalKey);
        _sameEvidence(a.startEvidence, b.startEvidence);
        _sameEvidence(a.terminalEvidence, b.terminalEvidence);
    }

    function _sameEvidence(Binding.Evidence memory a, Binding.Evidence memory b) internal pure {
        assertEq(uint256(a.kind), uint256(b.kind));
        assertEq(a.demandId, b.demandId);
        assertEq(a.rootId, b.rootId);
        assertEq(a.actionKey, b.actionKey);
        assertEq(a.bindingHash, b.bindingHash);
        assertEq(a.ticketId, b.ticketId);
        assertEq(a.externalKey, b.externalKey);
        assertEq(a.requestEpoch, b.requestEpoch);
        assertEq(a.shares, b.shares);
        assertEq(a.principalBasis, b.principalBasis);
        assertEq(a.terminalReceipt, b.terminalReceipt);
        assertEq(a.realizedYield, b.realizedYield);
        assertEq(a.realizedLoss, b.realizedLoss);
        assertEq(a.executingCaller, b.executingCaller);
        assertEq(a.beforeHash, b.beforeHash);
        assertEq(a.afterHash, b.afterHash);
    }
}

contract KeeperScheduledWorkBindingProperties is KeeperScheduledWorkBindingPropertyBase {
    function testFuzz_AdmissionReplay(bytes32 id, uint96 shares, uint96 basis) public {
        _admissionReplay(id, shares, basis);
    }

    function testFuzz_ChangedCommitment(bytes32 id, uint96 shares, uint96 basis, uint96 changed, uint96 changedBasis)
        public
    {
        _changedCommitment(id, shares, basis, changed, changedBasis);
    }

    function testFuzz_UnknownCalls(bytes32 id) public {
        _unknownCalls(id);
    }

    function testFuzz_CommittedCalls(bytes32 id, uint64 shares, uint96 basis) public {
        _committedCalls(id, shares, basis);
    }

    function testFuzz_StartedCalls(bytes32 id, uint64 shares, uint96 basis) public {
        _startedCalls(id, shares, basis);
    }

    function testFuzz_ExecutedHistory(bytes32 id, uint64 shares, uint96 basis, address executor, address observer)
        public
    {
        _executedHistory(id, shares, basis, executor, observer);
    }

    function testFuzz_ObservedHistory(bytes32 id, uint64 shares, uint96 basis, address outsider, bool viaFinalize)
        public
    {
        _observedHistory(id, shares, basis, outsider, viaFinalize);
    }
}
