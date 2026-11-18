// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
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

contract ASToken is ERC20 {
    bool public taxed;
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
        taxed = value;
    }

    function configureReentry(address from, address to, address target) external {
        reentryFrom = from;
        reentryTo = to;
        reentryTarget = target;
        reentryBlocked = false;
        reentrySelector = bytes4(0);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (taxed && from != address(0) && to != address(0) && value != 0) {
            super._update(from, to, value - 1);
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

contract ASVenue is ERC4626, IAuctionStreamingVenue {
    struct Root {
        bytes32 currentAttempt;
        uint256 remainingUnits;
        uint256 cumulativePaid;
        uint64 deadline;
        bool terminal;
        uint256 reservedAssets;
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

    constructor(IERC20 asset_) ERC20("Auction Venue", "ASVENUE") ERC4626(asset_) {}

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

    function setMutateOnRekick(bool shares, bool assets) external {
        mutateSharesOnRekick = shares;
        mutateAssetsOnRekick = assets;
    }

    function setNextAttempt(uint256 value) external {
        nextAttempt = value;
    }
}

contract AuctionStreaming4626FamilyTest is Test {
    bytes32 internal constant FAMILY_ID = keccak256("auction-streaming-test");
    uint64 internal constant FAMILY_VERSION = 1;
    address internal constant ALICE = address(0xA11CE);
    uint256 internal constant START_GAS_CEILING = 725_000;
    uint256 internal constant CHECKPOINT_GAS_CEILING = 175_000;
    uint256 internal constant REKICK_GAS_CEILING = 175_000;

    ASToken internal asset;
    ASVenue internal venue;
    AuctionStreaming4626Factory internal factory;
    AuctionStreaming4626 internal terminal;
    IAsyncExitLedger internal ledger;

    function setUp() public {
        asset = new ASToken();
        venue = new ASVenue(asset);
        factory = _newFactory();
        terminal = AuctionStreaming4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        asset.mint(address(this), 1000e18);
        asset.approve(address(terminal), type(uint256).max);
        terminal.deposit(100e18, address(this));
    }

    function test_ProvenancePredictionAndExactStores() public {
        ASVenue second = new ASVenue(asset);
        address predicted = factory.predictTerminal(address(this), address(second), address(asset));
        address child = factory.createTerminal(address(this), address(second), address(asset));
        assertEq(child, predicted);
        assertTrue(factory.isFactoryTerminal(child));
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
        (uint256 secondTicket,,, uint256 secondReceipt, bool secondDone) = terminal.startExit(20e18, 25e18);
        assertTrue(secondDone);
        assertEq(secondReceipt, 20e18);
        assertEq(uint8(ledger.ticket(secondTicket).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(ledger.ticket(secondTicket).realizedLoss, 5e18);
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
        venue.setMutateOnRekick(false, true);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidTerminalAssetDelta.selector);
        terminal.rekickExit();
        assertEq(terminal.activeAttemptId(), attempt);
        assertEq(venue.attemptState(address(terminal), root, attempt), 1);

        venue.setMutateOnRekick(true, false);
        vm.expectPartialRevert(AuctionStreaming4626.InvalidInnerShareDelta.selector);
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

    function test_RekickRejectsEveryInvalidAttemptTransitionAndRollsBack() public {
        (, bytes32 root, bytes32 first,,) = terminal.startExit(20e18, 20e18);
        vm.warp(terminal.activeDeadline());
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
        vm.expectPartialRevert(AuctionStreaming4626.VenueRuntimeChanged.selector);
        terminal.checkpointExit();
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
