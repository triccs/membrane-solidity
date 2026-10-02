// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IAuctionStreamingVenue} from "../contracts/interfaces/IAuctionStreamingVenue.sol";
import {IAuctionStreaming4626} from "../contracts/interfaces/IAuctionStreaming4626.sol";
import {AuctionStreaming4626} from "../contracts/vaults/AuctionStreaming4626.sol";
import {
    AuctionStreaming4626Factory,
    AuctionStreaming4626InitCodeStore
} from "../contracts/vaults/AuctionStreaming4626Factory.sol";

contract AASToken is ERC20 {
    uint8 public transferFault;
    address public reentryFrom;
    address public reentryTo;
    address public reentryTarget;
    bool public reentryBlocked;
    bytes4 public reentrySelector;
    bool private _inCallback;

    constructor() ERC20("Auction Asset", "ASSET") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setTaxed(bool value) external {
        transferFault = value ? 1 : 0;
    }

    function setSurcharge(bool value) external {
        transferFault = value ? 2 : 0;
    }

    function configureReentry(address from, address to, address target) external {
        reentryFrom = from;
        reentryTo = to;
        reentryTarget = target;
        reentryBlocked = false;
        reentrySelector = bytes4(0);
    }

    function _update(address from, address to, uint256 value) internal override {
        uint8 fault = transferFault;
        if (fault == 1 && from != address(0) && to != address(0) && value != 0) {
            super._update(from, to, value - 1);
            super._update(from, address(0), 1);
        } else if (fault == 2 && from != address(0) && to != address(0) && value != 0) {
            super._update(from, to, value);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, value);
        }
        if (!_inCallback && from == reentryFrom && to == reentryTo && reentryTarget != address(0)) {
            _inCallback = true;
            (bool ok, bytes memory reason) = reentryTarget.call(abi.encodeCall(AuctionStreaming4626.checkpointExit, ()));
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

contract AASBoundedResponder {
    fallback() external {
        assembly ("memory-safe") {
            mstore(0, 100000000000000000000)
            return(0, 32)
        }
    }
}

contract AASVenue is ERC4626, IAuctionStreamingVenue {
    struct Root {
        bytes32 currentAttempt;
        uint256 remainingUnits;
        uint256 cumulativePaid;
        uint64 deadline;
        bool terminal;
        uint256 reservedAssets;
    }

    struct Snapshot {
        uint8 stage;
        uint256 authenticated;
        uint256 supply;
        uint256 physicalShares;
        uint256 activeTicket;
        bytes32 activeRoot;
        bytes32 activeAttempt;
        uint256 activeRemaining;
        uint256 activeCumulativePaid;
        uint64 activeDeadline;
        uint256 attemptIndex;
    }

    mapping(address => mapping(bytes32 => Root)) internal roots;
    mapping(address => mapping(bytes32 => mapping(bytes32 => uint8))) internal attempts;
    uint256 public nextAttempt = 1;
    uint256 public totalReservedAssets;
    uint64 public duration = 1 days;
    uint256 public immediatePaid;
    bool public immediateTerminal;
    uint8 public statusFault;
    uint8 public attemptFault;
    uint8 public startFault;
    uint8 public rekickFault;
    bool public mutateSharesOnRekick;
    bool public mutateAssetsOnRekick;
    bool public mutateControllerAssetsOnRekick;
    address public terminal;
    bool public callbacksEnabled;
    uint256 public callbackLossShares;
    uint8 public lastSnapshotStage;
    bytes32 public lastSnapshotHash;

    constructor(IERC20 asset_) ERC20("Auction Venue", "ASVENUE") ERC4626(asset_) {}

    function configureTerminal(address terminal_) external {
        terminal = terminal_;
    }

    function setCallbacksEnabled(bool value) external {
        callbacksEnabled = value;
    }

    function setCallbackLossShares(uint256 shares) external {
        callbackLossShares = shares;
    }

    function checkpointExit() external {
        _burn(terminal, callbackLossShares);
    }

    function resetSnapshots() external {
        lastSnapshotStage = 0;
        lastSnapshotHash = bytes32(0);
    }

    function deposit(uint256 assets, address receiver) public override returns (uint256 shares) {
        shares = super.deposit(assets, receiver);
        _capture(1);
    }

    function totalAssets() public view override returns (uint256) {
        uint256 physical = IERC20(asset()).balanceOf(address(this));
        return physical > totalReservedAssets ? physical - totalReservedAssets : 0;
    }

    function start(bytes32 workRoot, uint256 shares) external returns (bytes32 attemptId) {
        if (startFault == 1) revert("start fault");
        if (startFault == 2) {
            assembly ("memory-safe") {
                mstore8(0, 1)
                return(0, 1)
            }
        }
        if (startFault == 3) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        if (startFault >= 4) return _faultStart(workRoot, shares);
        attemptId = bytes32(nextAttempt++);
        uint256 reserved = previewRedeem(shares);
        _burn(msg.sender, shares);
        Root storage root = roots[msg.sender][workRoot];
        root.reservedAssets = reserved;
        totalReservedAssets += reserved;
        root.cumulativePaid = immediatePaid;
        if (immediateTerminal) {
            root.terminal = true;
            attempts[msg.sender][workRoot][attemptId] = 2;
            totalReservedAssets -= reserved;
            root.reservedAssets = 0;
        } else {
            root.currentAttempt = attemptId;
            root.remainingUnits = shares;
            root.deadline = uint64(block.timestamp) + duration;
            attempts[msg.sender][workRoot][attemptId] = 1;
            uint256 released = immediatePaid > reserved ? reserved : immediatePaid;
            root.reservedAssets -= released;
            totalReservedAssets -= released;
        }
        if (immediatePaid != 0) IERC20(asset()).transfer(msg.sender, immediatePaid);
        _capture(2);
    }

    function rekick(bytes32 workRoot, bytes32 expectedAttemptId) external returns (bytes32 newAttemptId) {
        if (rekickFault == 1) revert("rekick fault");
        if (rekickFault == 2) {
            assembly ("memory-safe") {
                mstore8(0, 1)
                return(0, 1)
            }
        }
        if (rekickFault == 3) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        Root storage root = roots[msg.sender][workRoot];
        if (rekickFault != 8) attempts[msg.sender][workRoot][expectedAttemptId] = 2;
        newAttemptId = rekickFault == 4 ? expectedAttemptId : bytes32(nextAttempt++);
        root.currentAttempt = newAttemptId;
        root.deadline = uint64(block.timestamp) + duration;
        attempts[msg.sender][workRoot][newAttemptId] = rekickFault == 5 ? 2 : 1;
        if (rekickFault == 6) root.remainingUnits += 1;
        if (rekickFault == 7) root.cumulativePaid += 1;
        if (mutateSharesOnRekick) _burn(msg.sender, balanceOf(msg.sender));
        if (mutateAssetsOnRekick) IERC20(asset()).transfer(msg.sender, 1);
        if (mutateControllerAssetsOnRekick) {
            IERC20(asset()).transfer(IAuctionStreaming4626(terminal).controller(), 1);
        }
        _capture(3);
    }

    function status(address account, bytes32 workRoot)
        external
        view
        returns (bytes32 currentAttempt, uint256 remainingUnits, uint256 cumulativePaid, uint64 deadline, bool terminal)
    {
        if (statusFault == 1) revert("status fault");
        if (statusFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        Root memory root = roots[account][workRoot];
        if (statusFault == 3) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
        if (statusFault == 4) {
            assembly ("memory-safe") {
                mstore(0, mload(root))
                mstore(32, mload(add(root, 32)))
                mstore(64, mload(add(root, 64)))
                mstore(96, mload(add(root, 96)))
                mstore(128, 2)
                return(0, 160)
            }
        }
        return (root.currentAttempt, root.remainingUnits, root.cumulativePaid, root.deadline, root.terminal);
    }

    function attemptState(address account, bytes32 workRoot, bytes32 attemptId) external view returns (uint8 state) {
        if (attemptFault == 1) revert("attempt fault");
        if (attemptFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        state = attempts[account][workRoot][attemptId];
        if (attemptFault == 3) {
            assembly ("memory-safe") {
                mstore(0, 3)
                return(0, 32)
            }
        }
    }

    function push(
        address account,
        bytes32 workRoot,
        uint256 physicalAmount,
        uint256 counterAmount,
        uint256 nextRemaining,
        bool terminal
    ) external {
        Root storage root = roots[account][workRoot];
        root.cumulativePaid += counterAmount;
        root.remainingUnits = nextRemaining;
        uint256 released = counterAmount > root.reservedAssets ? root.reservedAssets : counterAmount;
        root.reservedAssets -= released;
        totalReservedAssets -= released;
        if (terminal) {
            attempts[account][workRoot][root.currentAttempt] = 2;
            root.currentAttempt = bytes32(0);
            root.deadline = 0;
            root.terminal = true;
            totalReservedAssets -= root.reservedAssets;
            root.reservedAssets = 0;
        }
        if (physicalAmount != 0) IERC20(asset()).transfer(account, physicalAmount);
    }

    function distort(
        address account,
        bytes32 workRoot,
        bytes32 currentAttempt,
        uint256 remaining,
        uint256 paid,
        uint64 deadline,
        bool terminal
    ) external {
        Root storage root = roots[account][workRoot];
        root.currentAttempt = currentAttempt;
        root.remainingUnits = remaining;
        root.cumulativePaid = paid;
        root.deadline = deadline;
        root.terminal = terminal;
    }

    function setAttemptState(address account, bytes32 root, bytes32 attempt, uint8 state) external {
        attempts[account][root][attempt] = state;
    }

    function rawTransfer(address receiver, uint256 amount) external {
        IERC20(asset()).transfer(receiver, amount);
    }

    function donateShares(address receiver, uint256 amount) external {
        _mint(receiver, amount);
    }

    function confiscateShares(address account, uint256 shares) external {
        _burn(account, shares);
    }

    function setImmediate(uint256 paid, bool terminal) external {
        immediatePaid = paid;
        immediateTerminal = terminal;
    }

    function setStatusFault(uint8 value) external {
        statusFault = value;
    }

    function setAttemptFault(uint8 value) external {
        attemptFault = value;
    }

    function setRekickFault(uint8 value) external {
        rekickFault = value;
    }

    function setStartFault(uint8 value) external {
        startFault = value;
    }

    function _capture(uint8 stage) private {
        if (!callbacksEnabled) return;
        IAuctionStreaming4626 child = IAuctionStreaming4626(terminal);
        lastSnapshotStage = stage;
        lastSnapshotHash = keccak256(
            abi.encode(
                stage,
                child.authenticatedInnerShares(),
                child.totalSupply(),
                balanceOf(terminal),
                child.activeTicketId(),
                child.activeWorkRoot(),
                child.activeAttemptId(),
                child.activeRemainingUnits(),
                child.activeCumulativePaid(),
                child.activeDeadline(),
                child.attemptIndex()
            )
        );
    }

    function setMutateOnRekick(bool shares, bool assets, bool controllerAssets) external {
        mutateSharesOnRekick = shares;
        mutateAssetsOnRekick = assets;
        mutateControllerAssetsOnRekick = controllerAssets;
    }

    function setNextAttempt(uint256 value) external {
        nextAttempt = value;
    }

    function _faultStart(bytes32 workRoot, uint256 shares) private returns (bytes32 attemptId) {
        uint8 fault = startFault;
        attemptId = fault == 6 ? bytes32(0) : bytes32(nextAttempt++);
        uint256 retired = fault == 4 ? shares - 1 : shares;
        _burn(msg.sender, retired);
        Root storage root = roots[msg.sender][workRoot];
        root.currentAttempt = attemptId;
        root.remainingUnits = fault == 8 ? 0 : (fault == 13 ? shares - 1 : shares);
        root.deadline = uint64(block.timestamp) + duration;
        attempts[msg.sender][workRoot][attemptId] = fault == 10 ? 2 : 1;
        if (fault == 5) {
            root.cumulativePaid = 10e18;
            IERC20(asset()).transfer(msg.sender, 10e18);
            IERC20(asset()).transfer(IAuctionStreaming4626(terminal).controller(), 1);
        }
        if (fault == 7 || fault == 9) {
            root.terminal = true;
            root.currentAttempt = fault == 7 ? attemptId : bytes32(0);
            root.remainingUnits = fault == 7 ? 1 : 0;
            attempts[msg.sender][workRoot][attemptId] = fault == 9 ? 1 : 2;
        }
        if (fault == 11) root.cumulativePaid = 1;
        if (fault == 12) IERC20(asset()).transfer(msg.sender, 1);
        _capture(2);
    }
}

contract AuctionAuthenticatedSharesDerivationEquivalenceTest is Test {
    bytes32 internal constant FAMILY_ID = keccak256("auction-authenticated-share-derivation");
    uint64 internal constant FAMILY_VERSION = 1;
    address internal constant ALICE = address(0xA11CE);
    uint256 internal constant START_GAS_CEILING = 725_000;
    uint256 internal constant CHECKPOINT_GAS_CEILING = 175_000;
    uint256 internal constant REKICK_GAS_CEILING = 175_000;

    AASToken internal asset;
    AASVenue internal venue;
    AuctionStreaming4626Factory internal factory;
    AuctionStreaming4626 internal terminal;
    IAsyncExitLedger internal ledger;

    uint256 internal ghostActive;
    uint256 internal ghostPendingShares;
    uint256 internal ghostPendingBasis;
    uint256 internal ghostTicket;
    bytes32 internal ghostRoot;
    bytes32 internal ghostAttempt;
    uint256 internal ghostRemaining;
    uint256 internal ghostCumulativePaid;
    uint256 internal ghostReceipts;
    uint64 internal ghostDeadline;
    uint256 internal ghostAttemptIndex;
    uint256 internal ghostStateIndex;
    uint256 internal ghostReceiptIndex;
    bytes32[] internal ghostAttemptHistory;

    bytes32 private constant EXTERNAL_KEY_DOMAIN = keccak256("membrane.auction-streaming.external-key.v1");
    bytes32 private constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    bytes32 private constant DEPOSIT_TOPIC = keccak256("Deposit(address,address,uint256,uint256)");
    bytes32 private constant TICKET_OPENED_TOPIC = keccak256(
        "TicketOpened(uint256,address,bytes32,uint8,address,address,address,address,uint256,uint256,uint256,uint256,uint64)"
    );
    bytes32 private constant TICKET_SETTLED_TOPIC = keccak256("TicketSettled(uint256,uint256,uint256)");
    bytes32 private constant TICKET_REKICKED_TOPIC =
        keccak256("TicketRekicked(uint256,bytes32,bytes32,uint256,uint64)");
    bytes32 private constant EXIT_STARTED_TOPIC =
        keccak256("ExitStarted(uint256,bytes32,bytes32,uint256,uint256,uint256,uint256,uint256,uint64,bool)");
    bytes32 private constant EXIT_CHECKPOINTED_TOPIC =
        keccak256("ExitCheckpointed(uint256,bytes32,address,uint256,uint256,uint256,uint256,bool)");
    bytes32 private constant EXIT_REKICKED_TOPIC =
        keccak256("ExitRekicked(uint256,bytes32,bytes32,bytes32,uint256,uint64)");
    uint256 private constant TOTAL_SUPPLY_SLOT = 2;
    uint256 private constant REMOVED_MIRROR_SLOT = 5;
    uint256 private constant WORK_EPOCH_SLOT = 5;
    uint256 private constant ACTIVE_TICKET_SLOT = 6;
    uint256 private constant ACTIVE_ROOT_SLOT = 7;
    uint256 private constant ACTIVE_ATTEMPT_SLOT = 8;
    uint256 private constant ACTIVE_REMAINING_SLOT = 9;
    uint256 private constant ACTIVE_PAID_SLOT = 10;
    uint256 private constant ACTIVE_DEADLINE_SLOT = 11;
    uint256 private constant ATTEMPT_INDEX_SLOT = 12;
    uint256 private constant RECEIPT_INDEX_SLOT = 13;
    uint256 private constant STATE_INDEX_SLOT = 14;
    uint256 private constant WORK_ROOT_USED_SLOT = 16;
    uint256 private constant ATTEMPT_USED_SLOT = 17;
    uint8 private constant OP_SSTORE = 0x55;
    uint8 private constant OP_LOG3 = 0xa3;
    uint8 private constant OP_LOG4 = 0xa4;

    function setUp() public {
        asset = new AASToken();
        venue = new AASVenue(asset);
        factory = _newFactory();
        terminal = AuctionStreaming4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        venue.configureTerminal(address(terminal));
        asset.mint(address(this), 1000e18);
        asset.approve(address(terminal), type(uint256).max);
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        uint256 minted = terminal.deposit(100e18, address(this));
        uint256 measured = venue.balanceOf(address(terminal)) - beforePhysical;
        assertEq(minted, measured);
        ghostActive = measured;
    }

    function test_IndependentMeasuredGhostTracksDepositStartCheckpointRekickAndTerminal() public {
        asset.mint(address(venue), 100e18);
        uint256 minted = _ghostDeposit(20e18);
        assertEq(minted, 10e18);

        _ghostStart(40e18, 55e18);
        venue.push(address(terminal), ghostRoot, 8e18, 8e18, 32e18, false);
        _ghostCheckpoint();

        uint256 activeBefore = ghostActive;
        _ghostDeposit(10e18);
        assertGt(ghostActive, activeBefore);
        vm.warp(ghostDeadline);
        _ghostRekick();

        venue.push(address(terminal), ghostRoot, 32e18, 32e18, 0, true);
        _ghostCheckpoint();
        assertEq(ghostPendingShares, 0);
        assertEq(terminal.activeTicketId(), 0);

        _ghostStart(10e18, 11e18);
        venue.push(address(terminal), ghostRoot, 10e18, 10e18, 0, true);
        _ghostCheckpoint();
        _ghostDeposit(4e18);
    }

    function test_RawGetterAbiRepeatedCyclesAndIndependentPhysicalDonation() public {
        (bool ok, bytes memory raw) =
            address(terminal).staticcall(abi.encodeWithSignature("authenticatedInnerShares()"));
        assertTrue(ok);
        assertEq(raw.length, 32);
        assertEq(abi.decode(raw, (uint256)), ghostActive);

        venue.donateShares(address(terminal), 7e18);
        assertEq(terminal.authenticatedInnerShares(), ghostActive);
        assertEq(terminal.totalSupply(), ghostActive);
        assertEq(venue.balanceOf(address(terminal)), ghostActive + 7e18);
        assertEq(terminal.totalAssets(), venue.previewRedeem(ghostActive));

        _ghostStart(ghostActive, ghostActive);
        venue.push(address(terminal), ghostRoot, ghostRemaining, ghostRemaining, 0, true);
        _ghostCheckpoint();
        assertEq(terminal.authenticatedInnerShares(), 0);
        assertEq(terminal.totalSupply(), 0);
        assertEq(venue.balanceOf(address(terminal)), 7e18);

        _ghostDeposit(20e18);
        assertEq(terminal.authenticatedInnerShares(), ghostActive);
    }

    function test_CallbacksLogsAndInstructionOrder() public {
        venue.setCallbacksEnabled(true);
        venue.resetSnapshots();
        uint256 preDepositActive = ghostActive;
        vm.recordLogs();
        _ghostDeposit(20e18);
        _assertDepositOrder(vm.getRecordedLogs());
        assertEq(venue.lastSnapshotStage(), 1);
        assertEq(
            venue.lastSnapshotHash(),
            _snapshotHash(1, preDepositActive, preDepositActive, ghostActive, 0, bytes32(0), bytes32(0), 0, 0, 0, 0)
        );

        venue.resetSnapshots();
        uint256 preStartActive = ghostActive;
        vm.recordLogs();
        _ghostStart(20e18, 25e18);
        _assertStartOrder(vm.getRecordedLogs());
        assertEq(venue.lastSnapshotStage(), 2);
        assertEq(
            venue.lastSnapshotHash(),
            _snapshotHash(2, preStartActive, preStartActive, ghostActive, 0, bytes32(0), bytes32(0), 0, 0, 0, 0)
        );

        venue.resetSnapshots();
        bytes32 previousAttempt = ghostAttempt;
        vm.warp(ghostDeadline);
        vm.recordLogs();
        _ghostRekick();
        _assertRekickOrder(vm.getRecordedLogs());
        assertEq(venue.lastSnapshotStage(), 3);
        assertEq(
            venue.lastSnapshotHash(),
            _snapshotHash(
                3,
                ghostActive,
                ghostActive,
                ghostActive,
                ghostTicket,
                ghostRoot,
                previousAttempt,
                ghostRemaining,
                ghostCumulativePaid,
                ghostDeadline - venue.duration(),
                ghostAttemptIndex - 1
            )
        );

        venue.push(address(terminal), ghostRoot, ghostRemaining, ghostRemaining, 0, true);
        vm.recordLogs();
        _ghostCheckpoint();
        _assertTerminalCheckpointOrder(vm.getRecordedLogs());
    }

    function test_TraceDerivedSupplyAndShiftedDurableStateOrder() public {
        if (!vm.envOr("AUCTION_AUTH_ORDER_TRACE", false)) return;
        vm.startDebugTraceRecording();
        _ghostDeposit(20e18);
        _assertDerivedSupplyTrace(vm.stopAndReturnDebugTraceRecording(), OP_LOG3, false, "deposit");

        venue.setImmediate(5e18, false);
        vm.startDebugTraceRecording();
        _ghostStart(20e18, 20e18);
        Vm.DebugStep[] memory startTrace = vm.stopAndReturnDebugTraceRecording();
        _assertDerivedSupplyTrace(startTrace, OP_LOG4, true, "start");
        _assertStartStateBeforeAnnouncement(startTrace, ghostRoot, ghostAttempt);

        venue.push(address(terminal), ghostRoot, 1e18, 1e18, ghostRemaining - 1e18, false);
        vm.startDebugTraceRecording();
        _ghostCheckpoint();
        _assertNoEpochOrSupplyWrite(vm.stopAndReturnDebugTraceRecording(), "checkpoint");

        vm.warp(ghostDeadline);
        vm.startDebugTraceRecording();
        _ghostRekick();
        Vm.DebugStep[] memory rekickTrace = vm.stopAndReturnDebugTraceRecording();
        _assertNoEpochOrSupplyWrite(rekickTrace, "rekick");
        _assertRekickStateBeforeAnnouncement(rekickTrace, ghostRoot, ghostAttempt);

        venue.push(address(terminal), ghostRoot, ghostRemaining, ghostRemaining, 0, true);
        vm.startDebugTraceRecording();
        _ghostCheckpoint();
        Vm.DebugStep[] memory terminalTrace = vm.stopAndReturnDebugTraceRecording();
        _assertNoEpochOrSupplyWrite(terminalTrace, "terminal checkpoint");
        _assertTerminalClearBeforeDeliveryAndAnnouncement(terminalTrace);
    }

    function test_ControllerAuthorizationAndShareNontransferability() public {
        vm.startPrank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(AuctionStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.deposit(1e18, address(this));
        vm.expectRevert(abi.encodeWithSelector(AuctionStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.startExit(1e18, 1e18);
        vm.expectRevert(AuctionStreaming4626.SharesNotTransferable.selector);
        terminal.transfer(address(0xBEEF), 1);
        vm.expectRevert(AuctionStreaming4626.SharesNotTransferable.selector);
        terminal.transferFrom(address(this), address(0xBEEF), 1);
        vm.expectRevert(AuctionStreaming4626.SharesNotTransferable.selector);
        terminal.approve(address(0xBEEF), 1);
        vm.stopPrank();
    }

    function test_EveryPhysicalBackingBoundaryFailsClosedWithoutStoredMirror() public {
        uint256 controllerAssets = asset.balanceOf(address(this));
        uint256 childAssets = asset.balanceOf(address(terminal));
        uint256 physical = venue.balanceOf(address(terminal));

        venue.setCallbackLossShares(1e18);
        asset.configureReentry(address(this), address(terminal), address(venue));
        vm.expectRevert(
            abi.encodeWithSelector(
                AuctionStreaming4626.InsufficientAuthenticatedBacking.selector, physical - 1e18, ghostActive
            )
        );
        terminal.deposit(10e18, address(this));
        asset.configureReentry(address(0), address(0), address(0));
        venue.setCallbackLossShares(0);
        assertEq(asset.balanceOf(address(this)), controllerAssets);
        assertEq(asset.balanceOf(address(terminal)), childAssets);
        assertEq(venue.balanceOf(address(terminal)), physical);
        _assertGhosts();

        venue.confiscateShares(address(terminal), 1e18);
        assertEq(terminal.maxDeposit(address(this)), 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                AuctionStreaming4626.InsufficientAuthenticatedBacking.selector, physical - 1e18, ghostActive
            )
        );
        terminal.totalAssets();
        vm.expectRevert(AuctionStreaming4626.IssuanceClosed.selector);
        terminal.deposit(1e18, address(this));
        vm.expectRevert(
            abi.encodeWithSelector(
                AuctionStreaming4626.InsufficientAuthenticatedBacking.selector, physical - 1e18, ghostActive
            )
        );
        terminal.startExit(1e18, 1e18);
        venue.donateShares(address(terminal), 1e18);
        _assertGhosts();
    }

    function test_ProvenancePredictionAndExactStores() public {
        AASVenue second = new AASVenue(asset);
        address predicted = factory.predictTerminal(address(this), address(second), address(asset));
        address child = factory.createTerminal(address(this), address(second), address(asset));
        assertEq(child, predicted);
        assertTrue(factory.isFactoryTerminal(child));
        AuctionStreaming4626 lookalike = new AuctionStreaming4626(
            FAMILY_ID,
            FAMILY_VERSION,
            address(this),
            address(second),
            address(asset),
            factory.capabilities(),
            factory.finalityProfileHash()
        );
        assertFalse(factory.isFactoryTerminal(address(lookalike)));
        assertEq(factory.childCreationCodeLength(), type(AuctionStreaming4626).creationCode.length);
        assertEq(factory.childCreationCodeHash(), keccak256(type(AuctionStreaming4626).creationCode));

        bytes memory head = factory.initCodeStore().code;
        bytes memory tail = factory.initCodeStoreTail().code;
        assertEq(uint8(head[0]), 0);
        assertEq(uint8(tail[0]), 0);
        bytes memory reconstructed = bytes.concat(_slice(head, 1, head.length), _slice(tail, 1, tail.length));
        assertEq(keccak256(reconstructed), keccak256(type(AuctionStreaming4626).creationCode));

        vm.etch(factory.initCodeStore(), hex"00");
        vm.expectPartialRevert(AuctionStreaming4626Factory.InvalidInitCodeStore.selector);
        factory.predictTerminal(ALICE, address(second), address(asset));
    }

    function test_FactoryRejectsWrongTemplateAndSentinel() public {
        bytes memory template = type(AuctionStreaming4626).creationCode;
        uint256 split = template.length / 2;
        bytes memory headPayload = _slice(template, 0, split);
        bytes memory tailPayload = _slice(template, split, template.length);
        AuctionStreaming4626InitCodeStore head = new AuctionStreaming4626InitCodeStore(headPayload);
        AuctionStreaming4626InitCodeStore tail = new AuctionStreaming4626InitCodeStore(tailPayload);

        tailPayload[0] = bytes1(uint8(tailPayload[0]) ^ 1);
        AuctionStreaming4626InitCodeStore wrongTail = new AuctionStreaming4626InitCodeStore(tailPayload);
        vm.expectPartialRevert(AuctionStreaming4626Factory.InvalidTemplate.selector);
        new AuctionStreaming4626Factory(FAMILY_ID, FAMILY_VERSION, address(head), address(wrongTail));

        vm.etch(address(tail), hex"01");
        vm.expectPartialRevert(AuctionStreaming4626Factory.InvalidInitCodeStore.selector);
        new AuctionStreaming4626Factory(FAMILY_ID, FAMILY_VERSION, address(head), address(tail));
    }

    function test_ExactAbiCapabilitiesAndOwnerlessBinding() public view {
        assertEq(IAuctionStreamingVenue.start.selector, bytes4(keccak256("start(bytes32,uint256)")));
        assertEq(IAuctionStreamingVenue.rekick.selector, bytes4(keccak256("rekick(bytes32,bytes32)")));
        assertEq(IAuctionStreamingVenue.status.selector, bytes4(keccak256("status(address,bytes32)")));
        assertEq(
            IAuctionStreamingVenue.attemptState.selector, bytes4(keccak256("attemptState(address,bytes32,bytes32)"))
        );
        assertEq(terminal.capabilities(), 0x19);
        assertEq(terminal.intermediateAsset(), address(0));
        assertEq(terminal.bridgeAsset(), address(0));
        assertEq(ledger.vault(), address(terminal));
        assertTrue(terminal.conforms(terminal.binding()));
    }

    function test_CallerOwnedNativeStartPreventsThirdPartyPoisoning() public {
        bytes32 predictedRoot = keccak256(
            abi.encode(
                keccak256("membrane.auction-streaming.external-key.v1"),
                block.chainid,
                address(terminal),
                address(venue),
                uint256(1)
            )
        );
        asset.mint(ALICE, 1e18);
        vm.startPrank(ALICE);
        asset.approve(address(venue), 1e18);
        venue.deposit(1e18, ALICE);
        venue.start(predictedRoot, 1e18);
        vm.stopPrank();

        (, bytes32 actualRoot,,,) = terminal.startExit(10e18, 10e18);
        assertEq(actualRoot, predictedRoot);
        assertEq(terminal.activeRemainingUnits(), 10e18);
    }

    function test_ImmediatePartialAndImmediateTerminal() public {
        venue.setImmediate(10e18, false);
        uint256 beforeBalance = asset.balanceOf(address(this));
        (uint256 ticket, bytes32 root, bytes32 attempt, uint256 receipt, bool done) = terminal.startExit(40e18, 40e18);
        assertFalse(done);
        assertEq(receipt, 10e18);
        assertEq(asset.balanceOf(address(this)), beforeBalance + 10e18);
        assertEq(terminal.activeWorkRoot(), root);
        assertTrue(terminal.attemptUsed(root, attempt));
        assertEq(ledger.ticket(ticket).cumulativeTerminalReceipts, 10e18);

        venue.push(address(terminal), root, 30e18, 30e18, 0, true);
        terminal.checkpointExit();

        venue.setImmediate(20e18, true);
        vm.recordLogs();
        (uint256 secondTicket,,, uint256 secondReceipt, bool secondDone) = terminal.startExit(20e18, 25e18);
        _assertImmediateTerminalStartOrder(vm.getRecordedLogs());
        assertTrue(secondDone);
        assertEq(secondReceipt, 20e18);
        assertEq(terminal.receiptIndex(), 1);
        assertEq(uint8(ledger.ticket(secondTicket).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(ledger.ticket(secondTicket).realizedLoss, 5e18);
    }

    function test_StartRejectsMalformedNativeOpeningsAndRollsBack() public {
        bytes4[8] memory selectors = [
            AuctionStreaming4626.InvalidInnerShareDelta.selector,
            AuctionStreaming4626.InvalidTerminalAssetDelta.selector,
            AuctionStreaming4626.InvalidAttemptId.selector,
            AuctionStreaming4626.InvalidNativeTerminalState.selector,
            AuctionStreaming4626.NativeWorkNotOpened.selector,
            AuctionStreaming4626.InvalidAttemptState.selector,
            AuctionStreaming4626.InvalidAttemptState.selector,
            AuctionStreaming4626.InsufficientPhysicalReceipt.selector
        ];
        for (uint8 fault = 4; fault <= 11; ++fault) {
            venue.setStartFault(fault);
            if (fault == 5) {
                vm.expectRevert(abi.encodeWithSelector(AuctionStreaming4626.InvalidTerminalAssetDelta.selector, 0, 1));
            } else {
                vm.expectPartialRevert(selectors[fault - 4]);
            }
            terminal.startExit(20e18, 20e18);
            assertEq(terminal.authenticatedInnerShares(), ghostActive);
            assertEq(terminal.totalSupply(), ghostActive);
            assertEq(venue.balanceOf(address(terminal)), ghostActive);
            assertEq(terminal.activeTicketId(), 0);
        }
    }

    function test_StartSeparatesPhysicalReceiptFromCounterAndPersistsObservedRemaining() public {
        venue.setStartFault(12);
        (uint256 ticket,, bytes32 attempt, uint256 receipt, bool done) = terminal.startExit(20e18, 20e18);
        assertFalse(done);
        assertEq(receipt, 0);
        assertEq(terminal.inertTerminalBalance(), 1);
        assertEq(ledger.ticket(ticket).cumulativeTerminalReceipts, 0);
        assertEq(terminal.activeAttemptId(), attempt);

        // A fresh fixture proves the independently observed remaining value can differ from shares.
        AASVenue second = new AASVenue(asset);
        AuctionStreaming4626 secondTerminal =
            AuctionStreaming4626(factory.createTerminal(address(this), address(second), address(asset)));
        second.configureTerminal(address(secondTerminal));
        asset.approve(address(secondTerminal), type(uint256).max);
        secondTerminal.deposit(30e18, address(this));
        second.setStartFault(13);
        secondTerminal.startExit(20e18, 20e18);
        assertEq(secondTerminal.activeRemainingUnits(), 20e18 - 1);
    }

    function test_StartRejectsNonblankRootAndPreconsumedAttempt() public {
        uint256 epoch = terminal.workEpoch() + 1;
        bytes32 root =
            keccak256(abi.encode(EXTERNAL_KEY_DOMAIN, block.chainid, address(terminal), address(venue), epoch));
        venue.distort(address(terminal), root, bytes32(uint256(9)), 1, 0, uint64(block.timestamp + 1 days), false);
        vm.expectRevert(abi.encodeWithSelector(AuctionStreaming4626.NativeWorkNotBlank.selector, root));
        terminal.startExit(20e18, 20e18);

        venue.distort(address(terminal), root, bytes32(0), 0, 0, 0, false);
        bytes32 attempt = bytes32(venue.nextAttempt());
        bytes32 usedSlot = bytes32(_attemptUsedStorageSlot(root, attempt));
        vm.store(address(terminal), usedSlot, bytes32(uint256(1)));
        vm.expectRevert(abi.encodeWithSelector(AuctionStreaming4626.AttemptAlreadyUsed.selector, root, attempt));
        terminal.startExit(20e18, 20e18);
    }

    function test_MultiPushPartitionsSettleOnlyAtObjectiveTerminal() public {
        uint256 activeNavBefore = terminal.totalAssets();
        (uint256 ticket, bytes32 root,,,) = terminal.startExit(60e18, 60e18);
        assertEq(terminal.totalAssets(), activeNavBefore - 60e18);
        uint256 beforeBalance = asset.balanceOf(address(this));
        venue.push(address(terminal), root, 20e18, 20e18, 40e18, false);
        assertEq(terminal.totalAssets(), activeNavBefore - 60e18);
        terminal.checkpointExit();
        assertEq(terminal.totalAssets(), activeNavBefore - 60e18);
        assertEq(uint8(ledger.ticket(ticket).state), uint8(IAsyncExitLedger.State.PARTIALLY_CLAIMED));
        venue.push(address(terminal), root, 15e18, 15e18, 25e18, false);
        terminal.checkpointExit();
        venue.push(address(terminal), root, 25e18, 25e18, 0, true);
        terminal.checkpointExit();
        assertEq(asset.balanceOf(address(this)), beforeBalance + 60e18);
        assertEq(uint8(ledger.ticket(ticket).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(terminal.receiptIndex(), 3);
        assertEq(terminal.stateIndex(), 4);
    }

    function test_DonationsAndCounterExcessRemainInert() public {
        venue.rawTransfer(address(terminal), 7e18);
        (, bytes32 root,,,) = terminal.startExit(20e18, 20e18);
        venue.push(address(terminal), root, 10e18, 5e18, 15e18, false);
        uint256 controllerBefore = asset.balanceOf(address(this));
        terminal.checkpointExit();
        assertEq(asset.balanceOf(address(this)), controllerBefore + 5e18);
        assertEq(asset.balanceOf(address(terminal)), 12e18);
        assertEq(terminal.inertTerminalBalance(), 12e18);

        venue.push(address(terminal), root, 0, 5e18, 10e18, false);
        vm.expectPartialRevert(AuctionStreaming4626.InsufficientPhysicalReceipt.selector);
        terminal.checkpointExit();
    }

    function test_StateOnlyProgressDoesNotAdvanceReceiptIndex() public {
        (, bytes32 root,,,) = terminal.startExit(20e18, 20e18);
        venue.push(address(terminal), root, 0, 0, 10e18, false);
        terminal.checkpointExit();
        assertEq(terminal.receiptIndex(), 0);
        assertEq(terminal.stateIndex(), 2);
        vm.expectRevert(AuctionStreaming4626.NoObjectiveProgress.selector);
        terminal.checkpointExit();
    }

    function test_StatusAndAttemptContradictionsRevert() public {
        (, bytes32 root, bytes32 attempt,,) = terminal.startExit(20e18, 20e18);
        venue.distort(address(terminal), root, attempt, 0, 0, terminal.activeDeadline(), false);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidNativeTerminalState.selector);
        terminal.checkpointExit();

        venue.distort(address(terminal), root, attempt, 21e18, 0, terminal.activeDeadline(), false);
        vm.expectPartialRevert(AuctionStreaming4626.NativeRemainingIncreased.selector);
        terminal.checkpointExit();
    }

    function test_CheckpointRejectsCounterIdentityTerminalAndAttemptContradictions() public {
        venue.setImmediate(10e18, false);
        (, bytes32 root, bytes32 attempt,,) = terminal.startExit(20e18, 20e18);

        venue.distort(address(terminal), root, attempt, 20e18, 9e18, terminal.activeDeadline(), false);
        vm.expectPartialRevert(AuctionStreaming4626.NativeCumulativeDecreased.selector);
        terminal.checkpointExit();

        venue.distort(
            address(terminal), root, bytes32(uint256(attempt) + 1), 20e18, 10e18, terminal.activeDeadline(), false
        );
        vm.expectRevert(abi.encodeWithSelector(AuctionStreaming4626.NativeWorkChanged.selector, root));
        terminal.checkpointExit();

        venue.distort(address(terminal), root, attempt, 1, 10e18, 0, true);
        venue.setAttemptState(address(terminal), root, attempt, 2);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidNativeTerminalState.selector);
        terminal.checkpointExit();

        venue.distort(address(terminal), root, bytes32(0), 0, 10e18, 0, true);
        venue.setAttemptState(address(terminal), root, attempt, 1);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidAttemptState.selector);
        terminal.checkpointExit();
    }

    function test_RekickBoundaryStableRootAndFreshAttempts() public {
        (uint256 ticket, bytes32 root, bytes32 first,,) = terminal.startExit(30e18, 30e18);
        uint64 deadline = terminal.activeDeadline();
        vm.warp(deadline - 1);
        vm.expectPartialRevert(AuctionStreaming4626.AttemptNotExpired.selector);
        terminal.rekickExit();
        vm.warp(deadline);
        (uint256 sameTicket, bytes32 sameRoot, bytes32 second) = terminal.rekickExit();
        assertEq(sameTicket, ticket);
        assertEq(sameRoot, root);
        assertTrue(second != first);
        assertEq(terminal.attemptIndex(), 2);
        assertEq(venue.attemptState(address(terminal), root, first), 2);
        assertEq(venue.attemptState(address(terminal), root, second), 1);

        vm.warp(terminal.activeDeadline());
        (, bytes32 sameRootAgain, bytes32 third) = terminal.rekickExit();
        assertEq(sameRootAgain, root);
        assertTrue(third != first && third != second);
        assertEq(terminal.attemptIndex(), 3);
    }

    function test_AttemptIdsMayRepeatAcrossRootsButNeverWithinOneRoot() public {
        (, bytes32 firstRoot, bytes32 firstAttempt,,) = terminal.startExit(20e18, 20e18);
        venue.push(address(terminal), firstRoot, 20e18, 20e18, 0, true);
        terminal.checkpointExit();

        venue.setNextAttempt(uint256(firstAttempt));
        (, bytes32 secondRoot, bytes32 repeatedAttempt,,) = terminal.startExit(20e18, 20e18);
        assertTrue(secondRoot != firstRoot);
        assertEq(repeatedAttempt, firstAttempt);
        assertTrue(terminal.attemptUsed(firstRoot, firstAttempt));
        assertTrue(terminal.attemptUsed(secondRoot, repeatedAttempt));

        vm.warp(terminal.activeDeadline());
        (,, bytes32 secondAttempt) = terminal.rekickExit();
        assertTrue(secondAttempt != repeatedAttempt);
        venue.setNextAttempt(uint256(repeatedAttempt));
        vm.warp(terminal.activeDeadline());
        vm.expectRevert(
            abi.encodeWithSelector(AuctionStreaming4626.AttemptAlreadyUsed.selector, secondRoot, repeatedAttempt)
        );
        terminal.rekickExit();
    }

    function test_UncheckpointedFillBlocksRekick() public {
        (, bytes32 root,,,) = terminal.startExit(30e18, 30e18);
        venue.push(address(terminal), root, 5e18, 5e18, 25e18, false);
        vm.warp(terminal.activeDeadline());
        vm.expectRevert(abi.encodeWithSelector(AuctionStreaming4626.NativeWorkChanged.selector, root));
        terminal.rekickExit();
    }

    function test_ControllerCanDepositDuringLiveAuctionWithoutTouchingPendingReceipt() public {
        assertEq(terminal.totalAssets(), 100e18);
        (, bytes32 root,,,) = terminal.startExit(40e18, 40e18);
        assertEq(terminal.totalAssets(), 60e18);
        venue.push(address(terminal), root, 10e18, 10e18, 30e18, false);
        assertEq(terminal.totalAssets(), 60e18);
        uint256 controllerBefore = asset.balanceOf(address(this));
        uint256 minted = terminal.deposit(20e18, address(this));
        assertEq(minted, 20e18);
        uint256 activeShares = 60e18 + minted;
        assertEq(venue.balanceOf(address(terminal)), activeShares);
        assertEq(terminal.authenticatedInnerShares(), activeShares);
        assertEq(asset.balanceOf(address(terminal)), 10e18);
        assertEq(terminal.totalAssets(), 80e18);

        terminal.checkpointExit();
        assertEq(asset.balanceOf(address(this)), controllerBefore - 10e18);
        assertEq(venue.balanceOf(address(terminal)), activeShares);
        assertEq(terminal.authenticatedInnerShares(), activeShares);
        assertEq(terminal.totalAssets(), 80e18);

        vm.warp(terminal.activeDeadline());
        terminal.rekickExit();
        assertEq(venue.balanceOf(address(terminal)), activeShares);
        assertEq(terminal.authenticatedInnerShares(), activeShares);
        assertEq(terminal.totalAssets(), 80e18);
    }

    function test_RekickAssetAndShareMutationRollBack() public {
        (, bytes32 root, bytes32 attempt,,) = terminal.startExit(40e18, 40e18);
        vm.warp(terminal.activeDeadline());
        venue.setMutateOnRekick(false, true, false);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidTerminalAssetDelta.selector);
        terminal.rekickExit();
        assertEq(terminal.activeAttemptId(), attempt);
        assertEq(venue.attemptState(address(terminal), root, attempt), 1);

        venue.setMutateOnRekick(true, false, false);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidInnerShareDelta.selector);
        terminal.rekickExit();
        assertEq(terminal.activeAttemptId(), attempt);
        assertEq(venue.attemptState(address(terminal), root, attempt), 1);

        venue.setMutateOnRekick(false, false, true);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidTerminalAssetDelta.selector);
        terminal.rekickExit();
        assertEq(terminal.activeAttemptId(), attempt);
        assertEq(venue.attemptState(address(terminal), root, attempt), 1);
    }

    function test_RetiredLateTransferIsInert() public {
        (, bytes32 root,,,) = terminal.startExit(30e18, 30e18);
        vm.warp(terminal.activeDeadline());
        terminal.rekickExit();
        venue.rawTransfer(address(terminal), 4e18);
        venue.push(address(terminal), root, 0, 0, 20e18, false);
        terminal.checkpointExit();
        assertEq(terminal.inertTerminalBalance(), 4e18);
        assertEq(asset.balanceOf(address(terminal)), 4e18);
    }

    function test_PreexistingActiveShareLossDoesNotBlockPendingRecovery() public {
        (uint256 ticket, bytes32 root,,,) = terminal.startExit(60e18, 60e18);
        venue.confiscateShares(address(terminal), 10e18);
        venue.push(address(terminal), root, 60e18, 60e18, 0, true);
        terminal.checkpointExit();
        assertEq(uint8(ledger.ticket(ticket).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(venue.balanceOf(address(terminal)), 30e18);
        assertEq(terminal.authenticatedInnerShares(), 40e18);
    }

    function test_TaxedDeliveryRollsBackAndTokenCallbackHitsReentrancyGuard() public {
        (uint256 ticket, bytes32 root,,,) = terminal.startExit(20e18, 20e18);
        venue.push(address(terminal), root, 10e18, 10e18, 10e18, false);
        IAsyncExitLedger.Ticket memory ticketBefore = ledger.ticket(ticket);
        uint256 childBefore = asset.balanceOf(address(terminal));
        uint256 controllerBefore = asset.balanceOf(address(this));
        uint256 stateBefore = terminal.stateIndex();
        uint256 receiptBefore = terminal.receiptIndex();
        asset.setTaxed(true);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidTerminalAssetDelta.selector);
        terminal.checkpointExit();
        IAsyncExitLedger.Ticket memory ticketAfter = ledger.ticket(ticket);
        assertEq(ticketAfter.cumulativeTerminalReceipts, ticketBefore.cumulativeTerminalReceipts);
        assertEq(terminal.activeCumulativePaid(), 0);
        assertEq(terminal.stateIndex(), stateBefore);
        assertEq(terminal.receiptIndex(), receiptBefore);
        assertEq(asset.balanceOf(address(terminal)), childBefore);
        assertEq(asset.balanceOf(address(this)), controllerBefore);
        asset.setTaxed(false);

        asset.configureReentry(address(terminal), address(this), address(terminal));
        terminal.checkpointExit();
        assertTrue(asset.reentryBlocked());
        assertEq(asset.reentrySelector(), bytes4(keccak256("ReentrancyGuardReentrantCall()")));
    }

    function test_DeliveryRejectsChildSurchargeAndPostSendActiveShareMutation() public {
        asset.mint(address(terminal), 1);
        venue.setImmediate(10e18, false);
        asset.setSurcharge(true);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidTerminalAssetDelta.selector);
        terminal.startExit(20e18, 20e18);
        asset.setSurcharge(false);
        assertEq(terminal.authenticatedInnerShares(), ghostActive);
        assertEq(terminal.totalSupply(), ghostActive);

        venue.setCallbackLossShares(1e18);
        asset.configureReentry(address(terminal), address(this), address(venue));
        vm.expectPartialRevert(AuctionStreaming4626.InvalidInnerShareDelta.selector);
        terminal.startExit(20e18, 20e18);
        assertEq(venue.balanceOf(address(terminal)), ghostActive);
        assertEq(terminal.authenticatedInnerShares(), ghostActive);
        assertEq(terminal.totalSupply(), ghostActive);
    }

    function test_CheckpointPostSendShareMutationRollsBackEveryPendingFact() public {
        (uint256 ticket, bytes32 root, bytes32 attempt,,) = terminal.startExit(20e18, 25e18);
        venue.push(address(terminal), root, 10e18, 10e18, 10e18, false);
        uint256 physical = venue.balanceOf(address(terminal));
        IAsyncExitLedger.Ticket memory beforeFacts = ledger.ticket(ticket);
        venue.setCallbackLossShares(1e18);
        asset.configureReentry(address(terminal), address(this), address(venue));
        vm.expectPartialRevert(AuctionStreaming4626.InvalidInnerShareDelta.selector);
        terminal.checkpointExit();
        IAsyncExitLedger.Ticket memory afterFacts = ledger.ticket(ticket);
        assertEq(afterFacts.cumulativeTerminalReceipts, beforeFacts.cumulativeTerminalReceipts);
        assertEq(terminal.activeTicketId(), ticket);
        assertEq(terminal.activeAttemptId(), attempt);
        assertEq(terminal.activeRemainingUnits(), 20e18);
        assertEq(terminal.activeCumulativePaid(), 0);
        assertEq(venue.balanceOf(address(terminal)), physical);
    }

    function test_RekickRejectsEveryInvalidAttemptTransitionAndRollsBack() public {
        (, bytes32 root, bytes32 first,,) = terminal.startExit(20e18, 20e18);
        vm.warp(terminal.activeDeadline());
        venue.setAttemptState(address(terminal), root, first, 2);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidAttemptState.selector);
        terminal.rekickExit();
        assertEq(terminal.activeAttemptId(), first);
        assertEq(terminal.attemptIndex(), 1);
        venue.setAttemptState(address(terminal), root, first, 1);

        venue.setRekickFault(4);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidAttemptId.selector);
        terminal.rekickExit();
        _assertRekickRolledBack(root, first);

        venue.setRekickFault(5);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidAttemptState.selector);
        terminal.rekickExit();
        _assertRekickRolledBack(root, first);

        venue.setRekickFault(6);
        vm.expectRevert(abi.encodeWithSelector(AuctionStreaming4626.NativeWorkChanged.selector, root));
        terminal.rekickExit();
        _assertRekickRolledBack(root, first);

        venue.setRekickFault(7);
        vm.expectRevert(abi.encodeWithSelector(AuctionStreaming4626.NativeWorkChanged.selector, root));
        terminal.rekickExit();
        _assertRekickRolledBack(root, first);

        venue.setRekickFault(8);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidAttemptState.selector);
        terminal.rekickExit();
        _assertRekickRolledBack(root, first);
    }

    function test_StartAndRekickMalformedOrGasGriefRollBack() public {
        venue.setStartFault(2);
        vm.expectPartialRevert(AuctionStreaming4626.MalformedReturn.selector);
        terminal.startExit(20e18, 20e18);
        venue.setStartFault(3);
        vm.expectPartialRevert(AuctionStreaming4626.ExternalCallFailed.selector);
        terminal.startExit(20e18, 20e18);
        venue.setStartFault(0);
        (, bytes32 root, bytes32 first,,) = terminal.startExit(20e18, 20e18);
        vm.warp(terminal.activeDeadline());

        venue.setRekickFault(2);
        vm.expectPartialRevert(AuctionStreaming4626.MalformedReturn.selector);
        terminal.rekickExit();
        venue.setRekickFault(3);
        vm.expectPartialRevert(AuctionStreaming4626.ExternalCallFailed.selector);
        terminal.rekickExit();
        assertEq(terminal.activeAttemptId(), first);
        assertEq(venue.attemptState(address(terminal), root, first), 1);
    }

    function test_MalformedGasGriefAndRuntimeMutationFailClosed() public {
        bytes memory runtime = address(venue).code;
        bytes32 expectedCodehash = address(venue).codehash;
        AASBoundedResponder responder = new AASBoundedResponder();
        vm.etch(address(venue), address(responder).code);
        assertEq(terminal.maxDeposit(address(this)), 0);
        vm.etch(address(venue), runtime);

        vm.etch(address(venue), hex"00");
        bytes32 actualCodehash = address(venue).codehash;
        assertEq(terminal.maxDeposit(address(this)), 0);
        vm.expectRevert(
            abi.encodeWithSelector(AuctionStreaming4626.VenueRuntimeChanged.selector, expectedCodehash, actualCodehash)
        );
        terminal.deposit(1e18, address(this));
        vm.expectRevert(
            abi.encodeWithSelector(AuctionStreaming4626.VenueRuntimeChanged.selector, expectedCodehash, actualCodehash)
        );
        terminal.startExit(1e18, 1e18);
        vm.etch(address(venue), runtime);

        (, bytes32 root,,,) = terminal.startExit(20e18, 20e18);
        venue.push(address(terminal), root, 1e18, 1e18, 19e18, false);
        venue.setStatusFault(3);
        vm.expectPartialRevert(AuctionStreaming4626.MalformedReturn.selector);
        terminal.checkpointExit();
        venue.setStatusFault(2);
        vm.expectPartialRevert(AuctionStreaming4626.ExternalCallFailed.selector);
        terminal.checkpointExit();
        venue.setStatusFault(0);
        venue.setAttemptFault(3);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidAttemptStateValue.selector);
        terminal.checkpointExit();
        venue.setAttemptFault(0);
        vm.etch(address(venue), hex"00");
        vm.expectRevert(
            abi.encodeWithSelector(AuctionStreaming4626.VenueRuntimeChanged.selector, expectedCodehash, actualCodehash)
        );
        terminal.checkpointExit();
        vm.expectRevert(
            abi.encodeWithSelector(AuctionStreaming4626.VenueRuntimeChanged.selector, expectedCodehash, actualCodehash)
        );
        terminal.rekickExit();
    }

    function test_GasAndBytecodeCeilings() public {
        _coolLifecycle();
        uint256 beforeGas = gasleft();
        (, bytes32 root,,,) = terminal.startExit(20e18, 20e18);
        uint256 startGas = beforeGas - gasleft();
        emit log_named_uint("auction start gas", startGas);
        assertLt(startGas, START_GAS_CEILING);
        venue.push(address(terminal), root, 10e18, 10e18, 10e18, false);
        _coolLifecycle();
        beforeGas = gasleft();
        terminal.checkpointExit();
        uint256 checkpointGas = beforeGas - gasleft();
        emit log_named_uint("auction checkpoint gas", checkpointGas);
        assertLt(checkpointGas, CHECKPOINT_GAS_CEILING);
        vm.warp(terminal.activeDeadline());
        _coolLifecycle();
        beforeGas = gasleft();
        terminal.rekickExit();
        uint256 rekickGas = beforeGas - gasleft();
        emit log_named_uint("auction rekick gas", rekickGas);
        assertLt(rekickGas, REKICK_GAS_CEILING);

        assertLt(address(terminal).code.length, 24_576);
        assertLt(address(factory).code.length, 24_576);
        assertLt(type(AuctionStreaming4626).creationCode.length, 49_152);
        assertLt(type(AuctionStreaming4626Factory).creationCode.length, 49_152);
        assertLt(factory.initCodeStore().code.length, 24_576);
        assertLt(factory.initCodeStoreTail().code.length, 24_576);
    }

    function testFuzz_OnePushTerminalConserves(uint96 rawShares, uint96 rawBasis) public {
        uint256 shares = bound(uint256(rawShares), 1, 80e18);
        uint256 basis = bound(uint256(rawBasis), 0, 120e18);
        (uint256 ticket, bytes32 root,,,) = terminal.startExit(shares, basis);
        venue.push(address(terminal), root, shares, shares, 0, true);
        terminal.checkpointExit();
        IAsyncExitLedger.Conservation memory c = ledger.conservation(ticket);
        assertEq(c.terminalReceipts + c.realizedLoss, c.reservedPrincipalBasis + c.realizedYield);
    }

    function _ghostDeposit(uint256 assets) private returns (uint256 shares) {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        shares = terminal.deposit(assets, address(this));
        uint256 measured = venue.balanceOf(address(terminal)) - beforePhysical;
        assertEq(shares, measured);
        ghostActive += measured;
        _assertGhosts();
    }

    function _ghostStart(uint256 shares, uint256 basis)
        private
        returns (uint256 ticketId, bytes32 workRoot, bytes32 attemptId, uint256 receipt, bool terminal_)
    {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        uint256 controllerBefore = asset.balanceOf(address(this));
        uint256 expectedEpoch = terminal.workEpoch() + 1;
        bytes32 expectedRoot =
            keccak256(abi.encode(EXTERNAL_KEY_DOMAIN, block.chainid, address(terminal), address(venue), expectedEpoch));
        (ticketId, workRoot, attemptId, receipt, terminal_) = terminal.startExit(shares, basis);
        uint256 measuredRetired = beforePhysical - venue.balanceOf(address(terminal));
        uint256 measuredReceipt = asset.balanceOf(address(this)) - controllerBefore;
        (
            bytes32 observedAttempt,
            uint256 observedRemaining,
            uint256 observedCumulative,
            uint64 observedDeadline,
            bool observedTerminal
        ) = venue.status(address(terminal), workRoot);

        assertEq(workRoot, expectedRoot);
        assertEq(terminal.workEpoch(), expectedEpoch);
        assertTrue(terminal.workRootUsed(expectedRoot));
        assertEq(measuredRetired, shares);
        assertEq(receipt, measuredReceipt);
        assertEq(terminal_, observedTerminal);
        assertEq(observedCumulative, measuredReceipt);

        ghostActive -= measuredRetired;
        ghostPendingShares = measuredRetired;
        ghostPendingBasis = basis;
        ghostTicket = ticketId;
        ghostRoot = expectedRoot;
        ghostAttempt = attemptId;
        ghostRemaining = observedRemaining;
        ghostCumulativePaid = observedCumulative;
        ghostReceipts = measuredReceipt;
        ghostDeadline = observedDeadline;
        ghostAttemptIndex = 1;
        ghostStateIndex = 1;
        ghostReceiptIndex = measuredReceipt == 0 ? 0 : 1;
        delete ghostAttemptHistory;
        ghostAttemptHistory.push(attemptId);

        assertTrue(terminal.attemptUsed(workRoot, attemptId));
        assertEq(venue.attemptState(address(terminal), workRoot, attemptId), terminal_ ? 2 : 1);
        if (terminal_) {
            assertEq(observedAttempt, bytes32(0));
            assertEq(observedRemaining, 0);
        } else {
            assertEq(observedAttempt, attemptId);
            assertGt(observedDeadline, block.timestamp);
        }

        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        bytes32 expectedKey = _attemptKey(workRoot, attemptId);
        assertEq(facts.beneficiary, address(this));
        assertEq(facts.externalKey, expectedKey);
        assertEq(facts.retiredReceiptUnits, measuredRetired);
        assertEq(facts.reservedPrincipalBasis, basis);
        assertEq(facts.cumulativeTerminalReceipts, measuredReceipt);
        assertEq(facts.staleAt, terminal_ ? 0 : observedDeadline);
        if (terminal_) {
            assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
            _clearGhostPending();
        }
        _assertGhosts();
    }

    function _ghostCheckpoint() private returns (uint256 receipt, bool terminal_) {
        uint256 ticketId = ghostTicket;
        bytes32 root = ghostRoot;
        uint256 controllerBefore = asset.balanceOf(address(this));
        (
            bytes32 observedAttempt,
            uint256 observedRemaining,
            uint256 observedCumulative,
            uint64 observedDeadline,
            bool observedTerminal
        ) = venue.status(address(terminal), root);
        (uint256 returnedTicket, bytes32 returnedRoot, uint256 reportedReceipt, bool done) = terminal.checkpointExit();
        uint256 measuredReceipt = asset.balanceOf(address(this)) - controllerBefore;
        assertEq(returnedTicket, ticketId);
        assertEq(returnedRoot, root);
        assertEq(reportedReceipt, measuredReceipt);
        assertEq(done, observedTerminal);
        assertEq(measuredReceipt, observedCumulative - ghostCumulativePaid);
        assertEq(venue.balanceOf(address(terminal)) >= ghostActive, true);

        receipt = measuredReceipt;
        terminal_ = done;
        ghostRemaining = observedRemaining;
        ghostCumulativePaid = observedCumulative;
        ghostReceipts += measuredReceipt;
        ghostStateIndex += 1;
        if (measuredReceipt != 0) ghostReceiptIndex += 1;

        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.cumulativeTerminalReceipts, ghostReceipts);
        if (done) {
            assertEq(observedAttempt, bytes32(0));
            assertEq(observedRemaining, 0);
            assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
            _clearGhostPending();
        } else {
            assertEq(observedAttempt, ghostAttempt);
            assertEq(observedDeadline, ghostDeadline);
            _assertPendingGhosts();
        }
        _assertGhosts();
    }

    function _ghostRekick() private returns (bytes32 newAttempt) {
        uint256 physicalBefore = venue.balanceOf(address(terminal));
        uint256 childBefore = asset.balanceOf(address(terminal));
        uint256 controllerBefore = asset.balanceOf(address(this));
        bytes32 previousAttempt = ghostAttempt;
        uint64 previousDeadline = ghostDeadline;
        uint256 previousRemaining = ghostRemaining;
        uint256 previousCumulative = ghostCumulativePaid;

        (uint256 ticketId, bytes32 root, bytes32 returnedAttempt) = terminal.rekickExit();
        newAttempt = returnedAttempt;
        (
            bytes32 observedAttempt,
            uint256 observedRemaining,
            uint256 observedCumulative,
            uint64 observedDeadline,
            bool observedTerminal
        ) = venue.status(address(terminal), root);
        assertEq(ticketId, ghostTicket);
        assertEq(root, ghostRoot);
        assertTrue(newAttempt != bytes32(0) && newAttempt != previousAttempt);
        assertFalse(observedTerminal);
        assertEq(observedAttempt, newAttempt);
        assertEq(observedRemaining, previousRemaining);
        assertEq(observedCumulative, previousCumulative);
        assertGt(observedDeadline, block.timestamp);
        assertTrue(observedDeadline != previousDeadline);
        assertEq(venue.balanceOf(address(terminal)), physicalBefore);
        assertEq(asset.balanceOf(address(terminal)), childBefore);
        assertEq(asset.balanceOf(address(this)), controllerBefore);
        assertEq(venue.attemptState(address(terminal), root, previousAttempt), 2);
        assertEq(venue.attemptState(address(terminal), root, newAttempt), 1);
        assertTrue(terminal.attemptUsed(root, newAttempt));

        ghostAttempt = newAttempt;
        ghostDeadline = observedDeadline;
        ghostAttemptIndex += 1;
        ghostStateIndex += 1;
        ghostAttemptHistory.push(newAttempt);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.externalKey, _attemptKey(root, newAttempt));
        assertEq(facts.staleAt, observedDeadline);
        _assertPendingGhosts();
        _assertGhosts();
    }

    function _assertGhosts() private view {
        assertEq(terminal.authenticatedInnerShares(), ghostActive);
        assertEq(terminal.totalSupply(), ghostActive);
        assertEq(terminal.balanceOf(address(this)), ghostActive);
        if (ghostTicket == 0) {
            assertEq(terminal.activeTicketId(), 0);
        } else {
            _assertPendingGhosts();
        }
    }

    function _assertPendingGhosts() private view {
        assertEq(terminal.activeTicketId(), ghostTicket);
        assertEq(terminal.activeWorkRoot(), ghostRoot);
        assertEq(terminal.activeAttemptId(), ghostAttempt);
        assertEq(terminal.activeRemainingUnits(), ghostRemaining);
        assertEq(terminal.activeCumulativePaid(), ghostCumulativePaid);
        assertEq(terminal.activeDeadline(), ghostDeadline);
        assertEq(terminal.attemptIndex(), ghostAttemptIndex);
        assertEq(terminal.stateIndex(), ghostStateIndex);
        assertEq(terminal.receiptIndex(), ghostReceiptIndex);
    }

    function _clearGhostPending() private {
        ghostPendingShares = 0;
        ghostPendingBasis = 0;
        ghostTicket = 0;
        ghostRoot = bytes32(0);
        ghostAttempt = bytes32(0);
        ghostRemaining = 0;
        ghostCumulativePaid = 0;
        ghostReceipts = 0;
        ghostDeadline = 0;
        ghostAttemptIndex = 0;
        delete ghostAttemptHistory;
    }

    function _attemptKey(bytes32 root, bytes32 attempt) private view returns (bytes32) {
        return
            keccak256(abi.encode(EXTERNAL_KEY_DOMAIN, block.chainid, address(terminal), address(venue), root, attempt));
    }

    function _snapshotHash(
        uint8 stage,
        uint256 authenticated,
        uint256 supply,
        uint256 physical,
        uint256 ticket,
        bytes32 root,
        bytes32 attempt,
        uint256 remaining,
        uint256 cumulativePaid,
        uint64 deadline,
        uint256 attemptNumber
    ) private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                stage,
                authenticated,
                supply,
                physical,
                ticket,
                root,
                attempt,
                remaining,
                cumulativePaid,
                deadline,
                attemptNumber
            )
        );
    }

    function _assertDepositOrder(Vm.Log[] memory logs) private view {
        uint256 venueMint = _findLog(logs, address(venue), TRANSFER_TOPIC, 0);
        uint256 outerMint = _findLog(logs, address(terminal), TRANSFER_TOPIC, 0);
        uint256 depositLog = _findLog(logs, address(terminal), DEPOSIT_TOPIC, 0);
        assertLt(venueMint, outerMint);
        assertLt(outerMint, depositLog);
    }

    function _assertStartOrder(Vm.Log[] memory logs) private view {
        uint256 venueBurn = _findLog(logs, address(venue), TRANSFER_TOPIC, 0);
        uint256 opened = _findLog(logs, address(ledger), TICKET_OPENED_TOPIC, 0);
        uint256 outerBurn = _findLog(logs, address(terminal), TRANSFER_TOPIC, 0);
        uint256 started = _findLog(logs, address(terminal), EXIT_STARTED_TOPIC, 0);
        assertLt(venueBurn, opened);
        assertLt(opened, outerBurn);
        assertLt(outerBurn, started);
    }

    function _assertTerminalCheckpointOrder(Vm.Log[] memory logs) private view {
        uint256 settled = _findLog(logs, address(ledger), TICKET_SETTLED_TOPIC, 0);
        uint256 controllerDelivery = _findLog(logs, address(asset), TRANSFER_TOPIC, 0);
        uint256 checkpointed = _findLog(logs, address(terminal), EXIT_CHECKPOINTED_TOPIC, 0);
        assertLt(settled, controllerDelivery);
        assertLt(controllerDelivery, checkpointed);
    }

    function _assertImmediateTerminalStartOrder(Vm.Log[] memory logs) private view {
        uint256 outerBurn = _findLog(logs, address(terminal), TRANSFER_TOPIC, 0);
        uint256 settled = _findLog(logs, address(ledger), TICKET_SETTLED_TOPIC, 0);
        uint256 controllerDelivery = _findLog(logs, address(asset), TRANSFER_TOPIC, 1);
        uint256 started = _findLog(logs, address(terminal), EXIT_STARTED_TOPIC, 0);
        assertLt(outerBurn, settled);
        assertLt(settled, controllerDelivery);
        assertLt(controllerDelivery, started);
    }

    function _assertRekickOrder(Vm.Log[] memory logs) private view {
        uint256 ledgerRekick = _findLog(logs, address(ledger), TICKET_REKICKED_TOPIC, 0);
        uint256 announced = _findLog(logs, address(terminal), EXIT_REKICKED_TOPIC, 0);
        assertLt(ledgerRekick, announced);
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

    function _assertDerivedSupplyTrace(
        Vm.DebugStep[] memory trace,
        uint8 announcementOpcode,
        bool expectEpochWrite,
        string memory context
    ) private view {
        uint256 supplyWrite = type(uint256).max;
        uint256 transferLog = type(uint256).max;
        uint256 announcement = type(uint256).max;
        uint256 epochWrites;
        uint256 supplyWrites;
        for (uint256 i; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal)) continue;
            if (step.opcode == OP_SSTORE && step.stack.length != 0) {
                if (step.stack[0] == REMOVED_MIRROR_SLOT) ++epochWrites;
                if (step.stack[0] == TOTAL_SUPPLY_SLOT) {
                    ++supplyWrites;
                    supplyWrite = i;
                }
            }
            if (step.opcode == OP_LOG3) {
                if (transferLog == type(uint256).max) transferLog = i;
                else if (announcementOpcode == OP_LOG3) announcement = i;
            }
            if (announcementOpcode == OP_LOG4 && step.opcode == OP_LOG4) announcement = i;
        }
        assertEq(epochWrites, expectEpochWrite ? 1 : 0, string.concat(context, " shifted epoch writes"));
        assertEq(supplyWrites, 1, string.concat(context, " supply writes"));
        assertNotEq(transferLog, type(uint256).max, string.concat(context, " Transfer"));
        assertNotEq(announcement, type(uint256).max, string.concat(context, " announcement"));
        assertLt(supplyWrite, transferLog, string.concat(context, " supply before Transfer"));
        assertLt(transferLog, announcement, string.concat(context, " Transfer before announcement"));
    }

    function _assertNoEpochOrSupplyWrite(Vm.DebugStep[] memory trace, string memory context) private view {
        uint256 epochWrites;
        uint256 supplyWrites;
        for (uint256 i; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal) || step.opcode != OP_SSTORE || step.stack.length == 0) continue;
            if (step.stack[0] == WORK_EPOCH_SLOT) ++epochWrites;
            if (step.stack[0] == TOTAL_SUPPLY_SLOT) ++supplyWrites;
        }
        assertEq(epochWrites, 0, string.concat(context, " epoch writes"));
        assertEq(supplyWrites, 0, string.concat(context, " supply writes"));
    }

    function _assertStartStateBeforeAnnouncement(Vm.DebugStep[] memory trace, bytes32 root, bytes32 attempt)
        private
        view
    {
        uint256 announcement = _findLastTraceOpcode(trace, address(terminal), OP_LOG4, "start announcement");
        uint256 controllerDelivery = _findLastTraceOpcode(trace, address(asset), OP_LOG3, "start delivery");
        assertLt(controllerDelivery, announcement, "start delivery before announcement");
        _assertSlotWriteBefore(trace, WORK_EPOCH_SLOT, announcement, "start epoch");
        _assertSlotWriteBefore(trace, _mappingSlot(root, WORK_ROOT_USED_SLOT), announcement, "start root replay");
        _assertSlotWriteBefore(trace, _attemptUsedStorageSlot(root, attempt), announcement, "start attempt replay");
        _assertSlotWriteBefore(trace, ACTIVE_TICKET_SLOT, announcement, "start ticket");
        _assertSlotWriteBefore(trace, ACTIVE_ROOT_SLOT, announcement, "start root");
        _assertSlotWriteBefore(trace, ACTIVE_ATTEMPT_SLOT, announcement, "start attempt");
        _assertSlotWriteBefore(trace, ACTIVE_REMAINING_SLOT, announcement, "start remaining");
        _assertSlotWriteBefore(trace, ACTIVE_PAID_SLOT, announcement, "start cumulative paid");
        _assertSlotWriteBefore(trace, ACTIVE_DEADLINE_SLOT, announcement, "start deadline");
        _assertSlotWriteBefore(trace, ATTEMPT_INDEX_SLOT, announcement, "start attempt index");
        _assertSlotWriteBefore(trace, RECEIPT_INDEX_SLOT, announcement, "start receipt index");
        _assertSlotWriteBefore(trace, STATE_INDEX_SLOT, announcement, "start state index");
    }

    function _assertTerminalClearBeforeDeliveryAndAnnouncement(Vm.DebugStep[] memory trace) private view {
        uint256 announcement = _findLastTraceOpcode(trace, address(terminal), OP_LOG4, "checkpoint announcement");
        uint256 controllerDelivery = _findLastTraceOpcode(trace, address(asset), OP_LOG3, "checkpoint delivery");
        assertLt(controllerDelivery, announcement, "checkpoint delivery before announcement");
        _assertSlotWriteBefore(trace, ACTIVE_TICKET_SLOT, controllerDelivery, "checkpoint ticket clear");
        _assertSlotWriteBefore(trace, ACTIVE_ROOT_SLOT, controllerDelivery, "checkpoint root clear");
        _assertSlotWriteBefore(trace, ACTIVE_ATTEMPT_SLOT, controllerDelivery, "checkpoint attempt clear");
        _assertSlotWriteBefore(trace, ACTIVE_REMAINING_SLOT, controllerDelivery, "checkpoint remaining clear");
        _assertSlotWriteBefore(trace, ACTIVE_PAID_SLOT, controllerDelivery, "checkpoint paid clear");
        _assertSlotWriteBefore(trace, ACTIVE_DEADLINE_SLOT, controllerDelivery, "checkpoint deadline clear");
    }

    function _assertRekickStateBeforeAnnouncement(Vm.DebugStep[] memory trace, bytes32 root, bytes32 attempt)
        private
        view
    {
        uint256 announcement = _findLastTraceOpcode(trace, address(terminal), OP_LOG4, "rekick announcement");
        _assertSlotWriteBefore(trace, _attemptUsedStorageSlot(root, attempt), announcement, "rekick attempt replay");
        _assertSlotWriteBefore(trace, ACTIVE_ATTEMPT_SLOT, announcement, "rekick active attempt");
        _assertSlotWriteBefore(trace, ACTIVE_DEADLINE_SLOT, announcement, "rekick deadline");
        _assertSlotWriteBefore(trace, ATTEMPT_INDEX_SLOT, announcement, "rekick attempt index");
        _assertSlotWriteBefore(trace, STATE_INDEX_SLOT, announcement, "rekick state index");
    }

    function _assertSlotWriteBefore(Vm.DebugStep[] memory trace, uint256 slot, uint256 boundary, string memory context)
        private
        view
    {
        uint256 writeIndex = type(uint256).max;
        for (uint256 i; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (
                step.contractAddr == address(terminal) && step.opcode == OP_SSTORE && step.stack.length != 0
                    && step.stack[0] == slot
            ) {
                writeIndex = i;
            }
        }
        assertNotEq(writeIndex, type(uint256).max, string.concat(context, " write"));
        assertLt(writeIndex, boundary, string.concat(context, " before boundary"));
    }

    function _findLastTraceOpcode(Vm.DebugStep[] memory trace, address emitter, uint8 opcode, string memory context)
        private
        pure
        returns (uint256 index)
    {
        index = type(uint256).max;
        for (uint256 i; i < trace.length; ++i) {
            if (trace[i].contractAddr == emitter && trace[i].opcode == opcode) index = i;
        }
        require(index != type(uint256).max, context);
    }

    function _mappingSlot(bytes32 key, uint256 slot) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(key, slot)));
    }

    function _attemptUsedStorageSlot(bytes32 root, bytes32 attempt) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(attempt, _mappingSlot(root, ATTEMPT_USED_SLOT))));
    }

    function _newFactory() private returns (AuctionStreaming4626Factory built) {
        bytes memory template = type(AuctionStreaming4626).creationCode;
        uint256 split = template.length / 2;
        AuctionStreaming4626InitCodeStore head = new AuctionStreaming4626InitCodeStore(_slice(template, 0, split));
        AuctionStreaming4626InitCodeStore tail =
            new AuctionStreaming4626InitCodeStore(_slice(template, split, template.length));
        built = new AuctionStreaming4626Factory(FAMILY_ID, FAMILY_VERSION, address(head), address(tail));
    }

    function _coolLifecycle() private {
        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(asset));
        vm.cool(address(ledger));
    }

    function _assertRekickRolledBack(bytes32 root, bytes32 first) private view {
        assertEq(terminal.activeAttemptId(), first);
        assertEq(venue.attemptState(address(terminal), root, first), 1);
        assertEq(terminal.attemptIndex(), 1);
    }

    function _slice(bytes memory input, uint256 start, uint256 end) private pure returns (bytes memory output) {
        output = new bytes(end - start);
        for (uint256 i; i < output.length; ++i) {
            output[i] = input[start + i];
        }
    }
}
