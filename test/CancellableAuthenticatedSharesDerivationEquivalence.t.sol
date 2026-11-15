// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {ICancellableStreaming4626} from "../contracts/interfaces/ICancellableStreaming4626.sol";
import {ICancellableStreamingVenue} from "../contracts/interfaces/ICancellableStreamingVenue.sol";
import {AsyncExitLedger} from "../contracts/vaults/AsyncExitLedger.sol";
import {CancellableStreaming4626} from "../contracts/vaults/CancellableStreaming4626.sol";
import {
    CancellableStreaming4626Factory,
    CancellableStreaming4626InitCodeStore
} from "../contracts/vaults/CancellableStreaming4626Factory.sol";

interface ICADShareBurn {
    function confiscateShares(address from, uint256 amount) external;
}

contract CADAsset is ERC20 {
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

    constructor() ERC20("Cancellable derivation asset", "CADA") {}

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
            ICADShareBurn(hookVenue).confiscateShares(hookTerminal, hookBurnShares);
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
            (bool ok, bytes memory reason) =
                reentryTarget.call(abi.encodeCall(CancellableStreaming4626.progressExit, ()));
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
contract CADTwoAssetsPerShareVenue is ERC20 {
    struct RequestState {
        uint256 remaining;
        ICancellableStreamingVenue.State state;
    }

    struct Snapshot {
        uint8 stage;
        uint256 authenticated;
        uint256 supply;
        uint256 physicalShares;
        uint256 activeTicket;
        uint256 activeRemaining;
        uint256 requestEpoch;
        uint256 progressIndex;
    }

    IERC20 public immutable underlying;
    address public terminal;
    uint256 public nextRequestId = 1;
    uint256 public claimStep;
    uint256 public claimPayoutOverride;
    uint8 public requestFault; // 1=revert, 2=malformed, 3=gas, 4=short retire, 5=child asset mutation, 6=controller mutation, 7=short remaining, 8=wrong state
    uint8 public claimFault; // 1=revert, 2=gas
    uint8 public cancelFault; // 1=revert, 2=gas
    uint8 public statusFault; // 1=revert, 2=gas, 3=short, 4=bad enum
    uint8 public postClaimStatusFault;
    uint8 public postCancelStatusFault;
    uint8 public claimStateMutation;
    uint8 public cancelMutation;
    bool public claimMutatesShares;
    bool public claimBurnsReceiverAsset;
    bool public zeroClaimPayout;
    bool public noClaimProgress;
    bool public callbacksEnabled;
    mapping(address account => mapping(uint256 requestId => RequestState)) public requests;
    Snapshot[] private _snapshots;

    constructor(IERC20 underlying_) ERC20("Cancellable derivation venue share", "CADVS") {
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
        requestId = nextRequestId++;
        _burn(msg.sender, requestFault == 4 && shares != 0 ? shares - 1 : shares);
        requests[msg.sender][requestId] = RequestState({
            remaining: requestFault == 7 ? shares - 1 : shares,
            state: requestFault == 8
                ? ICancellableStreamingVenue.State.SETTLED
                : ICancellableStreamingVenue.State.ACTIVE
        });
        if (requestFault == 5) underlying.transfer(msg.sender, 1);
        if (requestFault == 6) {
            address owner = ICancellableStreaming4626(msg.sender).controller();
            CADAsset(address(underlying)).burnForTest(owner, 1);
        }
        _capture(2);
    }

    function claim(uint256 requestId, address receiver) external {
        if (claimFault == 1) revert("claim fault");
        if (claimFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        RequestState storage value = requests[msg.sender][requestId];
        require(value.state == ICancellableStreamingVenue.State.ACTIVE, "inactive");
        uint256 amount = claimStep == 0 || claimStep > value.remaining ? value.remaining : claimStep;
        if (!noClaimProgress) {
            value.remaining -= amount;
            if (value.remaining == 0) value.state = ICancellableStreamingVenue.State.SETTLED;
        }
        if (claimMutatesShares) _burn(msg.sender, balanceOf(msg.sender));
        if (claimStateMutation == 1) value.state = ICancellableStreamingVenue.State.CANCELLED;
        if (claimStateMutation == 2) value.state = ICancellableStreamingVenue.State.SETTLED;
        uint256 payout = zeroClaimPayout ? 0 : claimPayoutOverride == 0 ? amount * 2 : claimPayoutOverride;
        if (payout != 0) underlying.transfer(receiver, payout);
        if (claimBurnsReceiverAsset) CADAsset(address(underlying)).burnForTest(receiver, 1);
        if (postClaimStatusFault != 0) statusFault = postClaimStatusFault;
        _capture(3);
    }

    function cancel(uint256 requestId) external {
        if (cancelFault == 1) revert("cancel fault");
        if (cancelFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        RequestState storage value = requests[msg.sender][requestId];
        require(value.state == ICancellableStreamingVenue.State.ACTIVE, "inactive");
        uint256 remaining = value.remaining;
        uint256 returned = remaining;
        if (cancelMutation == 1) returned = remaining - 1;
        if (cancelMutation == 2) returned = remaining + 1;
        if (cancelMutation == 3) returned = 0;
        if (cancelMutation == 8) _burn(msg.sender, balanceOf(msg.sender));
        if (returned != 0) _mint(msg.sender, returned);
        value.remaining = cancelMutation == 6 ? 1 : 0;
        if (cancelMutation == 4) value.state = ICancellableStreamingVenue.State.ACTIVE;
        else if (cancelMutation == 5) value.state = ICancellableStreamingVenue.State.SETTLED;
        else value.state = ICancellableStreamingVenue.State.CANCELLED;
        if (cancelMutation == 7) underlying.transfer(msg.sender, 1);
        if (cancelMutation == 9) {
            address owner = ICancellableStreaming4626(msg.sender).controller();
            CADAsset(address(underlying)).burnForTest(owner, 1);
        }
        if (postCancelStatusFault != 0) statusFault = postCancelStatusFault;
        _capture(4);
    }

    function status(address account, uint256 requestId)
        external
        view
        returns (uint256 remainingReceiptUnits, ICancellableStreamingVenue.State state)
    {
        if (statusFault == 1) revert("status fault");
        if (statusFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        RequestState storage value = requests[account][requestId];
        remainingReceiptUnits = value.remaining;
        state = value.state;
        if (statusFault == 3) {
            assembly ("memory-safe") {
                mstore(0, remainingReceiptUnits)
                return(0, 32)
            }
        }
        if (statusFault == 4) {
            assembly ("memory-safe") {
                mstore(0, remainingReceiptUnits)
                mstore(32, 4)
                return(0, 64)
            }
        }
    }

    function configureClaim(uint256 step, uint256 payoutOverride) external {
        claimStep = step;
        claimPayoutOverride = payoutOverride;
    }

    function setZeroClaimPayout(bool value) external {
        zeroClaimPayout = value;
    }

    function setNoClaimProgress(bool value) external {
        noClaimProgress = value;
    }

    function setClaimMutatesShares(bool value) external {
        claimMutatesShares = value;
    }

    function setClaimBurnsReceiverAsset(bool value) external {
        claimBurnsReceiverAsset = value;
    }

    function setClaimStateMutation(uint8 value) external {
        claimStateMutation = value;
    }

    function setCancelMutation(uint8 value) external {
        cancelMutation = value;
    }

    function configureFaults(uint8 request_, uint8 claim_, uint8 cancel_, uint8 status_) external {
        requestFault = request_;
        claimFault = claim_;
        cancelFault = cancel_;
        statusFault = status_;
    }

    function configurePostStatusFaults(uint8 claim_, uint8 cancel_) external {
        postClaimStatusFault = claim_;
        postCancelStatusFault = cancel_;
    }

    function distort(address account, uint256 id, uint256 remaining, ICancellableStreamingVenue.State state) external {
        requests[account][id] = RequestState({remaining: remaining, state: state});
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

    function snapshotAt(uint256 index) external view returns (Snapshot memory) {
        return _snapshots[index];
    }

    function donateShares(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function confiscateShares(address from, uint256 amount) external {
        _burn(from, amount);
    }

    function _capture(uint8 stage) private {
        if (!callbacksEnabled) return;
        ICancellableStreaming4626 child = ICancellableStreaming4626(terminal);
        _snapshots.push(
            Snapshot({
                stage: stage,
                authenticated: child.authenticatedInnerShares(),
                supply: child.totalSupply(),
                physicalShares: balanceOf(terminal),
                activeTicket: child.activeTicketId(),
                activeRemaining: child.activeRemainingReceiptUnits(),
                requestEpoch: child.requestEpoch(),
                progressIndex: child.progressIndex()
            })
        );
    }
}

contract CADRawDeployer {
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
            new CancellableStreaming4626(
                familyId, familyVersion, controller, venue, asset, capabilities, finalityProfileHash
            )
        );
    }
}

contract CADAlternateRuntimeVenue {
    function maxDeposit(address) external pure returns (uint256) {
        return 1;
    }

    function balanceOf(address) external pure returns (uint256) {
        return type(uint256).max;
    }
}

/// @notice Post-edit proof that the supply-derived authenticated getter equals independently measured active rights.
contract CancellableAuthenticatedSharesDerivationEquivalenceTest is Test {
    using Math for uint256;

    bytes32 private constant FAMILY_ID = keccak256("CANCELLABLE_STREAMING_V1");
    uint64 private constant FAMILY_VERSION = 1;
    address private constant KEEPER = address(0xBEEF);
    address private constant ALICE = address(0xA11CE);
    bytes32 private constant EXTERNAL_KEY_DOMAIN = keccak256("membrane.cancellable-streaming.external-key.v1");
    bytes32 private constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    bytes32 private constant DEPOSIT_TOPIC = keccak256("Deposit(address,address,uint256,uint256)");
    bytes32 private constant TICKET_OPENED_TOPIC = keccak256(
        "TicketOpened(uint256,address,bytes32,uint8,address,address,address,address,uint256,uint256,uint256,uint256,uint64)"
    );
    bytes32 private constant RECEIPT_RECORDED_TOPIC = keccak256("TerminalReceiptRecorded(uint256,uint256,uint256)");
    bytes32 private constant TICKET_SETTLED_TOPIC = keccak256("TicketSettled(uint256,uint256,uint256)");
    bytes32 private constant TICKET_CANCELLED_TOPIC =
        keccak256("TicketCancelled(uint256,uint256,uint256,uint256,uint256,uint256)");
    bytes32 private constant EXIT_REQUESTED_TOPIC =
        keccak256("ExitRequested(uint256,bytes32,uint256,uint256,uint256,uint256)");
    bytes32 private constant EXIT_PROGRESSED_TOPIC =
        keccak256("ExitProgressed(uint256,uint256,address,uint256,uint256,uint256,bool)");
    bytes32 private constant EXIT_CANCELLED_TOPIC = keccak256("ExitCancelled(uint256,uint256,address,uint256)");
    uint8 private constant OP_SSTORE = 0x55;
    uint8 private constant OP_LOG3 = 0xA3;
    uint8 private constant OP_LOG4 = 0xA4;
    uint256 private constant TOTAL_SUPPLY_SLOT = 2;
    uint256 private constant REQUEST_EPOCH_SLOT = 5;
    uint256 private constant ACTIVE_TICKET_SLOT = 6;
    uint256 private constant ACTIVE_KEY_SLOT = 7;
    uint256 private constant ACTIVE_REQUEST_SLOT = 8;
    uint256 private constant ACTIVE_REMAINING_SLOT = 9;

    struct LocalState {
        uint256 authenticated;
        uint256 supply;
        uint256 controllerShares;
        uint256 physicalShares;
        uint256 ticketCount;
        uint256 requestEpoch;
        uint256 activeTicket;
        bytes32 activeKey;
        uint256 activeRequest;
        uint256 activeRemaining;
        uint256 progressIndex;
        uint256 controllerAssets;
        uint256 childAssets;
        uint256 venueAssets;
        uint256 nextRequestId;
    }

    CADAsset private asset;
    CADTwoAssetsPerShareVenue private venue;
    CancellableStreaming4626Factory private factory;
    CancellableStreaming4626 private terminal;
    IAsyncExitLedger private ledger;

    uint256 private ghostActive;
    uint256 private ghostPendingShares;
    uint256 private ghostPendingBasis;
    uint256 private ghostTicketId;
    uint256 private ghostNativeRequestId;
    bytes32 private ghostExternalKey;
    uint256 private ghostRemaining;
    uint256 private ghostReceipts;
    uint256 private ghostProgressIndex;

    function setUp() public {
        asset = new CADAsset();
        venue = new CADTwoAssetsPerShareVenue(asset);
        factory = _newFactory();
        terminal = CancellableStreaming4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        venue.configureTerminal(address(terminal));
        asset.mint(address(this), 2000e18);
        asset.approve(address(terminal), type(uint256).max);
        _assertGhosts();
    }

    function test_RawGetterAbiNonOneToOneAndRepeatedProgressCancelCycles() public {
        bytes4 selector = bytes4(keccak256("authenticatedInnerShares()"));
        assertEq(selector, ICancellableStreaming4626.authenticatedInnerShares.selector);
        _assertRawAuthenticated(selector, 0);

        _deposit(20e18);
        assertEq(ghostActive, 10e18);
        _assertRawAuthenticated(selector, 10e18);
        _request(10e18, 19e18);
        _assertRawAuthenticated(selector, 0);
        venue.configureClaim(4e18, 8e18);
        _progressAs(KEEPER);
        _cancel();
        _assertRawAuthenticated(selector, 6e18);

        _request(6e18, 12e18);
        _cancel();
        _assertRawAuthenticated(selector, 6e18);
        _request(6e18, 12e18);
        venue.configureClaim(0, 12e18);
        _progressAs(KEEPER);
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
        _request(10e18, 19e18);
        _cancel();
        assertEq(ghostActive, 22e18);

        asset.mint(ALICE, 4e18);
        vm.startPrank(ALICE);
        asset.approve(address(terminal), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(CancellableStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.deposit(4e18, ALICE);
        vm.expectRevert(abi.encodeWithSelector(CancellableStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.requestExit(1, 1);
        vm.expectRevert(abi.encodeWithSelector(CancellableStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.cancelExit();
        vm.stopPrank();
        vm.expectRevert(CancellableStreaming4626.SharesNotTransferable.selector);
        terminal.transfer(ALICE, 1);
        vm.expectRevert(CancellableStreaming4626.SharesNotTransferable.selector);
        terminal.approve(ALICE, 1);
    }

    function test_DerivedGetterTracksSupplyAndDeficientBackingClosesViewsDepositAndRequest() public {
        _deposit(20e18);
        bytes4 selector = ICancellableStreaming4626.authenticatedInnerShares.selector;
        bytes32 slot = bytes32(uint256(TOTAL_SUPPLY_SLOT));
        bytes32 original = vm.load(address(terminal), slot);
        vm.store(address(terminal), slot, bytes32(ghostActive + 1));
        _assertRawAuthenticated(selector, ghostActive + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                CancellableStreaming4626.InsufficientAuthenticatedBacking.selector, ghostActive, ghostActive + 1
            )
        );
        terminal.totalAssets();
        assertEq(terminal.maxDeposit(address(this)), 0);
        vm.expectRevert(CancellableStreaming4626.IssuanceClosed.selector);
        terminal.deposit(2e18, address(this));
        vm.expectRevert(
            abi.encodeWithSelector(
                CancellableStreaming4626.InsufficientAuthenticatedBacking.selector, ghostActive, ghostActive + 1
            )
        );
        terminal.requestExit(1e18, 1e18);
        vm.store(address(terminal), slot, original);
        _assertGhosts();
    }

    function test_CallbackSnapshotsAndExactDepositRequestProgressCancelOrder() public {
        venue.setCallbacksEnabled(true);
        vm.recordLogs();
        _deposit(20e18);
        _assertDepositOrder(vm.getRecordedLogs());
        CADTwoAssetsPerShareVenue.Snapshot memory snap = venue.snapshotAt(0);
        assertEq(snap.stage, 1);
        assertEq(snap.authenticated, 0);
        assertEq(snap.supply, 0);
        assertEq(snap.physicalShares, 10e18);

        venue.resetSnapshots();
        vm.recordLogs();
        _request(10e18, 19e18);
        _assertRequestOrder(vm.getRecordedLogs());
        snap = venue.snapshotAt(0);
        assertEq(snap.stage, 2);
        assertEq(snap.authenticated, 10e18);
        assertEq(snap.supply, 10e18);
        assertEq(snap.physicalShares, 0);
        assertEq(snap.activeTicket, 0);

        venue.resetSnapshots();
        venue.configureClaim(4e18, 8e18);
        vm.recordLogs();
        _progressAs(KEEPER);
        _assertProgressOrder(vm.getRecordedLogs(), false);
        snap = venue.snapshotAt(0);
        assertEq(snap.stage, 3);
        assertEq(snap.authenticated, 0);
        assertEq(snap.supply, 0);
        assertEq(snap.activeTicket, ghostTicketId);

        venue.resetSnapshots();
        uint256 cancelTicket = ghostTicketId;
        uint256 cancelRemaining = ghostRemaining;
        uint256 cancelEpoch = terminal.requestEpoch();
        uint256 cancelProgressIndex = terminal.progressIndex();
        vm.recordLogs();
        _cancel();
        _assertCancelOrder(vm.getRecordedLogs());
        snap = venue.snapshotAt(0);
        assertEq(snap.stage, 4);
        assertEq(snap.authenticated, 0);
        assertEq(snap.supply, 0);
        assertEq(snap.physicalShares, 6e18);
        assertEq(snap.activeTicket, cancelTicket);
        assertEq(snap.activeRemaining, cancelRemaining);
        assertEq(snap.requestEpoch, cancelEpoch);
        assertEq(snap.progressIndex, cancelProgressIndex);
    }

    function test_TraceRemovedMirrorAbsentAndSupplyPrecedesRightsAnnouncements() public {
        if (!vm.envOr("CANCELLABLE_AUTH_ORDER_TRACE", false)) return;
        vm.startDebugTraceRecording();
        _deposit(20e18);
        _assertPostDepositTrace(vm.stopAndReturnDebugTraceRecording());
        vm.startDebugTraceRecording();
        _request(10e18, 19e18);
        _assertPostRequestTrace(vm.stopAndReturnDebugTraceRecording());
        vm.startDebugTraceRecording();
        _cancel();
        _assertPostCancelTrace(vm.stopAndReturnDebugTraceRecording());
    }

    function test_PartialProgressThenCancellationRestoresOnlyRemainingRightsAndBasis() public {
        _deposit(40e18);
        (uint256 ticket,,) = _request(10e18, 19e18);
        venue.configureClaim(4e18, 8e18);
        uint256 controllerBefore = asset.balanceOf(address(this));
        (uint256 receipt, bool terminal_) = _progressAs(KEEPER);
        assertFalse(terminal_);
        assertEq(receipt, 8e18);
        assertEq(asset.balanceOf(address(this)), controllerBefore + 8e18);
        assertEq(ghostRemaining, 6e18);

        uint256 returned = _cancel();
        assertEq(returned, 6e18);
        assertEq(ghostActive, 16e18);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticket);
        uint256 restored = Math.mulDiv(19e18, 6e18, 10e18);
        uint256 fulfilled = 19e18 - restored;
        assertEq(facts.returnedReceiptUnits, 6e18);
        assertEq(facts.restoredPrincipalBasis, restored);
        assertEq(facts.realizedYield, 8e18 - fulfilled);
        assertEq(facts.realizedLoss, 0);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.CANCELLED));
    }

    function test_RequestFaultsRollbackAllActivePendingAndPhysicalFacts() public {
        _deposit(40e18);
        for (uint8 fault = 1; fault <= 8; ++fault) {
            venue.configureFaults(fault, 0, 0, 0);
            LocalState memory before = _snapshot();
            bytes4 selector;
            if (fault == 2) selector = CancellableStreaming4626.MalformedReturn.selector;
            else if (fault == 4) selector = CancellableStreaming4626.InvalidInnerShareDelta.selector;
            else if (fault == 5 || fault == 6) selector = CancellableStreaming4626.InvalidTerminalAssetDelta.selector;
            else if (fault == 7 || fault == 8) selector = CancellableStreaming4626.NativeRequestNotOpened.selector;
            else selector = CancellableStreaming4626.ExternalCallFailed.selector;
            vm.expectPartialRevert(selector);
            if (fault == 3) terminal.requestExit{gas: 500_000}(10e18, 19e18);
            else terminal.requestExit(10e18, 19e18);
            _assertSnapshot(before);
        }
    }

    function test_ProgressFinalityStatusReceiptAndShareFailuresRollBack() public {
        _deposit(60e18);
        _request(20e18, 30e18);
        uint256 id = ghostNativeRequestId;
        venue.distort(address(terminal), id, 19e18, ICancellableStreamingVenue.State.ACTIVE);
        _expectProgressRollback(CancellableStreaming4626.NativeRequestChanged.selector);
        venue.distort(address(terminal), id, 20e18, ICancellableStreamingVenue.State.ACTIVE);

        venue.setNoClaimProgress(true);
        _expectProgressRollback(CancellableStreaming4626.NoObjectiveProgress.selector);
        venue.setNoClaimProgress(false);
        venue.setClaimStateMutation(1);
        _expectProgressRollback(CancellableStreaming4626.InvalidNativeProgressState.selector);
        venue.setClaimStateMutation(0);
        venue.setClaimMutatesShares(true);
        _expectProgressRollback(CancellableStreaming4626.InvalidInnerShareDelta.selector);
        venue.setClaimMutatesShares(false);
        asset.mint(address(terminal), 1);
        venue.setZeroClaimPayout(true);
        venue.setClaimBurnsReceiverAsset(true);
        _expectProgressRollback(CancellableStreaming4626.InvalidTerminalAssetDirection.selector);
        venue.setClaimBurnsReceiverAsset(false);
        venue.setZeroClaimPayout(false);

        for (uint8 fault = 1; fault <= 4; ++fault) {
            venue.configurePostStatusFaults(fault, 0);
            bytes4 selector = fault == 3
                ? CancellableStreaming4626.MalformedReturn.selector
                : fault == 4
                    ? CancellableStreaming4626.MalformedState.selector
                    : CancellableStreaming4626.ExternalCallFailed.selector;
            _expectProgressRollback(selector);
        }
        venue.configurePostStatusFaults(0, 0);
        venue.configureFaults(0, 1, 0, 0);
        _expectProgressRollback(CancellableStreaming4626.ExternalCallFailed.selector);
        venue.configureFaults(0, 0, 0, 0);
    }

    function test_CancelAuthorityReturnFinalityAndTerminalMovementFailuresRollBack() public {
        _deposit(80e18);
        _request(10e18, 30e18);
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(CancellableStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.cancelExit();

        for (uint8 mutation = 1; mutation <= 9; ++mutation) {
            venue.setCancelMutation(mutation);
            bytes4 selector;
            if (mutation == 4 || mutation == 5 || mutation == 6) {
                selector = CancellableStreaming4626.InvalidNativeCancellationState.selector;
            } else if (mutation == 7 || mutation == 9) {
                selector = CancellableStreaming4626.InvalidTerminalAssetDelta.selector;
            } else {
                selector = CancellableStreaming4626.InvalidInnerShareDelta.selector;
            }
            _expectCancelRollback(selector);
        }
        venue.setCancelMutation(0);
        for (uint8 fault = 1; fault <= 4; ++fault) {
            venue.configurePostStatusFaults(0, fault);
            bytes4 selector = fault == 3
                ? CancellableStreaming4626.MalformedReturn.selector
                : fault == 4
                    ? CancellableStreaming4626.MalformedState.selector
                    : CancellableStreaming4626.ExternalCallFailed.selector;
            _expectCancelRollback(selector);
        }
        venue.configurePostStatusFaults(0, 0);
        venue.configureFaults(0, 0, 1, 0);
        _expectCancelRollback(CancellableStreaming4626.ExternalCallFailed.selector);
        venue.configureFaults(0, 0, 0, 0);
        _cancel();
    }

    function test_PhysicalActiveLossCannotEraseOrBlockPendingProgressOrCancel() public {
        _deposit(80e18);
        (uint256 ticket,,) = _request(30e18, 40e18);
        venue.confiscateShares(address(terminal), 5e18);
        venue.configureClaim(10e18, 20e18);
        _progressAs(KEEPER);
        uint256 returned = _cancel();
        assertEq(returned, 20e18);
        assertEq(uint8(ledger.ticket(ticket).state), uint8(IAsyncExitLedger.State.CANCELLED));
        assertEq(ghostActive, 30e18);
        assertEq(venue.balanceOf(address(terminal)), 25e18);
        vm.expectPartialRevert(CancellableStreaming4626.InsufficientAuthenticatedBacking.selector);
        terminal.totalAssets();
        assertEq(terminal.maxDeposit(address(this)), 0);
        vm.expectPartialRevert(CancellableStreaming4626.InsufficientAuthenticatedBacking.selector);
        terminal.requestExit(1e18, 1e18);
        _assertGhosts();
    }

    function test_DepositBackingGuardCatchesPostMaxDepositCallbackLoss() public {
        _deposit(40e18);
        LocalState memory before = _snapshot();
        asset.setVenueShareBurnHook(address(venue), address(terminal), 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(CancellableStreaming4626.InsufficientAuthenticatedBacking.selector, 19e18, 20e18)
        );
        terminal.deposit(4e18, address(this));
        _assertSnapshot(before);
    }

    function test_ExactProgressDeliveryTaxSurchargeReentryAndActiveShareMutationRollback() public {
        _deposit(60e18);
        _request(20e18, 30e18);
        venue.configureClaim(5e18, 10e18);
        asset.setTaxRoute(address(terminal), address(this), true);
        _expectProgressRollback(CancellableStreaming4626.InvalidTerminalAssetDelta.selector);
        asset.setTaxRoute(address(terminal), address(this), false);
        asset.mint(address(terminal), 1);
        asset.setSurchargeRoute(address(terminal), address(this), true);
        _expectProgressRollback(CancellableStreaming4626.InvalidTerminalAssetDelta.selector);
        asset.setSurchargeRoute(address(terminal), address(this), false);

        asset.configureReentry(address(terminal), address(this), address(terminal));
        _progressAs(KEEPER);
        assertTrue(asset.reentryBlocked());
        assertEq(asset.reentrySelector(), bytes4(keccak256("ReentrancyGuardReentrantCall()")));

        venue.configureClaim(5e18, 10e18);
        asset.setVenueShareBurnRoute(address(venue), address(terminal), address(venue), address(terminal), 1e18);
        _expectProgressRollback(CancellableStreaming4626.InvalidInnerShareDelta.selector);
        asset.clearVenueShareBurnHook();
    }

    function test_RuntimeMutationClosesViewsDepositRequestProgressAndCancel() public {
        _deposit(20e18);
        bytes memory originalRuntime = address(venue).code;
        vm.etch(address(venue), address(new CADAlternateRuntimeVenue()).code);
        vm.expectRevert(CancellableStreaming4626.AuthenticatedValueUnavailable.selector);
        terminal.totalAssets();
        assertEq(terminal.maxDeposit(address(this)), 0);
        vm.expectPartialRevert(CancellableStreaming4626.VenueRuntimeChanged.selector);
        terminal.deposit(2e18, address(this));
        vm.expectPartialRevert(CancellableStreaming4626.VenueRuntimeChanged.selector);
        terminal.requestExit(1e18, 1e18);

        vm.etch(address(venue), originalRuntime);
        _request(10e18, 20e18);
        vm.etch(address(venue), address(new CADAlternateRuntimeVenue()).code);
        vm.expectPartialRevert(CancellableStreaming4626.VenueRuntimeChanged.selector);
        terminal.progressExit();
        vm.expectPartialRevert(CancellableStreaming4626.VenueRuntimeChanged.selector);
        terminal.cancelExit();
    }

    function test_KeeperReplayExternalKeyFactoryAndDirectCreate2Facts() public {
        _deposit(40e18);
        (uint256 ticket, bytes32 key, uint256 id) = _request(20e18, 20e18);
        assertEq(key, ghostExternalKey);
        assertTrue(terminal.nativeRequestUsed(id));
        vm.expectRevert(abi.encodeWithSelector(CancellableStreaming4626.ActiveRequest.selector, ticket));
        terminal.requestExit(1, 1);
        _cancel();
        _deposit(20e18);
        venue.setNextRequestId(id);
        vm.expectRevert(abi.encodeWithSelector(CancellableStreaming4626.NativeRequestAlreadyUsed.selector, id));
        terminal.requestExit(10e18, 20e18);

        bytes32 config = factory.configurationHash(address(this), address(venue), address(asset));
        assertEq(factory.predictTerminal(address(this), address(venue), address(asset)), address(terminal));
        assertEq(factory.terminalFor(config), address(terminal));
        assertTrue(factory.isFactoryTerminal(address(terminal)));
        address headStore = factory.initCodeStore();
        address tailStore = factory.initCodeStoreTail();
        assertEq(uint8(_runtimeFirstByte(headStore)), 0);
        assertEq(uint8(_runtimeFirstByte(tailStore)), 0);
        assertEq(headStore.code.length, factory.initCodeStorePayloadLength() + 1);
        assertEq(tailStore.code.length, factory.initCodeStoreTailPayloadLength() + 1);
        assertEq(headStore.codehash, factory.initCodeStoreCodehash());
        assertEq(tailStore.codehash, factory.initCodeStoreTailCodehash());
        assertEq(
            factory.initCodeStorePayloadLength() + factory.initCodeStoreTailPayloadLength(),
            factory.childCreationCodeLength()
        );
        assertEq(factory.childCreationCodeLength(), type(CancellableStreaming4626).creationCode.length);
        assertEq(factory.childCreationCodeHash(), keccak256(type(CancellableStreaming4626).creationCode));

        CADTwoAssetsPerShareVenue foreignVenue = new CADTwoAssetsPerShareVenue(asset);
        CADRawDeployer raw = new CADRawDeployer();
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
        (uint256 zeroTicket,,) = _request(10e18, 12e18);
        venue.setZeroClaimPayout(true);
        _progressAs(KEEPER);
        assertEq(ledger.ticket(zeroTicket).realizedLoss, 12e18);
        venue.setZeroClaimPayout(false);

        _deposit(20e18);
        (uint256 shortTicket,,) = _request(10e18, 12e18);
        venue.configureClaim(0, 7e18);
        _progressAs(KEEPER);
        assertEq(ledger.ticket(shortTicket).realizedLoss, 5e18);

        _deposit(20e18);
        (uint256 gainTicket,,) = _request(10e18, 7e18);
        venue.configureClaim(0, 10e18);
        _progressAs(KEEPER);
        assertEq(ledger.ticket(gainTicket).realizedYield, 3e18);
    }

    function test_ProgressIndexAndTerminalOrCancellationClearExactActiveFacts() public {
        _deposit(40e18);
        _request(20e18, 20e18);
        venue.configureClaim(5e18, 10e18);
        _progressAs(KEEPER);
        assertEq(terminal.progressIndex(), 1);
        venue.configureClaim(0, 30e18);
        vm.recordLogs();
        _progressAs(KEEPER);
        _assertProgressOrder(vm.getRecordedLogs(), true);
        assertEq(terminal.progressIndex(), 2);
        _assertActiveCleared();

        _deposit(20e18);
        _request(10e18, 20e18);
        _cancel();
        _assertActiveCleared();
    }

    function _deposit(uint256 assets) private returns (uint256 shares) {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        shares = terminal.deposit(assets, address(this));
        uint256 measured = venue.balanceOf(address(terminal)) - beforePhysical;
        assertEq(shares, measured);
        ghostActive += measured;
        _assertGhosts();
    }

    function _request(uint256 shares, uint256 basis)
        private
        returns (uint256 ticketId, bytes32 externalKey, uint256 requestId)
    {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        uint256 expectedEpoch = terminal.requestEpoch() + 1;
        (ticketId, externalKey, requestId) = terminal.requestExit(shares, basis);
        uint256 measured = beforePhysical - venue.balanceOf(address(terminal));
        (uint256 remaining, ICancellableStreamingVenue.State state) = venue.status(address(terminal), requestId);
        bytes32 expectedKey = keccak256(
            abi.encode(EXTERNAL_KEY_DOMAIN, block.chainid, address(terminal), address(venue), requestId, expectedEpoch)
        );
        assertEq(measured, shares);
        assertEq(uint8(state), uint8(ICancellableStreamingVenue.State.ACTIVE));
        assertEq(remaining, measured);
        assertEq(externalKey, expectedKey);
        assertEq(terminal.requestEpoch(), expectedEpoch);
        ghostActive -= measured;
        ghostPendingShares = measured;
        ghostPendingBasis = basis;
        ghostTicketId = ticketId;
        ghostNativeRequestId = requestId;
        ghostExternalKey = expectedKey;
        ghostRemaining = remaining;
        ghostReceipts = 0;
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.beneficiary, address(this));
        assertEq(facts.externalKey, expectedKey);
        assertEq(facts.retiredReceiptUnits, measured);
        assertEq(facts.reservedPrincipalBasis, basis);
        _assertPendingLive();
    }

    function _progressAs(address caller) private returns (uint256 receipt, bool terminal_) {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        uint256 controllerBefore = asset.balanceOf(address(this));
        vm.prank(caller);
        (uint256 ticketId, uint256 requestId, uint256 reportedReceipt, bool done) = terminal.progressExit();
        uint256 measuredReceipt = asset.balanceOf(address(this)) - controllerBefore;
        assertEq(reportedReceipt, measuredReceipt);
        assertEq(ticketId, ghostTicketId);
        assertEq(requestId, ghostNativeRequestId);
        assertEq(venue.balanceOf(address(terminal)), beforePhysical);
        (uint256 remaining, ICancellableStreamingVenue.State state) = venue.status(address(terminal), requestId);
        terminal_ = done;
        assertEq(done, state == ICancellableStreamingVenue.State.SETTLED && remaining == 0);
        receipt = measuredReceipt;
        ghostRemaining = remaining;
        ghostReceipts += measuredReceipt;
        ghostProgressIndex += 1;
        if (done) {
            IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
            assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
            assertEq(facts.cumulativeTerminalReceipts, ghostReceipts);
            _clearPending();
            _assertGhosts();
        } else {
            _assertPendingLive();
        }
    }

    function _cancel() private returns (uint256 returnedShares) {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        uint256 beforeControllerShares = terminal.balanceOf(address(this));
        uint256 ticketId = ghostTicketId;
        uint256 pendingShares = ghostPendingShares;
        uint256 pendingBasis = ghostPendingBasis;
        uint256 receipts = ghostReceipts;
        (uint256 returnedTicket, uint256 returnedRequest, uint256 reportedShares) = terminal.cancelExit();
        returnedShares = venue.balanceOf(address(terminal)) - beforePhysical;
        uint256 mintedShares = terminal.balanceOf(address(this)) - beforeControllerShares;
        assertEq(returnedTicket, ticketId);
        assertEq(returnedRequest, ghostNativeRequestId);
        assertEq(reportedShares, returnedShares);
        assertEq(mintedShares, returnedShares);
        assertEq(returnedShares, ghostRemaining);
        ghostActive += returnedShares;
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        uint256 restored =
            returnedShares == pendingShares ? pendingBasis : Math.mulDiv(pendingBasis, returnedShares, pendingShares);
        uint256 fulfilled = pendingBasis - restored;
        assertEq(facts.returnedReceiptUnits, returnedShares);
        assertEq(facts.restoredPrincipalBasis, restored);
        assertEq(facts.realizedYield, receipts >= fulfilled ? receipts - fulfilled : 0);
        assertEq(facts.realizedLoss, receipts < fulfilled ? fulfilled - receipts : 0);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.CANCELLED));
        _clearPending();
        _assertGhosts();
    }

    function _clearPending() private {
        ghostPendingShares = 0;
        ghostPendingBasis = 0;
        ghostTicketId = 0;
        ghostNativeRequestId = 0;
        ghostExternalKey = bytes32(0);
        ghostRemaining = 0;
        ghostReceipts = 0;
    }

    function _assertGhosts() private view {
        assertEq(terminal.authenticatedInnerShares(), ghostActive);
        assertEq(terminal.totalSupply(), ghostActive);
        assertEq(terminal.balanceOf(address(this)), ghostActive);
        if (ghostTicketId == 0) _assertActiveCleared();
    }

    function _assertPendingLive() private view {
        _assertGhosts();
        assertEq(terminal.activeTicketId(), ghostTicketId);
        assertEq(terminal.activeExternalKey(), ghostExternalKey);
        assertEq(terminal.activeRequestId(), ghostNativeRequestId);
        assertEq(terminal.activeRemainingReceiptUnits(), ghostRemaining);
        assertEq(terminal.progressIndex(), ghostProgressIndex);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ghostTicketId);
        assertEq(facts.beneficiary, address(this));
        assertEq(facts.externalKey, ghostExternalKey);
        assertEq(facts.retiredReceiptUnits, ghostPendingShares);
        assertEq(facts.reservedPrincipalBasis, ghostPendingBasis);
        assertEq(facts.cumulativeTerminalReceipts, ghostReceipts);
        assertEq(facts.realizedYield, 0);
        assertEq(facts.realizedLoss, 0);
        if (ghostReceipts == 0) assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PENDING));
        else assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PARTIALLY_CLAIMED));
    }

    function _assertActiveCleared() private view {
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.activeExternalKey(), bytes32(0));
        assertEq(terminal.activeRequestId(), 0);
        assertEq(terminal.activeRemainingReceiptUnits(), 0);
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
        value.requestEpoch = terminal.requestEpoch();
        value.activeTicket = terminal.activeTicketId();
        value.activeKey = terminal.activeExternalKey();
        value.activeRequest = terminal.activeRequestId();
        value.activeRemaining = terminal.activeRemainingReceiptUnits();
        value.progressIndex = terminal.progressIndex();
        value.controllerAssets = asset.balanceOf(address(this));
        value.childAssets = asset.balanceOf(address(terminal));
        value.venueAssets = asset.balanceOf(address(venue));
        value.nextRequestId = venue.nextRequestId();
    }

    function _assertSnapshot(LocalState memory expected) private view {
        assertEq(keccak256(abi.encode(_snapshot())), keccak256(abi.encode(expected)));
        _assertGhosts();
        if (ghostTicketId != 0) _assertPendingLive();
    }

    function _expectProgressRollback(bytes4 selector) private {
        LocalState memory before = _snapshot();
        vm.expectPartialRevert(selector);
        terminal.progressExit();
        _assertSnapshot(before);
    }

    function _expectCancelRollback(bytes4 selector) private {
        LocalState memory before = _snapshot();
        vm.expectPartialRevert(selector);
        terminal.cancelExit();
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

    function _assertProgressOrder(Vm.Log[] memory logs, bool terminal_) private view {
        uint256 venueToChild = _findTransfer(logs, address(asset), address(venue), address(terminal));
        uint256 recorded = _findLog(logs, address(ledger), RECEIPT_RECORDED_TOPIC, 0);
        uint256 delivered = _findTransfer(logs, address(asset), address(terminal), address(this));
        uint256 announced = _findLog(logs, address(terminal), EXIT_PROGRESSED_TOPIC, 0);
        assertLt(venueToChild, recorded);
        assertLt(recorded, delivered);
        if (terminal_) {
            uint256 settled = _findLog(logs, address(ledger), TICKET_SETTLED_TOPIC, 0);
            assertLt(recorded, settled);
            assertLt(settled, delivered);
        }
        assertLt(delivered, announced);
    }

    function _assertCancelOrder(Vm.Log[] memory logs) private view {
        uint256 venueMint = _findLog(logs, address(venue), TRANSFER_TOPIC, 0);
        uint256 cancelled = _findLog(logs, address(ledger), TICKET_CANCELLED_TOPIC, 0);
        uint256 outerMint = _findLog(logs, address(terminal), TRANSFER_TOPIC, 0);
        uint256 announced = _findLog(logs, address(terminal), EXIT_CANCELLED_TOPIC, 0);
        assertLt(venueMint, cancelled);
        assertLt(cancelled, outerMint);
        assertLt(outerMint, announced);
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

    function _assertPostDepositTrace(Vm.DebugStep[] memory trace) private view {
        _assertPostDerivationTrace(trace, OP_LOG3, 0, 0, "deposit");
    }

    function _assertPostRequestTrace(Vm.DebugStep[] memory trace) private view {
        _assertPostDerivationTrace(trace, OP_LOG4, 1, 1, "request");
    }

    function _assertPostCancelTrace(Vm.DebugStep[] memory trace) private view {
        _assertPostDerivationTrace(trace, OP_LOG4, 0, 1, "cancel");
    }

    function _assertPostDerivationTrace(
        Vm.DebugStep[] memory trace,
        uint8 announcementOpcode,
        uint256 expectedEpochWrites,
        uint256 expectedActiveWrites,
        string memory context
    ) private view {
        uint256 supplyWrite = type(uint256).max;
        uint256 transferLog = type(uint256).max;
        uint256 announcement = type(uint256).max;
        uint256 epochWrites;
        uint256 ticketWrites;
        uint256 keyWrites;
        uint256 requestWrites;
        uint256 remainingWrites;
        uint256 ticketWrite = type(uint256).max;
        uint256 keyWrite = type(uint256).max;
        uint256 requestWrite = type(uint256).max;
        uint256 remainingWrite = type(uint256).max;
        for (uint256 i; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal)) continue;
            if (step.opcode == OP_SSTORE && step.stack.length != 0) {
                if (supplyWrite == type(uint256).max && step.stack[0] == TOTAL_SUPPLY_SLOT) supplyWrite = i;
                if (step.stack[0] == REQUEST_EPOCH_SLOT) ++epochWrites;
                if (step.stack[0] == ACTIVE_TICKET_SLOT) {
                    ++ticketWrites;
                    ticketWrite = i;
                }
                if (step.stack[0] == ACTIVE_KEY_SLOT) {
                    ++keyWrites;
                    keyWrite = i;
                }
                if (step.stack[0] == ACTIVE_REQUEST_SLOT) {
                    ++requestWrites;
                    requestWrite = i;
                }
                if (step.stack[0] == ACTIVE_REMAINING_SLOT) {
                    ++remainingWrites;
                    remainingWrite = i;
                }
            }
            if (transferLog == type(uint256).max && step.opcode == OP_LOG3) transferLog = i;
            if (step.opcode == announcementOpcode) {
                if (announcementOpcode != OP_LOG3 || transferLog != type(uint256).max) announcement = i;
            }
        }
        assertNotEq(supplyWrite, type(uint256).max, string.concat(context, " supply write"));
        assertNotEq(transferLog, type(uint256).max, string.concat(context, " Transfer"));
        assertNotEq(announcement, type(uint256).max, string.concat(context, " announcement"));
        assertEq(epochWrites, expectedEpochWrites, string.concat(context, " shifted slot-5 writes"));
        assertEq(ticketWrites, expectedActiveWrites, string.concat(context, " active ticket writes"));
        assertEq(keyWrites, expectedActiveWrites, string.concat(context, " active key writes"));
        assertEq(requestWrites, expectedActiveWrites, string.concat(context, " active request writes"));
        assertEq(remainingWrites, expectedActiveWrites, string.concat(context, " active remaining writes"));
        assertLt(supplyWrite, transferLog, string.concat(context, " supply before Transfer"));
        assertLt(transferLog, announcement, string.concat(context, " Transfer before announcement"));
        if (expectedActiveWrites != 0) {
            assertLt(ticketWrite, announcement, string.concat(context, " active ticket before announcement"));
            assertLt(keyWrite, announcement, string.concat(context, " active key before announcement"));
            assertLt(requestWrite, announcement, string.concat(context, " active request before announcement"));
            assertLt(remainingWrite, announcement, string.concat(context, " active remaining before announcement"));
        }
    }

    function _newFactory() private returns (CancellableStreaming4626Factory built) {
        bytes memory template = type(CancellableStreaming4626).creationCode;
        uint256 split = template.length / 2;
        CancellableStreaming4626InitCodeStore headStore =
            new CancellableStreaming4626InitCodeStore(_slice(template, 0, split));
        CancellableStreaming4626InitCodeStore tailStore =
            new CancellableStreaming4626InitCodeStore(_slice(template, split, template.length));
        built = new CancellableStreaming4626Factory(FAMILY_ID, FAMILY_VERSION, address(headStore), address(tailStore));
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
