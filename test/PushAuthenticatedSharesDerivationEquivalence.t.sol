// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IPushStreaming4626} from "../contracts/interfaces/IPushStreaming4626.sol";
import {AsyncExitLedger} from "../contracts/vaults/AsyncExitLedger.sol";
import {PushStreaming4626} from "../contracts/vaults/PushStreaming4626.sol";
import {
    PushStreaming4626Factory,
    PushStreaming4626InitCodeStore
} from "../contracts/vaults/PushStreaming4626Factory.sol";

interface IPADShareBurn {
    function confiscateShares(address from, uint256 amount) external;
}

contract PADAsset is ERC20 {
    bool public taxed;
    bool public routeTaxed;
    address public taxedFrom;
    address public taxedTo;
    bool public routeSurcharge;
    address public surchargeFrom;
    address public surchargeTo;
    bool public burnVenueSharesOnTransfer;
    address public hookVenue;
    address public hookTerminal;
    address public hookFrom;
    address public hookTo;
    uint256 public hookBurnShares;
    address public reentryFrom;
    address public reentryTo;
    address public reentryTarget;
    bool public reentryBlocked;
    bytes4 public reentrySelector;
    bool private _inCallback;

    constructor() ERC20("Push derivation asset", "PADA") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burnForTest(address from, uint256 amount) external {
        _burn(from, amount);
    }

    function setTaxed(bool value) external {
        taxed = value;
    }

    function setTaxRoute(address from, address to, bool value) external {
        taxedFrom = from;
        taxedTo = to;
        routeTaxed = value;
    }

    function setSurchargeRoute(address from, address to, bool value) external {
        surchargeFrom = from;
        surchargeTo = to;
        routeSurcharge = value;
    }

    function setVenueShareBurnHook(address venue, address terminal, uint256 shares) external {
        hookVenue = venue;
        hookTerminal = terminal;
        hookFrom = msg.sender;
        hookTo = terminal;
        hookBurnShares = shares;
        burnVenueSharesOnTransfer = true;
    }

    function setVenueShareBurnRoute(address venue, address terminal, address from, address to, uint256 shares)
        external
    {
        hookVenue = venue;
        hookTerminal = terminal;
        hookFrom = from;
        hookTo = to;
        hookBurnShares = shares;
        burnVenueSharesOnTransfer = true;
    }

    function clearVenueShareBurnHook() external {
        burnVenueSharesOnTransfer = false;
    }

    function configureReentry(address from, address to, address target) external {
        reentryFrom = from;
        reentryTo = to;
        reentryTarget = target;
        reentryBlocked = false;
        reentrySelector = bytes4(0);
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (burnVenueSharesOnTransfer && from == hookFrom && to == hookTo) {
            burnVenueSharesOnTransfer = false;
            IPADShareBurn(hookVenue).confiscateShares(hookTerminal, hookBurnShares);
        }
        bool shouldTax = taxed || (routeTaxed && from == taxedFrom && to == taxedTo);
        bool shouldSurcharge = routeSurcharge && from == surchargeFrom && to == surchargeTo;
        if (shouldSurcharge && amount != 0) {
            super._update(from, to, amount);
            super._update(from, address(0), 1);
        } else if (shouldTax && from != address(0) && to != address(0) && amount != 0) {
            super._update(from, to, amount - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, amount);
        }
        if (!_inCallback && from == reentryFrom && to == reentryTo && reentryTarget != address(0)) {
            _inCallback = true;
            (bool ok, bytes memory reason) = reentryTarget.call(abi.encodeCall(PushStreaming4626.checkpointExit, ()));
            _inCallback = false;
            reentryBlocked = !ok;
            if (reason.length >= 4) {
                bytes4 selector;
                assembly ("memory-safe") {
                    selector := mload(add(reason, 0x20))
                }
                reentrySelector = selector;
            }
        }
    }
}

/// @dev Two terminal assets mint one venue share. Native remaining work is share-denominated.
contract PADTwoAssetsPerShareVenue is ERC20 {
    struct RequestState {
        uint256 remaining;
        uint256 paid;
        bool terminal;
    }

    struct Snapshot {
        uint8 stage;
        uint256 authenticated;
        uint256 supply;
        uint256 physicalShares;
        uint256 activeTicket;
        uint256 activeRemaining;
        uint256 activePaid;
        uint256 stateIndex;
        uint256 receiptIndex;
        uint256 inertBalance;
    }

    IERC20 public immutable underlying;
    address public terminal;
    uint256 public nextRequestId = 1;
    uint256 public immediatePhysical;
    uint256 public immediateCounter;
    uint256 public immediateRemaining;
    bool public immediateRemainingConfigured;
    bool public immediateTerminal;
    uint8 public requestFault; // 1=revert, 2=malformed, 3=gas, 4=zero id, 5=short retire, 6=controller mutation
    uint8 public statusFault; // 1=revert, 2=gas, 3=short, 4=bad bool
    bool public callbacksEnabled;
    mapping(address account => mapping(uint256 requestId => RequestState)) public requests;
    Snapshot[] private _snapshots;

    constructor(IERC20 underlying_) ERC20("Push derivation venue share", "PADVS") {
        underlying = underlying_;
    }

    function configureTerminal(address terminal_) external {
        terminal = terminal_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function convertToShares(uint256 assets) external pure returns (uint256) {
        return assets / 2;
    }

    function previewDeposit(uint256 assets) external pure returns (uint256) {
        return assets / 2;
    }

    function previewRedeem(uint256 shares) external pure returns (uint256) {
        return shares * 2;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        underlying.transferFrom(msg.sender, address(this), assets);
        shares = assets / 2;
        _mint(receiver, shares);
        _capture(1);
    }

    function request(uint256 shares) external returns (uint256 requestId) {
        if (requestFault == 1) revert("request fault");
        if (requestFault == 2) {
            assembly ("memory-safe") {
                mstore8(0, 1)
                return(0, 1)
            }
        }
        if (requestFault == 3) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        requestId = requestFault == 4 ? 0 : nextRequestId++;
        _burn(msg.sender, requestFault == 5 && shares != 0 ? shares - 1 : shares);
        RequestState storage state = requests[msg.sender][requestId];
        state.remaining = immediateRemainingConfigured ? immediateRemaining : shares;
        state.paid = immediateCounter;
        state.terminal = immediateTerminal;
        if (requestFault == 6) {
            address controller = IPushStreaming4626(msg.sender).controller();
            PADAsset(address(underlying)).burnForTest(controller, 1);
        }
        if (immediatePhysical != 0) underlying.transfer(msg.sender, immediatePhysical);
        _capture(2);
    }

    function status(address account, uint256 requestId)
        external
        view
        returns (uint256 remainingUnits, uint256 cumulativePaid, bool terminal_)
    {
        if (statusFault == 1) revert("status fault");
        if (statusFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        RequestState memory state = requests[account][requestId];
        if (statusFault == 3) {
            assembly ("memory-safe") {
                mstore(0, mload(state))
                return(0, 32)
            }
        }
        if (statusFault == 4) {
            assembly ("memory-safe") {
                mstore(0, mload(state))
                mstore(32, mload(add(state, 32)))
                mstore(64, 2)
                return(0, 96)
            }
        }
        return (state.remaining, state.paid, state.terminal);
    }

    function push(address account, uint256 id, uint256 physical, uint256 counter, uint256 remaining, bool terminal_)
        external
    {
        RequestState storage state = requests[account][id];
        state.remaining = remaining;
        state.paid += counter;
        state.terminal = terminal_;
        if (physical != 0) underlying.transfer(account, physical);
    }

    function distort(address account, uint256 id, uint256 remaining, uint256 paid, bool terminal_) external {
        requests[account][id] = RequestState({remaining: remaining, paid: paid, terminal: terminal_});
    }

    function setImmediate(uint256 physical, uint256 counter, uint256 remaining, bool terminal_) external {
        immediatePhysical = physical;
        immediateCounter = counter;
        immediateRemaining = remaining;
        immediateRemainingConfigured = true;
        immediateTerminal = terminal_;
    }

    function resetImmediate() external {
        immediatePhysical = 0;
        immediateCounter = 0;
        immediateRemaining = 0;
        immediateRemainingConfigured = false;
        immediateTerminal = false;
    }

    function setRequestFault(uint8 value) external {
        requestFault = value;
    }

    function setStatusFault(uint8 value) external {
        statusFault = value;
    }

    function setNextRequestId(uint256 value) external {
        nextRequestId = value;
    }

    function setCallbacksEnabled(bool value) external {
        callbacksEnabled = value;
    }

    function resetSnapshots() external {
        delete _snapshots;
    }

    function snapshotCount() external view returns (uint256) {
        return _snapshots.length;
    }

    function snapshotAt(uint256 index) external view returns (Snapshot memory) {
        return _snapshots[index];
    }

    function rawTransfer(address to, uint256 amount) external {
        underlying.transfer(to, amount);
    }

    function donateShares(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function confiscateShares(address from, uint256 amount) external {
        _burn(from, amount);
    }

    function _capture(uint8 stage) private {
        if (!callbacksEnabled) return;
        IPushStreaming4626 child = IPushStreaming4626(terminal);
        _snapshots.push(
            Snapshot({
                stage: stage,
                authenticated: child.authenticatedInnerShares(),
                supply: child.totalSupply(),
                physicalShares: balanceOf(terminal),
                activeTicket: child.activeTicketId(),
                activeRemaining: child.activeRemainingUnits(),
                activePaid: child.activeCumulativePaid(),
                stateIndex: child.stateIndex(),
                receiptIndex: child.receiptIndex(),
                inertBalance: child.inertTerminalBalance()
            })
        );
    }
}

contract PADRawDeployer {
    function deploy(
        bytes32 familyId,
        uint64 familyVersion,
        address controller,
        address venue,
        address asset,
        uint8 capabilities,
        bytes32 finalityProfileHash
    ) external returns (address) {
        return address(
            new PushStreaming4626(familyId, familyVersion, controller, venue, asset, capabilities, finalityProfileHash)
        );
    }
}

contract PADAlternateRuntimeVenue {
    function maxDeposit(address) external pure returns (uint256) {
        return 1;
    }

    function balanceOf(address) external pure returns (uint256) {
        return type(uint256).max;
    }
}

/// @notice Pre-edit proof that the stored authenticated mirror equals independently measured active rights.
contract PushAuthenticatedSharesDerivationEquivalenceTest is Test {
    bytes32 private constant FAMILY_ID = keccak256("PUSH_STREAMING_V1");
    uint64 private constant FAMILY_VERSION = 1;
    address private constant KEEPER = address(0xBEEF);
    address private constant ALICE = address(0xA11CE);
    bytes32 private constant EXTERNAL_KEY_DOMAIN = keccak256("membrane.push-streaming.external-key.v1");
    bytes32 private constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    bytes32 private constant DEPOSIT_TOPIC = keccak256("Deposit(address,address,uint256,uint256)");
    bytes32 private constant TICKET_OPENED_TOPIC = keccak256(
        "TicketOpened(uint256,address,bytes32,uint8,address,address,address,address,uint256,uint256,uint256,uint256,uint64)"
    );
    bytes32 private constant RECEIPT_RECORDED_TOPIC = keccak256("TerminalReceiptRecorded(uint256,uint256,uint256)");
    bytes32 private constant TICKET_SETTLED_TOPIC = keccak256("TicketSettled(uint256,uint256,uint256)");
    bytes32 private constant EXIT_REQUESTED_TOPIC =
        keccak256("ExitRequested(uint256,uint256,uint256,uint256,uint256,uint256,bool)");
    bytes32 private constant EXIT_CHECKPOINTED_TOPIC =
        keccak256("ExitCheckpointed(uint256,uint256,address,uint256,uint256,uint256,uint256,bool)");
    uint8 private constant OP_SSTORE = 0x55;
    uint8 private constant OP_LOG3 = 0xA3;
    uint256 private constant TOTAL_SUPPLY_SLOT = 2;
    uint256 private constant AUTHENTICATED_SLOT = 5;

    struct LocalState {
        uint256 authenticated;
        uint256 supply;
        uint256 controllerShares;
        uint256 physicalShares;
        uint256 ticketCount;
        uint256 activeTicket;
        uint256 activeRequest;
        uint256 activeRemaining;
        uint256 activePaid;
        uint256 receiptIndex;
        uint256 stateIndex;
        uint256 inert;
        uint256 controllerAssets;
        uint256 childAssets;
        uint256 venueAssets;
        uint256 nextRequestId;
    }

    PADAsset private asset;
    PADTwoAssetsPerShareVenue private venue;
    PushStreaming4626Factory private factory;
    PushStreaming4626 private terminal;
    IAsyncExitLedger private ledger;

    uint256 private ghostActive;
    uint256 private ghostPendingShares;
    uint256 private ghostPendingBasis;
    uint256 private ghostTicketId;
    uint256 private ghostNativeRequestId;
    bytes32 private ghostWorkRoot;
    uint256 private ghostRemaining;
    uint256 private ghostCumulativePaid;
    uint256 private ghostReceipts;

    function setUp() public {
        asset = new PADAsset();
        venue = new PADTwoAssetsPerShareVenue(asset);
        factory = _newFactory();
        terminal = PushStreaming4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        venue.configureTerminal(address(terminal));
        asset.mint(address(this), 1000e18);
        asset.approve(address(terminal), type(uint256).max);
        _assertGhosts();
    }

    function test_RawGetterAbiNonOneToOneAndRepeatedPartialCycles() public {
        bytes4 selector = bytes4(keccak256("authenticatedInnerShares()"));
        assertEq(selector, IPushStreaming4626.authenticatedInnerShares.selector);
        _assertRawAuthenticated(selector, 0);

        _deposit(20e18);
        assertEq(ghostActive, 10e18);
        _assertRawAuthenticated(selector, 10e18);
        (, uint256 id,,) = _request(10e18, 19e18);
        _assertRawAuthenticated(selector, 0);
        venue.push(address(terminal), id, 8e18, 8e18, 5e18, false);
        _checkpoint();
        venue.push(address(terminal), id, 10e18, 10e18, 0, true);
        _checkpoint();
        _assertRawAuthenticated(selector, 0);

        _deposit(8e18);
        assertEq(ghostActive, 4e18);
        (, id,,) = _request(4e18, 7e18);
        venue.push(address(terminal), id, 3e18, 3e18, 2e18, false);
        _checkpoint();
        venue.push(address(terminal), id, 4e18, 4e18, 0, true);
        _checkpoint();
        _assertRawAuthenticated(selector, 0);
    }

    function test_ControllerRightsDonationsAndNontransferability() public {
        _deposit(40e18);
        asset.mint(address(terminal), 7e18);
        venue.donateShares(address(terminal), 9e18);
        _assertGhosts();
        assertEq(venue.balanceOf(address(terminal)), 29e18);
        assertEq(terminal.totalAssets(), 40e18);
        _deposit(4e18);
        assertEq(ghostActive, 22e18);

        asset.mint(ALICE, 4e18);
        vm.startPrank(ALICE);
        asset.approve(address(terminal), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(PushStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.deposit(4e18, ALICE);
        vm.expectRevert(abi.encodeWithSelector(PushStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.requestExit(1, 1);
        vm.stopPrank();
        vm.expectRevert(PushStreaming4626.SharesNotTransferable.selector);
        terminal.transfer(ALICE, 1);
        vm.expectRevert(PushStreaming4626.SharesNotTransferable.selector);
        terminal.approve(ALICE, 1);
        _request(10e18, 19e18);
        _assertGhosts();
    }

    function test_CallbackSnapshotsAndExactCrossContractEventOrder() public {
        venue.setCallbacksEnabled(true);
        vm.recordLogs();
        _deposit(20e18);
        Vm.Log[] memory depositLogs = vm.getRecordedLogs();
        _assertDepositOrder(depositLogs);
        PADTwoAssetsPerShareVenue.Snapshot memory depositSnap = venue.snapshotAt(0);
        assertEq(depositSnap.stage, 1);
        assertEq(depositSnap.authenticated, 0);
        assertEq(depositSnap.supply, 0);
        assertEq(depositSnap.physicalShares, 10e18);

        venue.resetSnapshots();
        vm.recordLogs();
        (, uint256 id,,) = _request(10e18, 18e18);
        Vm.Log[] memory requestLogs = vm.getRecordedLogs();
        _assertRequestOrder(requestLogs);
        PADTwoAssetsPerShareVenue.Snapshot memory requestSnap = venue.snapshotAt(0);
        assertEq(requestSnap.stage, 2);
        assertEq(requestSnap.authenticated, 10e18);
        assertEq(requestSnap.supply, 10e18);
        assertEq(requestSnap.physicalShares, 0);
        assertEq(requestSnap.activeTicket, 0);

        venue.push(address(terminal), id, 18e18, 18e18, 0, true);
        vm.recordLogs();
        _checkpoint();
        _assertCheckpointOrder(vm.getRecordedLogs(), true);
    }

    function test_TraceNoRemovedMirrorAndSupplyBeforeAnnouncements() public {
        if (!vm.envOr("PUSH_AUTH_ORDER_TRACE", false)) return;
        vm.startDebugTraceRecording();
        _deposit(20e18);
        _assertPostDerivationTrace(vm.stopAndReturnDebugTraceRecording(), "deposit");
        venue.setImmediate(3e18, 3e18, 0, true);
        vm.startDebugTraceRecording();
        _request(10e18, 20e18);
        _assertPostDerivationTrace(vm.stopAndReturnDebugTraceRecording(), "immediate terminal request");
    }

    function test_ImmediatePartialAndImmediateTerminalCounterAccounting() public {
        _deposit(28e18);
        asset.mint(address(terminal), 7e18);
        venue.setImmediate(5e18, 3e18, 5e18, false);
        uint256 controllerBefore = asset.balanceOf(address(this));
        (uint256 ticket, uint256 id, uint256 receipt, bool done) = _request(10e18, 9e18);
        assertFalse(done);
        assertEq(receipt, 3e18);
        assertEq(asset.balanceOf(address(this)), controllerBefore + 3e18);
        assertEq(terminal.activeRemainingUnits(), 5e18);
        assertEq(terminal.activeCumulativePaid(), 3e18);
        assertEq(terminal.inertTerminalBalance(), 9e18);
        assertEq(terminal.receiptIndex(), 1);
        assertEq(asset.balanceOf(address(terminal)), 9e18);
        assertEq(ledger.ticket(ticket).cumulativeTerminalReceipts, 3e18);
        venue.push(address(terminal), id, 6e18, 6e18, 0, true);
        _checkpoint();

        venue.setImmediate(3e18, 3e18, 0, true);
        vm.recordLogs();
        (ticket,, receipt, done) = _request(4e18, 4e18);
        _assertImmediateTerminalRequestOrder(vm.getRecordedLogs());
        assertTrue(done);
        assertEq(receipt, 3e18);
        assertEq(uint8(ledger.ticket(ticket).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(ledger.ticket(ticket).realizedLoss, 1e18);
        _assertGhosts();
    }

    function test_CounterAuthorityDonationExclusionAndZeroPayObjectiveProgress() public {
        _deposit(40e18);
        (, uint256 id,,) = _request(20e18, 20e18);
        asset.mint(address(terminal), 7e18);
        vm.expectRevert(PushStreaming4626.NoObjectiveProgress.selector);
        terminal.checkpointExit();

        venue.push(address(terminal), id, 0, 0, 10e18, false);
        (uint256 receipt,) = _checkpoint();
        assertEq(receipt, 0);
        assertEq(terminal.inertTerminalBalance(), 7e18);
        assertEq(terminal.receiptIndex(), 0);

        venue.push(address(terminal), id, 0, 5e18, 5e18, false);
        LocalState memory pushed = _snapshot();
        vm.expectPartialRevert(PushStreaming4626.InsufficientPhysicalReceipt.selector);
        terminal.checkpointExit();
        _assertSnapshot(pushed);
        venue.rawTransfer(address(terminal), 5e18);
        (receipt,) = _checkpoint();
        assertEq(receipt, 5e18);
        assertEq(terminal.inertTerminalBalance(), 7e18);
    }

    function test_RequestFaultsRollbackAllActivePendingAndPhysicalFacts() public {
        _deposit(40e18);
        for (uint8 fault = 1; fault <= 6; ++fault) {
            venue.setRequestFault(fault);
            LocalState memory before = _snapshot();
            if (fault == 2) vm.expectPartialRevert(PushStreaming4626.MalformedReturn.selector);
            else if (fault == 4) vm.expectPartialRevert(PushStreaming4626.InvalidNativeRequestId.selector);
            else if (fault == 5) vm.expectPartialRevert(PushStreaming4626.InvalidInnerShareDelta.selector);
            else if (fault == 6) vm.expectPartialRevert(PushStreaming4626.InvalidTerminalAssetDelta.selector);
            else vm.expectPartialRevert(PushStreaming4626.ExternalCallFailed.selector);
            if (fault == 3) terminal.requestExit{gas: 500_000}(10e18, 19e18);
            else terminal.requestExit(10e18, 19e18);
            _assertSnapshot(before);
        }
        venue.setRequestFault(0);
        venue.setImmediate(0, 0, 0, false);
        LocalState memory beforeInvalid = _snapshot();
        vm.expectPartialRevert(PushStreaming4626.InvalidNativeTerminalState.selector);
        terminal.requestExit(10e18, 19e18);
        _assertSnapshot(beforeInvalid);
        venue.setImmediate(0, 0, 11e18, false);
        vm.expectPartialRevert(PushStreaming4626.NativeRequestNotOpened.selector);
        terminal.requestExit(10e18, 19e18);
        _assertSnapshot(beforeInvalid);

        asset.mint(address(terminal), 7e18);
        venue.setImmediate(2e18, 3e18, 5e18, false);
        LocalState memory beforeShortPhysical = _snapshot();
        vm.expectRevert(abi.encodeWithSelector(PushStreaming4626.InsufficientPhysicalReceipt.selector, 10e18, 9e18));
        terminal.requestExit(10e18, 19e18);
        _assertSnapshot(beforeShortPhysical);
    }

    function test_CheckpointStatusFinalityCounterAndPhysicalFailuresKeepLocalStateAtomic() public {
        _deposit(40e18);
        (, uint256 id,,) = _request(20e18, 20e18);
        venue.distort(address(terminal), id, 21e18, 0, false);
        _expectCheckpointRollback(PushStreaming4626.NativeRemainingIncreased.selector, false);
        venue.distort(address(terminal), id, 20e18, 1, true);
        _expectCheckpointRollback(PushStreaming4626.InvalidNativeTerminalState.selector, false);
        venue.distort(address(terminal), id, 0, 1, false);
        _expectCheckpointRollback(PushStreaming4626.InvalidNativeTerminalState.selector, false);
        venue.distort(address(terminal), id, 20e18, 0, false);
        _expectCheckpointRollback(PushStreaming4626.NoObjectiveProgress.selector, true);

        for (uint8 fault = 1; fault <= 4; ++fault) {
            venue.setStatusFault(fault);
            bytes4 selector = fault == 3
                ? PushStreaming4626.MalformedReturn.selector
                : fault == 4 ? PushStreaming4626.MalformedBool.selector : PushStreaming4626.ExternalCallFailed.selector;
            _expectCheckpointRollback(selector, false);
        }
        venue.setStatusFault(0);
        venue.push(address(terminal), id, 5e18, 5e18, 15e18, false);
        _checkpoint();
        venue.distort(address(terminal), id, 14e18, 4e18, false);
        _expectCheckpointRollback(PushStreaming4626.NativeCumulativeDecreased.selector, false);
        venue.distort(address(terminal), id, 13e18, 10e18, false);
        _expectCheckpointRollback(PushStreaming4626.InsufficientPhysicalReceipt.selector, false);
    }

    function test_PhysicalActiveLossCannotEraseOrBlockPendingRecovery() public {
        _deposit(80e18);
        (uint256 ticket, uint256 id,,) = _request(30e18, 30e18);
        venue.confiscateShares(address(terminal), 5e18);
        venue.push(address(terminal), id, 30e18, 30e18, 0, true);
        _checkpointAs(KEEPER);
        assertEq(uint8(ledger.ticket(ticket).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(ghostActive, 10e18);
        assertEq(venue.balanceOf(address(terminal)), 5e18);
        vm.expectPartialRevert(PushStreaming4626.InsufficientAuthenticatedBacking.selector);
        terminal.totalAssets();
        assertEq(terminal.maxDeposit(address(this)), 0);
        vm.expectRevert(
            abi.encodeWithSelector(PushStreaming4626.InsufficientAuthenticatedBacking.selector, 5e18, 10e18)
        );
        terminal.requestExit(1e18, 1e18);
        _assertGhosts();
    }

    function test_DepositBackingGuardCatchesPostMaxDepositCallbackLoss() public {
        _deposit(40e18);
        LocalState memory before = _snapshot();
        assertGt(terminal.maxDeposit(address(this)), 4e18);
        asset.setVenueShareBurnHook(address(venue), address(terminal), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(PushStreaming4626.InsufficientAuthenticatedBacking.selector, 19e18, 20e18)
        );
        terminal.deposit(4e18, address(this));
        _assertSnapshot(before);
    }

    function test_ExactDeliveryTaxSurchargeAndReentryRollback() public {
        _deposit(40e18);
        (, uint256 id,,) = _request(20e18, 20e18);
        venue.push(address(terminal), id, 5e18, 5e18, 15e18, false);
        asset.setTaxRoute(address(terminal), address(this), true);
        LocalState memory pushed = _snapshot();
        vm.expectPartialRevert(PushStreaming4626.InvalidTerminalAssetDelta.selector);
        terminal.checkpointExit();
        _assertSnapshot(pushed);
        asset.setTaxRoute(address(terminal), address(this), false);
        _checkpoint();

        venue.push(address(terminal), id, 5e18, 5e18, 10e18, false);
        asset.mint(address(terminal), 1);
        asset.setSurchargeRoute(address(terminal), address(this), true);
        pushed = _snapshot();
        vm.expectPartialRevert(PushStreaming4626.InvalidTerminalAssetDelta.selector);
        terminal.checkpointExit();
        _assertSnapshot(pushed);
        asset.setSurchargeRoute(address(terminal), address(this), false);
        asset.configureReentry(address(terminal), address(this), address(terminal));
        _checkpoint();
        assertTrue(asset.reentryBlocked());
        assertEq(asset.reentrySelector(), bytes4(keccak256("ReentrancyGuardReentrantCall()")));
    }

    function test_RequestAndCheckpointRejectActiveShareMutationDuringDelivery() public {
        _deposit(40e18);
        venue.setImmediate(2e18, 2e18, 5e18, false);
        LocalState memory beforeRequest = _snapshot();
        asset.setVenueShareBurnRoute(address(venue), address(terminal), address(terminal), address(this), 1e18);
        vm.expectPartialRevert(PushStreaming4626.InvalidInnerShareDelta.selector);
        terminal.requestExit(10e18, 10e18);
        _assertSnapshot(beforeRequest);

        asset.clearVenueShareBurnHook();
        (, uint256 id,,) = _request(10e18, 10e18);
        venue.push(address(terminal), id, 3e18, 3e18, 0, true);
        LocalState memory beforeCheckpoint = _snapshot();
        asset.setVenueShareBurnRoute(address(venue), address(terminal), address(terminal), address(this), 1e18);
        vm.expectPartialRevert(PushStreaming4626.InvalidInnerShareDelta.selector);
        terminal.checkpointExit();
        _assertSnapshot(beforeCheckpoint);
        asset.clearVenueShareBurnHook();
        _checkpoint();
    }

    function test_RuntimeMutationClosesViewsDepositRequestAndCheckpoint() public {
        _deposit(20e18);
        bytes memory originalRuntime = address(venue).code;
        vm.etch(address(venue), address(new PADAlternateRuntimeVenue()).code);
        vm.expectRevert(PushStreaming4626.AuthenticatedValueUnavailable.selector);
        terminal.totalAssets();
        assertEq(terminal.maxDeposit(address(this)), 0);
        vm.expectPartialRevert(PushStreaming4626.VenueRuntimeChanged.selector);
        terminal.deposit(2e18, address(this));
        vm.expectPartialRevert(PushStreaming4626.VenueRuntimeChanged.selector);
        terminal.requestExit(1e18, 1e18);

        vm.etch(address(venue), originalRuntime);
        _request(10e18, 20e18);
        vm.etch(address(venue), address(new PADAlternateRuntimeVenue()).code);
        vm.expectPartialRevert(PushStreaming4626.VenueRuntimeChanged.selector);
        terminal.checkpointExit();
    }

    function test_KeeperProvenanceReplayFactoryFactsAndCancellationAbsence() public {
        _deposit(40e18);
        (uint256 ticket, uint256 id,,) = _request(20e18, 20e18);
        bytes32 expectedKey =
            keccak256(abi.encode(EXTERNAL_KEY_DOMAIN, block.chainid, address(terminal), address(venue), id));
        assertEq(ledger.ticket(ticket).externalKey, expectedKey);
        assertTrue(terminal.nativeRequestUsed(id));
        vm.expectRevert(abi.encodeWithSelector(PushStreaming4626.ActiveRequest.selector, ticket));
        terminal.requestExit(1, 1);

        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.NotVault.selector, address(this)));
        ledger.cancel(ticket, 20e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                AsyncExitLedger.CapabilityNotEnabled.selector, ticket, IAsyncExitLedger.Capability.CANCELLABLE
            )
        );
        vm.prank(address(terminal));
        ledger.cancel(ticket, 20e18);

        venue.push(address(terminal), id, 20e18, 20e18, 0, true);
        _checkpointAs(KEEPER);
        _deposit(20e18);
        venue.setNextRequestId(id);
        vm.expectRevert(abi.encodeWithSelector(PushStreaming4626.NativeRequestAlreadyUsed.selector, id));
        terminal.requestExit(10e18, 20e18);

        bytes32 config = factory.configurationHash(address(this), address(venue), address(asset));
        assertEq(factory.predictTerminal(address(this), address(venue), address(asset)), address(terminal));
        assertEq(factory.terminalFor(config), address(terminal));
        assertTrue(factory.isFactoryTerminal(address(terminal)));
        address head = factory.initCodeStore();
        address tail = factory.initCodeStoreTail();
        assertEq(uint8(_runtimeFirstByte(head)), 0, "head STOP prefix");
        assertEq(uint8(_runtimeFirstByte(tail)), 0, "tail STOP prefix");
        assertEq(head.code.length, factory.initCodeStorePayloadLength() + 1);
        assertEq(tail.code.length, factory.initCodeStoreTailPayloadLength() + 1);
        assertEq(head.codehash, factory.initCodeStoreCodehash());
        assertEq(tail.codehash, factory.initCodeStoreTailCodehash());
        assertEq(
            factory.initCodeStorePayloadLength() + factory.initCodeStoreTailPayloadLength(),
            factory.childCreationCodeLength()
        );
        assertEq(factory.childCreationCodeLength(), type(PushStreaming4626).creationCode.length);
        assertEq(factory.childCreationCodeHash(), keccak256(type(PushStreaming4626).creationCode));

        PADTwoAssetsPerShareVenue foreignVenue = new PADTwoAssetsPerShareVenue(asset);
        PADRawDeployer raw = new PADRawDeployer();
        address lookalike = raw.deploy(
            factory.familyId(),
            factory.familyVersion(),
            address(this),
            address(foreignVenue),
            address(asset),
            factory.capabilities(),
            factory.finalityProfileHash()
        );
        assertFalse(factory.isFactoryTerminal(lookalike));
    }

    function test_ZeroShortAndExcessReceiptsClassifyOnlyAtTerminal() public {
        _deposit(60e18);
        (uint256 zeroTicket, uint256 zeroId,,) = _request(10e18, 12e18);
        venue.push(address(terminal), zeroId, 0, 0, 5e18, false);
        _checkpoint();
        assertEq(ledger.ticket(zeroTicket).realizedLoss, 0);
        venue.push(address(terminal), zeroId, 0, 0, 0, true);
        _checkpoint();
        assertEq(ledger.ticket(zeroTicket).realizedLoss, 12e18);

        (uint256 shortTicket, uint256 shortId,,) = _request(10e18, 12e18);
        venue.push(address(terminal), shortId, 7e18, 7e18, 0, true);
        _checkpoint();
        assertEq(ledger.ticket(shortTicket).realizedLoss, 5e18);

        (uint256 gainTicket, uint256 gainId,,) = _request(10e18, 7e18);
        venue.push(address(terminal), gainId, 10e18, 10e18, 0, true);
        _checkpoint();
        assertEq(ledger.ticket(gainTicket).realizedYield, 3e18);
    }

    function test_StateAndReceiptIndicesAdvanceOnlyForObjectiveFactsAndTerminalClears() public {
        _deposit(40e18);
        (, uint256 id,,) = _request(20e18, 20e18);
        assertEq(terminal.stateIndex(), 1);
        assertEq(terminal.receiptIndex(), 0);
        venue.push(address(terminal), id, 0, 0, 10e18, false);
        _checkpoint();
        assertEq(terminal.stateIndex(), 2);
        assertEq(terminal.receiptIndex(), 0);
        venue.push(address(terminal), id, 5e18, 5e18, 5e18, false);
        _checkpoint();
        assertEq(terminal.stateIndex(), 3);
        assertEq(terminal.receiptIndex(), 1);
        venue.push(address(terminal), id, 5e18, 5e18, 0, true);
        _checkpoint();
        assertEq(terminal.stateIndex(), 4);
        assertEq(terminal.receiptIndex(), 2);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.activeNativeRequestId(), 0);
        assertEq(terminal.activeRemainingUnits(), 0);
        assertEq(terminal.activeCumulativePaid(), 0);
    }

    function _deposit(uint256 assets) private returns (uint256 shares) {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        shares = terminal.deposit(assets, address(this));
        uint256 afterPhysical = venue.balanceOf(address(terminal));
        uint256 measured = afterPhysical - beforePhysical;
        assertEq(shares, measured);
        ghostActive += measured;
        _assertGhosts();
    }

    function _request(uint256 shares, uint256 basis)
        private
        returns (uint256 ticketId, uint256 nativeRequestId, uint256 immediateReceipt, bool terminal_)
    {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        uint256 controllerBefore = asset.balanceOf(address(this));
        (ticketId, nativeRequestId, immediateReceipt, terminal_) = terminal.requestExit(shares, basis);
        uint256 afterPhysical = venue.balanceOf(address(terminal));
        uint256 controllerAfter = asset.balanceOf(address(this));
        uint256 measured = beforePhysical - afterPhysical;
        uint256 measuredReceipt = controllerAfter - controllerBefore;
        (uint256 nativeRemaining, uint256 nativeCumulativePaid, bool nativeTerminal) =
            venue.status(address(terminal), nativeRequestId);
        assertEq(measured, shares);
        assertEq(immediateReceipt, measuredReceipt);
        assertEq(immediateReceipt, nativeCumulativePaid);
        assertEq(terminal_, nativeTerminal);
        ghostActive -= measured;
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        bytes32 expectedKey = keccak256(
            abi.encode(EXTERNAL_KEY_DOMAIN, block.chainid, address(terminal), address(venue), nativeRequestId)
        );
        assertEq(facts.externalKey, expectedKey);
        assertEq(facts.beneficiary, address(this));
        assertEq(facts.retiredReceiptUnits, measured);
        assertEq(facts.reservedPrincipalBasis, basis);
        assertEq(facts.cumulativeTerminalReceipts, measuredReceipt);
        if (terminal_) {
            assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
            _assertGhosts();
        } else {
            ghostPendingShares = measured;
            ghostPendingBasis = basis;
            ghostTicketId = ticketId;
            ghostNativeRequestId = nativeRequestId;
            ghostWorkRoot = expectedKey;
            ghostRemaining = nativeRemaining;
            ghostCumulativePaid = nativeCumulativePaid;
            ghostReceipts = measuredReceipt;
            assertEq(terminal.activeRemainingUnits(), nativeRemaining);
            assertEq(terminal.activeCumulativePaid(), nativeCumulativePaid);
            _assertPendingLive();
        }
    }

    function _checkpoint() private returns (uint256 receipt, bool terminal_) {
        return _checkpointAs(address(this));
    }

    function _checkpointAs(address caller) private returns (uint256 receipt, bool terminal_) {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        uint256 controllerBefore = asset.balanceOf(address(this));
        vm.prank(caller);
        (uint256 ticketId, uint256 nativeRequestId, uint256 paid, bool done) = terminal.checkpointExit();
        uint256 measuredReceipt = asset.balanceOf(address(this)) - controllerBefore;
        assertEq(paid, measuredReceipt);
        receipt = measuredReceipt;
        terminal_ = done;
        assertEq(ticketId, ghostTicketId);
        assertEq(nativeRequestId, ghostNativeRequestId);
        assertEq(venue.balanceOf(address(terminal)), beforePhysical);
        (uint256 remaining, uint256 cumulativePaid, bool nativeTerminal) =
            venue.status(address(terminal), nativeRequestId);
        assertEq(done, nativeTerminal);
        ghostRemaining = remaining;
        ghostCumulativePaid = cumulativePaid;
        ghostReceipts += measuredReceipt;
        if (!done) {
            _assertPendingLive();
        } else {
            IAsyncExitLedger.Ticket memory facts = ledger.ticket(ghostTicketId);
            assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
            assertEq(facts.cumulativeTerminalReceipts, ghostReceipts);
            ghostPendingShares = 0;
            ghostPendingBasis = 0;
            ghostTicketId = 0;
            ghostNativeRequestId = 0;
            ghostWorkRoot = bytes32(0);
            ghostRemaining = 0;
            ghostCumulativePaid = 0;
            ghostReceipts = 0;
            _assertGhosts();
        }
    }

    function _assertGhosts() private view {
        assertEq(terminal.authenticatedInnerShares(), ghostActive);
        assertEq(terminal.totalSupply(), ghostActive);
        assertEq(terminal.balanceOf(address(this)), ghostActive);
        if (ghostTicketId == 0) {
            assertEq(terminal.activeTicketId(), 0);
            assertEq(terminal.activeNativeRequestId(), 0);
            assertEq(terminal.activeRemainingUnits(), 0);
            assertEq(terminal.activeCumulativePaid(), 0);
        }
    }

    function _assertPendingLive() private view {
        _assertGhosts();
        assertEq(terminal.activeTicketId(), ghostTicketId);
        assertEq(terminal.activeNativeRequestId(), ghostNativeRequestId);
        assertEq(terminal.activeRemainingUnits(), ghostRemaining);
        assertEq(terminal.activeCumulativePaid(), ghostCumulativePaid);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ghostTicketId);
        assertEq(facts.beneficiary, address(this));
        assertEq(facts.externalKey, ghostWorkRoot);
        assertEq(facts.retiredReceiptUnits, ghostPendingShares);
        assertEq(facts.reservedPrincipalBasis, ghostPendingBasis);
        assertEq(facts.cumulativeTerminalReceipts, ghostReceipts);
        assertEq(facts.realizedYield, 0);
        assertEq(facts.realizedLoss, 0);
        if (ghostReceipts == 0) assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PENDING));
        else assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PARTIALLY_CLAIMED));
    }

    function _assertRawAuthenticated(bytes4 selector, uint256 expected) private view {
        (bool ok, bytes memory data) = address(terminal).staticcall(abi.encodeWithSelector(selector));
        assertTrue(ok);
        assertEq(data.length, 32);
        assertEq(abi.decode(data, (uint256)), expected);
    }

    function _snapshot() private view returns (LocalState memory value) {
        value.authenticated = terminal.authenticatedInnerShares();
        value.supply = terminal.totalSupply();
        value.controllerShares = terminal.balanceOf(address(this));
        value.physicalShares = venue.balanceOf(address(terminal));
        value.ticketCount = ledger.ticketCount();
        value.activeTicket = terminal.activeTicketId();
        value.activeRequest = terminal.activeNativeRequestId();
        value.activeRemaining = terminal.activeRemainingUnits();
        value.activePaid = terminal.activeCumulativePaid();
        value.receiptIndex = terminal.receiptIndex();
        value.stateIndex = terminal.stateIndex();
        value.inert = terminal.inertTerminalBalance();
        value.controllerAssets = asset.balanceOf(address(this));
        value.childAssets = asset.balanceOf(address(terminal));
        value.venueAssets = asset.balanceOf(address(venue));
        value.nextRequestId = venue.nextRequestId();
    }

    function _assertSnapshot(LocalState memory expected) private view {
        LocalState memory actual = _snapshot();
        assertEq(keccak256(abi.encode(actual)), keccak256(abi.encode(expected)));
        _assertGhosts();
        if (ghostTicketId != 0) _assertPendingLive();
    }

    function _expectCheckpointRollback(bytes4 selector, bool exact) private {
        LocalState memory before = _snapshot();
        if (exact) vm.expectRevert(selector);
        else vm.expectPartialRevert(selector);
        terminal.checkpointExit();
        _assertSnapshot(before);
    }

    function _assertDepositOrder(Vm.Log[] memory logs) private view {
        uint256 venueMint = _findLog(logs, address(venue), TRANSFER_TOPIC, 0);
        uint256 outerMint = _findLog(logs, address(terminal), TRANSFER_TOPIC, 0);
        uint256 announced = _findLog(logs, address(terminal), DEPOSIT_TOPIC, 0);
        assertLt(venueMint, outerMint);
        assertLt(outerMint, announced);
    }

    function _assertRequestOrder(Vm.Log[] memory logs) private view {
        uint256 venueBurn = _findLog(logs, address(venue), TRANSFER_TOPIC, 0);
        uint256 opened = _findLog(logs, address(ledger), TICKET_OPENED_TOPIC, 0);
        uint256 outerBurn = _findLog(logs, address(terminal), TRANSFER_TOPIC, 0);
        uint256 announced = _findLog(logs, address(terminal), EXIT_REQUESTED_TOPIC, 0);
        assertLt(venueBurn, opened);
        assertLt(opened, outerBurn);
        assertLt(outerBurn, announced);
    }

    function _assertImmediateTerminalRequestOrder(Vm.Log[] memory logs) private view {
        uint256 opened = _findLog(logs, address(ledger), TICKET_OPENED_TOPIC, 0);
        uint256 outerBurn = _findLog(logs, address(terminal), TRANSFER_TOPIC, 0);
        uint256 settled = _findLog(logs, address(ledger), TICKET_SETTLED_TOPIC, 0);
        uint256 delivered = _findTransfer(logs, address(asset), address(terminal), address(this));
        uint256 announced = _findLog(logs, address(terminal), EXIT_REQUESTED_TOPIC, 0);
        assertLt(opened, outerBurn);
        assertLt(outerBurn, settled);
        assertLt(settled, delivered);
        assertLt(delivered, announced);
    }

    function _assertCheckpointOrder(Vm.Log[] memory logs, bool terminal_) private view {
        uint256 recorded = _findLog(logs, address(ledger), RECEIPT_RECORDED_TOPIC, 0);
        uint256 delivered = _findTransfer(logs, address(asset), address(terminal), address(this));
        uint256 announced = _findLog(logs, address(terminal), EXIT_CHECKPOINTED_TOPIC, 0);
        assertLt(recorded, delivered);
        if (terminal_) {
            uint256 settled = _findLog(logs, address(ledger), TICKET_SETTLED_TOPIC, 0);
            assertLt(recorded, settled);
            assertLt(settled, delivered);
        }
        assertLt(delivered, announced);
    }

    function _findTransfer(Vm.Log[] memory logs, address emitter, address from, address to)
        private
        pure
        returns (uint256 index)
    {
        bytes32 fromTopic = bytes32(uint256(uint160(from)));
        bytes32 toTopic = bytes32(uint256(uint160(to)));
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == emitter && logs[i].topics.length == 3 && logs[i].topics[0] == TRANSFER_TOPIC
                    && logs[i].topics[1] == fromTopic && logs[i].topics[2] == toTopic
            ) return i;
        }
        revert("expected transfer not found");
    }

    function _findLog(Vm.Log[] memory logs, address emitter, bytes32 topic0, uint256 occurrence)
        private
        pure
        returns (uint256 index)
    {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length != 0 && logs[i].topics[0] == topic0) {
                if (seen == occurrence) return i;
                ++seen;
            }
        }
        revert("expected log not found");
    }

    function _assertPostDerivationTrace(Vm.DebugStep[] memory trace, string memory context) private view {
        uint256 supplyWrite = type(uint256).max;
        uint256 firstLog = type(uint256).max;
        uint256 secondLog = type(uint256).max;
        uint256 removedSlotWriteCount;
        for (uint256 i; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal)) continue;
            if (step.opcode == OP_SSTORE && step.stack.length != 0) {
                if (step.stack[0] == AUTHENTICATED_SLOT) ++removedSlotWriteCount;
                if (step.stack[0] == TOTAL_SUPPLY_SLOT && supplyWrite == type(uint256).max) supplyWrite = i;
            }
            if (step.opcode == OP_LOG3) {
                if (firstLog == type(uint256).max) firstLog = i;
                else if (secondLog == type(uint256).max) secondLog = i;
            }
        }
        assertEq(removedSlotWriteCount, 0, string.concat(context, " removed slot write count"));
        assertNotEq(supplyWrite, type(uint256).max, string.concat(context, " supply write"));
        assertNotEq(secondLog, type(uint256).max, string.concat(context, " terminal announcement"));
        assertLt(supplyWrite, firstLog, string.concat(context, " supply before Transfer"));
        assertLt(firstLog, secondLog, string.concat(context, " Transfer before announcement"));
    }

    function _newFactory() private returns (PushStreaming4626Factory built) {
        bytes memory template = type(PushStreaming4626).creationCode;
        uint256 split = template.length / 2;
        PushStreaming4626InitCodeStore head = new PushStreaming4626InitCodeStore(_slice(template, 0, split));
        PushStreaming4626InitCodeStore tail =
            new PushStreaming4626InitCodeStore(_slice(template, split, template.length));
        built = new PushStreaming4626Factory(FAMILY_ID, FAMILY_VERSION, address(head), address(tail));
    }

    function _slice(bytes memory input, uint256 start, uint256 end) private pure returns (bytes memory output) {
        output = new bytes(end - start);
        for (uint256 i; i < output.length; ++i) {
            output[i] = input[start + i];
        }
    }

    function _runtimeFirstByte(address target) private view returns (bytes1 first) {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            extcodecopy(target, ptr, 0, 1)
            first := mload(ptr)
        }
    }
}
