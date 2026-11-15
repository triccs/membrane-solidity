// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IStreamingClaim4626} from "../contracts/interfaces/IStreamingClaim4626.sol";
import {IStreamingClaimVenue} from "../contracts/interfaces/IStreamingClaimVenue.sol";
import {AsyncExitLedger} from "../contracts/vaults/AsyncExitLedger.sol";
import {StreamingClaim4626} from "../contracts/vaults/StreamingClaim4626.sol";
import {StreamingClaim4626Factory} from "../contracts/vaults/StreamingClaim4626Factory.sol";

interface ISTADShareBurn {
    function confiscateShares(address from, uint256 amount) external;
}

contract STADAsset is ERC20 {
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
    uint256 public hookBurnShares;

    constructor() ERC20("Streaming derivation asset", "STDA") {}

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
        hookBurnShares = shares;
        burnVenueSharesOnTransfer = true;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (burnVenueSharesOnTransfer && to == hookTerminal) {
            burnVenueSharesOnTransfer = false;
            ISTADShareBurn(hookVenue).confiscateShares(hookTerminal, hookBurnShares);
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
    }
}

/// @dev Deliberately non-1:1: two terminal-asset units mint one venue share.
contract STADTwoAssetsPerShareVenue is ERC20 {
    struct RequestState {
        uint256 remaining;
        bool forcedTerminal;
    }

    struct Snapshot {
        uint8 stage;
        uint256 authenticated;
        uint256 supply;
        uint256 physicalShares;
        uint256 activeRemaining;
        uint256 progressIndex;
    }

    IERC20 public immutable underlying;
    address public terminal;
    uint256 public nextRequestId = 1;
    uint256 public claimStep;
    uint256 public shortBy;
    uint8 public requestFault; // 1=malformed, 2=short retire, 3=child asset, 4=controller asset, 5=immediate receipt
    uint8 public claimFault; // 1=revert, 2=non-void, 3=no progress, 4=increase remaining
    uint8 public statusFault; // 1=revert, 2=short, 3=bad bool
    uint8 public postStatusFault;
    bool public callbacksEnabled;
    bool public zeroPayout;
    bool public burnActiveOnClaim;
    bool public forceTerminalStatus;
    bool public forceNonTerminalStatus;
    bool public forceTerminalAfterClaim;
    bool public directControllerTopUpOnClaim;
    bool public burnChildAssetOnClaim;
    mapping(address account => mapping(uint256 requestId => RequestState)) public requests;
    Snapshot[] private _snapshots;

    constructor(IERC20 underlying_) ERC20("Streaming derivation venue share", "STDVS") {
        underlying = underlying_;
    }

    function configureTerminal(address terminal_) external {
        terminal = terminal_;
    }

    function setClaimStep(uint256 value) external {
        claimStep = value;
    }

    function setRequestFault(uint8 value) external {
        requestFault = value;
    }

    function setClaimFault(uint8 value) external {
        claimFault = value;
    }

    function setStatusFault(uint8 value) external {
        statusFault = value;
    }

    function setPostStatusFault(uint8 value) external {
        postStatusFault = value;
    }

    function setPayout(bool zeroPayout_, uint256 shortBy_) external {
        zeroPayout = zeroPayout_;
        shortBy = shortBy_;
    }

    function setBurnActiveOnClaim(bool value) external {
        burnActiveOnClaim = value;
    }

    function setForceTerminalStatus(bool value) external {
        forceTerminalStatus = value;
    }

    function setForceNonTerminalStatus(bool value) external {
        forceNonTerminalStatus = value;
    }

    function setForceTerminalAfterClaim(bool value) external {
        forceTerminalAfterClaim = value;
    }

    function setDirectControllerTopUpOnClaim(bool value) external {
        directControllerTopUpOnClaim = value;
    }

    function setBurnChildAssetOnClaim(bool value) external {
        burnChildAssetOnClaim = value;
    }

    function setCallbacksEnabled(bool value) external {
        callbacksEnabled = value;
    }

    function setNextRequestId(uint256 value) external {
        nextRequestId = value;
    }

    function donateShares(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function confiscateShares(address from, uint256 amount) external {
        _burn(from, amount);
    }

    function distort(address account, uint256 requestId, uint256 remaining, bool terminal_) external {
        requests[account][requestId] = RequestState({remaining: remaining, forcedTerminal: terminal_});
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
        _burn(msg.sender, requestFault == 2 ? shares - 1 : shares);
        requestId = nextRequestId++;
        requests[msg.sender][requestId].remaining = shares * 2;
        if (requestFault == 3) STADAsset(address(underlying)).burnForTest(msg.sender, 1);
        if (requestFault == 4) {
            address controller = IStreamingClaim4626(msg.sender).controller();
            STADAsset(address(underlying)).burnForTest(controller, 1);
        }
        if (requestFault == 5) underlying.transfer(msg.sender, 1);
        _capture(2);
        if (requestFault == 1) {
            assembly ("memory-safe") {
                mstore(0, requestId)
                return(31, 1)
            }
        }
    }

    function claim(uint256 requestId, address receiver) external {
        if (claimFault == 1) revert("claim fault");
        RequestState storage state = requests[msg.sender][requestId];
        uint256 remaining = state.remaining;
        uint256 amount = claimStep == 0 || claimStep > remaining ? remaining : claimStep;
        if (claimFault == 3) amount = 0;
        if (claimFault == 4) state.remaining = remaining + 1;
        else state.remaining = remaining - amount;
        if (forceTerminalAfterClaim) state.forcedTerminal = true;
        if (burnActiveOnClaim) _burn(msg.sender, balanceOf(msg.sender));
        if (burnChildAssetOnClaim) STADAsset(address(underlying)).burnForTest(msg.sender, 1);

        uint256 payout = zeroPayout || amount <= shortBy ? 0 : amount - shortBy;
        if (payout != 0 && directControllerTopUpOnClaim) {
            address controller = IStreamingClaim4626(msg.sender).controller();
            underlying.transfer(controller, 1);
            underlying.transfer(receiver, payout - 1);
        } else if (payout != 0) {
            underlying.transfer(receiver, payout);
        }
        _capture(3);
        if (postStatusFault != 0) statusFault = postStatusFault;
        if (claimFault == 2) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
    }

    function status(address account, uint256 requestId) external view returns (uint256 remainingClaim, bool terminal_) {
        if (statusFault == 1) revert("status fault");
        RequestState storage state = requests[account][requestId];
        remainingClaim = state.remaining;
        terminal_ = state.forcedTerminal || forceTerminalStatus || remainingClaim == 0;
        if (forceNonTerminalStatus) terminal_ = false;
        if (statusFault == 2) {
            assembly ("memory-safe") {
                mstore(0, remainingClaim)
                return(0, 32)
            }
        }
        if (statusFault == 3) {
            assembly ("memory-safe") {
                mstore(0, remainingClaim)
                mstore(32, 2)
                return(0, 64)
            }
        }
    }

    function _capture(uint8 stage) private {
        if (!callbacksEnabled) return;
        IStreamingClaim4626 child = IStreamingClaim4626(terminal);
        _snapshots.push(
            Snapshot({
                stage: stage,
                authenticated: child.authenticatedInnerShares(),
                supply: child.totalSupply(),
                physicalShares: balanceOf(terminal),
                activeRemaining: child.activeRemainingClaim(),
                progressIndex: child.progressIndex()
            })
        );
    }
}

contract STADRawDeployer {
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
            new StreamingClaim4626(familyId, familyVersion, controller, venue, asset, capabilities, finalityProfileHash)
        );
    }
}

contract STADAlternateRuntimeVenue {
    function maxDeposit(address) external pure returns (uint256) {
        return 17e18;
    }

    function balanceOf(address) external pure returns (uint256) {
        return type(uint256).max;
    }
}

/// @notice Post-edit proof that the derived authenticated getter equals independently reconstructed active rights.
contract StreamingAuthenticatedSharesDerivationEquivalenceTest is Test {
    bytes32 private constant FAMILY_ID = keccak256("streaming-authenticated-shares-derivation-proof");
    uint64 private constant FAMILY_VERSION = 1;
    address private constant ALICE = address(0xA11CE);
    address private constant KEEPER = address(0xB0B);

    bytes32 private constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    bytes32 private constant DEPOSIT_TOPIC = keccak256("Deposit(address,address,uint256,uint256)");
    bytes32 private constant EXIT_REQUESTED_TOPIC =
        keccak256("ExitRequested(uint256,bytes32,uint256,uint256,uint256,uint256,uint256)");
    bytes32 private constant EXIT_PROGRESSED_TOPIC =
        keccak256("ExitProgressed(uint256,uint256,address,uint256,uint256,uint256,bool)");
    bytes32 private constant TICKET_OPENED_TOPIC = keccak256(
        "TicketOpened(uint256,address,bytes32,uint8,address,address,address,address,uint256,uint256,uint256,uint256,uint64)"
    );
    bytes32 private constant RECEIPT_RECORDED_TOPIC = keccak256("TerminalReceiptRecorded(uint256,uint256,uint256)");
    bytes32 private constant TICKET_SETTLED_TOPIC = keccak256("TicketSettled(uint256,uint256,uint256)");
    uint256 private constant TOTAL_SUPPLY_SLOT = 2;
    uint256 private constant REQUEST_EPOCH_SLOT = 5;
    uint256 private constant ACTIVE_TICKET_SLOT = 6;
    uint256 private constant ACTIVE_KEY_SLOT = 7;
    uint256 private constant ACTIVE_REQUEST_SLOT = 8;
    uint256 private constant ACTIVE_REMAINING_SLOT = 9;
    uint256 private constant REMOVED_MIRROR_SHIFTED_PROGRESS_SLOT = 10;
    uint8 private constant OP_SSTORE = 0x55;
    uint8 private constant OP_LOG3 = 0xa3;
    uint8 private constant OP_LOG4 = 0xa4;

    STADAsset private asset;
    STADTwoAssetsPerShareVenue private venue;
    StreamingClaim4626Factory private factory;
    StreamingClaim4626 private terminal;
    IAsyncExitLedger private ledger;

    uint256 private ghostActive;
    uint256 private ghostPendingShares;
    uint256 private ghostPendingAssets;
    uint256 private ghostPendingBasis;
    uint256 private ghostTicketId;
    bytes32 private ghostExternalKey;
    uint256 private ghostRequestId;
    uint256 private ghostReceipts;

    function setUp() public {
        asset = new STADAsset();
        venue = new STADTwoAssetsPerShareVenue(asset);
        factory = new StreamingClaim4626Factory(FAMILY_ID, FAMILY_VERSION);
        terminal = StreamingClaim4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        venue.configureTerminal(address(terminal));
        asset.mint(address(this), 1000e18);
        asset.approve(address(terminal), type(uint256).max);
        _assertGhosts();
    }

    function test_RawGetterAbiNonOneToOneAndRepeatedPartialCycles() public {
        bytes4 selector = bytes4(keccak256("authenticatedInnerShares()"));
        assertEq(selector, IStreamingClaim4626.authenticatedInnerShares.selector);
        _assertRawAuthenticated(selector, 0);

        _deposit(20e18);
        assertEq(ghostActive, 10e18);
        _assertRawAuthenticated(selector, 10e18);
        _request(10e18, 19e18);
        _assertRawAuthenticated(selector, 0);
        venue.setClaimStep(8e18);
        _progress();
        assertEq(ghostPendingAssets, 12e18);
        venue.setClaimStep(12e18);
        _progress();
        _assertRawAuthenticated(selector, 0);

        _deposit(8e18);
        _assertRawAuthenticated(selector, 4e18);
        _request(4e18, 7e18);
        venue.setClaimStep(3e18);
        _progress();
        venue.setClaimStep(5e18);
        _progress();
        _assertRawAuthenticated(selector, 0);
    }

    function test_ControllerRightsDonationsAndNontransferability() public {
        _deposit(40e18);
        asset.mint(address(terminal), 7e18);
        venue.donateShares(address(terminal), 9e18);
        _assertGhosts();
        assertEq(venue.balanceOf(address(terminal)), 29e18);
        _deposit(4e18);
        assertEq(ghostActive, 22e18);
        assertEq(venue.balanceOf(address(terminal)), 31e18);

        asset.mint(ALICE, 4e18);
        vm.startPrank(ALICE);
        asset.approve(address(terminal), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.UnauthorizedController.selector, ALICE));
        terminal.deposit(4e18, ALICE);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.UnauthorizedController.selector, ALICE));
        terminal.requestExit(1e18, 1e18);
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.InvalidReceiver.selector, ALICE));
        terminal.deposit(4e18, ALICE);
        vm.expectRevert(StreamingClaim4626.SharesNotTransferable.selector);
        terminal.transfer(ALICE, 1);
        vm.expectRevert(StreamingClaim4626.SharesNotTransferable.selector);
        terminal.approve(ALICE, 1);
        _request(10e18, 20e18);
        assertEq(ghostActive, 12e18);
        _assertGhosts();
    }

    function test_CallbackSnapshotsAndExactCrossContractEventOrder() public {
        venue.setCallbacksEnabled(true);
        vm.recordLogs();
        _deposit(20e18);
        _assertDepositOrder(vm.getRecordedLogs());
        STADTwoAssetsPerShareVenue.Snapshot memory snap = venue.snapshotAt(0);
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
        assertEq(snap.activeRemaining, 0);

        venue.resetSnapshots();
        venue.setClaimStep(8e18);
        vm.recordLogs();
        _progressAs(KEEPER);
        _assertProgressOrder(vm.getRecordedLogs(), false);
        snap = venue.snapshotAt(0);
        assertEq(snap.stage, 3);
        assertEq(snap.activeRemaining, 20e18);
        assertEq(snap.progressIndex, 0);

        venue.resetSnapshots();
        venue.setClaimStep(12e18);
        vm.recordLogs();
        _progress();
        _assertProgressOrder(vm.getRecordedLogs(), true);
        snap = venue.snapshotAt(0);
        assertEq(snap.activeRemaining, 12e18);
        assertEq(snap.progressIndex, 1);
    }

    function test_TraceDerivedSupplyAndShiftedRequestCommitOrder() public {
        if (!vm.envOr("STREAMING_AUTH_ORDER_TRACE", false)) return;
        vm.startDebugTraceRecording();
        _deposit(20e18);
        _assertPostDepositTrace(vm.stopAndReturnDebugTraceRecording());

        vm.startDebugTraceRecording();
        _request(10e18, 20e18);
        _assertPostRequestTrace(vm.stopAndReturnDebugTraceRecording());
    }

    function test_RuntimeMutationClosesViewsAndEveryActionBoundary() public {
        bytes memory runtime = address(venue).code;
        bytes32 expectedCodehash = terminal.venueRuntimeCodehash();
        STADAlternateRuntimeVenue alternate = new STADAlternateRuntimeVenue();
        bytes memory alternateRuntime = address(alternate).code;
        vm.etch(address(venue), alternateRuntime);
        bytes32 mutatedCodehash = address(venue).codehash;
        assertNotEq(mutatedCodehash, expectedCodehash);
        assertEq(terminal.maxDeposit(address(this)), 0);
        vm.expectRevert(StreamingClaim4626.AuthenticatedValueUnavailable.selector);
        terminal.totalAssets();
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.VenueRuntimeChanged.selector, expectedCodehash, mutatedCodehash)
        );
        terminal.deposit(20e18, address(this));

        vm.etch(address(venue), runtime);
        _deposit(20e18);
        vm.etch(address(venue), alternateRuntime);
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.VenueRuntimeChanged.selector, expectedCodehash, mutatedCodehash)
        );
        terminal.requestExit(10e18, 20e18);

        vm.etch(address(venue), runtime);
        _request(10e18, 20e18);
        vm.etch(address(venue), alternateRuntime);
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.VenueRuntimeChanged.selector, expectedCodehash, mutatedCodehash)
        );
        terminal.progressExit();
        vm.etch(address(venue), runtime);
        _assertPendingLive();
        _progress();
    }

    function test_RequestFaultsRollbackEveryActiveAndPendingSurface() public {
        _deposit(20e18);
        asset.mint(address(terminal), 3e18);

        for (uint8 fault = 1; fault <= 5; ++fault) {
            venue.setRequestFault(fault);
            vm.expectRevert();
            terminal.requestExit(10e18, 19e18);
            _assertNoPendingRollback();
        }
        venue.setRequestFault(0);
        venue.setForceTerminalStatus(true);
        vm.expectRevert();
        terminal.requestExit(10e18, 19e18);
        _assertNoPendingRollback();
        venue.setForceTerminalStatus(false);
        venue.setStatusFault(2);
        vm.expectRevert();
        terminal.requestExit(10e18, 19e18);
        _assertNoPendingRollback();
    }

    function test_ProgressFaultsRollbackReceiptsNativeStateAndLedger() public {
        _deposit(20e18);
        _request(10e18, 19e18);
        venue.setClaimStep(8e18);

        for (uint8 fault = 1; fault <= 4; ++fault) {
            venue.setClaimFault(fault);
            vm.expectRevert();
            terminal.progressExit();
            _assertProgressRollback(20e18);
        }
        venue.setClaimFault(0);
        venue.setPostStatusFault(2);
        vm.expectRevert();
        terminal.progressExit();
        _assertProgressRollback(20e18);
        venue.setPostStatusFault(3);
        vm.expectRevert();
        terminal.progressExit();
        _assertProgressRollback(20e18);
    }

    function test_StatusFinalityTaxAndActiveShareMutationRollbackExactly() public {
        _deposit(40e18);
        _request(10e18, 20e18);
        venue.setClaimStep(8e18);

        venue.distort(address(terminal), ghostRequestId, 19e18, false);
        vm.expectRevert();
        terminal.progressExit();
        venue.distort(address(terminal), ghostRequestId, 20e18, false);

        venue.setForceTerminalAfterClaim(true);
        vm.expectRevert();
        terminal.progressExit();
        venue.setForceTerminalAfterClaim(false);
        _assertProgressRollback(20e18);

        venue.setClaimStep(20e18);
        venue.setForceNonTerminalStatus(true);
        vm.expectRevert();
        terminal.progressExit();
        venue.setForceNonTerminalStatus(false);
        _assertProgressRollback(20e18);

        venue.setClaimStep(8e18);
        venue.setBurnActiveOnClaim(true);
        vm.expectRevert();
        terminal.progressExit();
        venue.setBurnActiveOnClaim(false);
        _assertProgressRollback(20e18);

        asset.setTaxed(true);
        vm.expectRevert();
        terminal.progressExit();
        asset.setTaxed(false);
        _assertProgressRollback(20e18);
    }

    function test_PhysicalActiveLossCannotEraseOrBlockPendingRecovery() public {
        _deposit(200e18);
        _request(40e18, 75e18);
        venue.confiscateShares(address(terminal), 60e18);
        assertEq(terminal.authenticatedInnerShares(), ghostActive);
        venue.setClaimStep(80e18);
        _progress();
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(facts.realizedYield, 5e18);

        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.InsufficientAuthenticatedBacking.selector, 0, 60e18));
        terminal.totalAssets();
        vm.expectRevert(StreamingClaim4626.IssuanceClosed.selector);
        terminal.deposit(2e18, address(this));
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.InsufficientAuthenticatedBacking.selector, 0, 60e18));
        terminal.requestExit(1e18, 1e18);
    }

    function test_DepositBackingGuardCatchesPostMaxDepositCallbackLoss() public {
        _deposit(20e18);
        asset.setVenueShareBurnHook(address(venue), address(terminal), 1e18);

        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.InsufficientAuthenticatedBacking.selector, 9e18, 10e18)
        );
        terminal.deposit(2e18, address(this));

        assertEq(venue.balanceOf(address(terminal)), 10e18);
        assertEq(asset.balanceOf(address(this)), 980e18);
        assertEq(asset.balanceOf(address(terminal)), 0);
        _assertGhosts();
    }

    function test_ProgressReceiptUsesMeasuredDeltaNotDonatedChildBalance() public {
        _deposit(20e18);
        asset.mint(address(terminal), 3e18);
        _request(10e18, 19e18);

        venue.setClaimStep(8e18);
        (uint256 firstReceipt, bool firstTerminal) = _progress();
        assertEq(firstReceipt, 8e18);
        assertFalse(firstTerminal);
        assertEq(asset.balanceOf(address(terminal)), 3e18);
        assertEq(ledger.ticket(1).cumulativeTerminalReceipts, 8e18);

        venue.setClaimStep(12e18);
        (uint256 secondReceipt, bool secondTerminal) = _progress();
        assertEq(secondReceipt, 12e18);
        assertTrue(secondTerminal);
        assertEq(asset.balanceOf(address(terminal)), 3e18);
        assertEq(ledger.ticket(1).cumulativeTerminalReceipts, 20e18);
    }

    function test_ProgressRejectsChildBalanceDecreaseWithExactDirectionError() public {
        _deposit(20e18);
        asset.mint(address(terminal), 3e18);
        _request(10e18, 19e18);
        venue.setClaimStep(8e18);
        venue.setPayout(true, 0);
        venue.setBurnChildAssetOnClaim(true);

        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.InvalidTerminalAssetDirection.selector, 3e18, 3e18 - 1)
        );
        terminal.progressExit();

        _assertProgressRollbackWithChild(20e18, 3e18);
    }

    function test_InnerExactSendRejectsChildSurchargeDespiteExactReceiverIncrease() public {
        _deposit(20e18);
        asset.mint(address(terminal), 1);
        _request(10e18, 20e18);
        venue.setClaimStep(20e18);
        asset.setSurchargeRoute(address(terminal), address(this), true);

        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.InvalidTerminalAssetDelta.selector, 20e18, 20e18 + 1));
        terminal.progressExit();

        _assertProgressRollbackWithChild(20e18, 1);
    }

    function test_InnerExactSendRejectsAggregateOffsetTax() public {
        _deposit(20e18);
        _request(10e18, 20e18);
        venue.setClaimStep(20e18);
        venue.setDirectControllerTopUpOnClaim(true);
        asset.setTaxRoute(address(terminal), address(this), true);
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.InvalidTerminalAssetDelta.selector, 20e18 - 1, 20e18 - 2)
        );
        terminal.progressExit();
        _assertProgressRollback(20e18);
    }

    function test_ZeroAndShortTerminalReceiptsClassifyReservedBasisLoss() public {
        _deposit(20e18);
        _request(10e18, 19e18);
        venue.setPayout(true, 0);
        venue.setClaimStep(20e18);
        _progress();
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(facts.cumulativeTerminalReceipts, 0);
        assertEq(facts.realizedLoss, 19e18);

        venue.setPayout(false, 3e18);
        _deposit(20e18);
        _request(10e18, 19e18);
        venue.setClaimStep(20e18);
        _progress();
        facts = ledger.ticket(2);
        assertEq(facts.cumulativeTerminalReceipts, 17e18);
        assertEq(facts.realizedLoss, 2e18);
    }

    function test_KeeperProvenanceUniqueRequestsFactoryFactsAndCancellationAbsence() public {
        _deposit(40e18);
        (uint256 firstTicket, bytes32 firstKey, uint256 firstRequest) = _request(10e18, 20e18);
        assertEq(terminal.capabilities() & uint8(1 << uint8(IAsyncExitLedger.Capability.CANCELLABLE)), 0);
        vm.expectRevert(abi.encodeWithSelector(AsyncExitLedger.NotVault.selector, address(this)));
        ledger.cancel(firstTicket, 10e18);
        vm.prank(address(terminal));
        vm.expectRevert(
            abi.encodeWithSelector(
                AsyncExitLedger.CapabilityNotEnabled.selector, firstTicket, IAsyncExitLedger.Capability.CANCELLABLE
            )
        );
        ledger.cancel(firstTicket, 10e18);

        venue.setClaimStep(20e18);
        vm.recordLogs();
        _progressAs(KEEPER);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 progressed = _findLog(logs, address(terminal), EXIT_PROGRESSED_TOPIC, 0);
        assertEq(logs[progressed].topics[3], bytes32(uint256(uint160(KEEPER))));

        _deposit(20e18);
        (uint256 secondTicket, bytes32 secondKey, uint256 secondRequest) = _request(10e18, 19e18);
        assertEq(secondTicket, firstTicket + 1);
        assertEq(secondRequest, firstRequest + 1);
        assertNotEq(secondKey, firstKey);
        assertTrue(ledger.externalKeyUsed(address(venue), firstKey));
        assertTrue(ledger.externalKeyUsed(address(venue), secondKey));

        venue.setClaimStep(20e18);
        _progress();
        _deposit(2e18);
        venue.setNextRequestId(firstRequest);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.NativeRequestAlreadyUsed.selector, firstRequest));
        terminal.requestExit(1e18, 1e18);
        assertEq(venue.balanceOf(address(terminal)), ghostActive);
        _assertGhosts();

        STADTwoAssetsPerShareVenue secondVenue = new STADTwoAssetsPerShareVenue(asset);
        address predicted = factory.predictTerminal(address(this), address(secondVenue), address(asset));
        address child = factory.createTerminal(address(this), address(secondVenue), address(asset));
        bytes32 config = factory.configurationHash(address(this), address(secondVenue), address(asset));
        assertEq(child, predicted);
        assertEq(factory.terminalFor(config), child);
        assertTrue(factory.isFactoryTerminal(child));
        assertEq(factory.terminalRuntimeCodehash(child), child.codehash);

        STADRawDeployer raw = new STADRawDeployer();
        address lookalike = raw.deploy(
            FAMILY_ID,
            FAMILY_VERSION,
            address(this),
            address(venue),
            address(asset),
            factory.capabilities(),
            factory.finalityProfileHash()
        );
        assertFalse(factory.isFactoryTerminal(lookalike));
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
        returns (uint256 ticketId, bytes32 key, uint256 requestId)
    {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        (ticketId, key, requestId) = terminal.requestExit(shares, basis);
        uint256 afterPhysical = venue.balanceOf(address(terminal));
        uint256 measured = beforePhysical - afterPhysical;
        assertEq(measured, shares);
        (uint256 remaining, bool terminal_) = venue.requests(address(terminal), requestId);
        assertFalse(terminal_);
        ghostActive -= measured;
        ghostPendingShares = measured;
        ghostPendingAssets = remaining;
        ghostPendingBasis = basis;
        ghostTicketId = ticketId;
        ghostExternalKey = key;
        ghostRequestId = requestId;
        ghostReceipts = 0;
        bytes32 domain = keccak256("membrane.streaming-claim.external-key.v1");
        assertEq(
            key,
            keccak256(
                abi.encode(domain, block.chainid, address(terminal), address(venue), requestId, terminal.requestEpoch())
            )
        );
        _assertPendingLive();
    }

    function _progress() private returns (uint256 receipt, bool terminal_) {
        return _progressAs(address(this));
    }

    function _progressAs(address caller) private returns (uint256 receipt, bool terminal_) {
        uint256 beforePhysical = venue.balanceOf(address(terminal));
        uint256 beforeRemaining = ghostPendingAssets;
        vm.prank(caller);
        (uint256 ticketId, uint256 requestId, uint256 paid, bool isTerminal) = terminal.progressExit();
        receipt = paid;
        terminal_ = isTerminal;
        assertEq(ticketId, ghostTicketId);
        assertEq(requestId, ghostRequestId);
        assertEq(venue.balanceOf(address(terminal)), beforePhysical);
        (uint256 afterRemaining, bool nativeTerminal) = venue.status(address(terminal), requestId);
        assertLt(afterRemaining, beforeRemaining);
        assertEq(nativeTerminal || afterRemaining == 0, nativeTerminal);
        assertEq(isTerminal, nativeTerminal);
        ghostPendingAssets = afterRemaining;
        ghostReceipts += paid;
        if (!isTerminal) {
            _assertPendingLive();
        } else {
            IAsyncExitLedger.Ticket memory facts = ledger.ticket(ghostTicketId);
            assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
            assertEq(facts.cumulativeTerminalReceipts, ghostReceipts);
            ghostPendingShares = 0;
            ghostPendingAssets = 0;
            ghostPendingBasis = 0;
            ghostTicketId = 0;
            ghostExternalKey = bytes32(0);
            ghostRequestId = 0;
            ghostReceipts = 0;
            _assertGhosts();
        }
    }

    function _assertRawAuthenticated(bytes4 selector, uint256 expected) private view {
        (bool ok, bytes memory data) = address(terminal).staticcall(abi.encodeWithSelector(selector));
        assertTrue(ok);
        assertEq(data.length, 32);
        assertEq(abi.decode(data, (uint256)), expected);
    }

    function _assertGhosts() private view {
        assertEq(terminal.authenticatedInnerShares(), ghostActive);
        assertEq(terminal.totalSupply(), ghostActive);
        assertEq(terminal.balanceOf(address(this)), ghostActive);
        if (ghostTicketId == 0) {
            assertEq(terminal.activeTicketId(), 0);
            assertEq(terminal.activeExternalKey(), bytes32(0));
            assertEq(terminal.activeRequestId(), 0);
            assertEq(terminal.activeRemainingClaim(), 0);
        }
    }

    function _assertPendingLive() private view {
        _assertGhosts();
        assertEq(terminal.activeTicketId(), ghostTicketId);
        assertEq(terminal.activeExternalKey(), ghostExternalKey);
        assertEq(terminal.activeRequestId(), ghostRequestId);
        assertEq(terminal.activeRemainingClaim(), ghostPendingAssets);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ghostTicketId);
        assertEq(facts.beneficiary, address(this));
        assertEq(facts.retiredReceiptUnits, ghostPendingShares);
        assertEq(facts.reservedPrincipalBasis, ghostPendingBasis);
        assertEq(facts.cumulativeTerminalReceipts, ghostReceipts);
        assertEq(facts.realizedYield, 0);
        assertEq(facts.realizedLoss, 0);
        if (ghostReceipts == 0) assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PENDING));
        else assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PARTIALLY_CLAIMED));
    }

    function _assertNoPendingRollback() private view {
        assertEq(venue.balanceOf(address(terminal)), 10e18);
        assertEq(venue.nextRequestId(), 1);
        assertEq(ledger.ticketCount(), 0);
        assertEq(terminal.requestEpoch(), 0);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.activeExternalKey(), bytes32(0));
        assertEq(asset.balanceOf(address(this)), 980e18);
        assertEq(asset.balanceOf(address(terminal)), 3e18);
        assertEq(asset.balanceOf(address(venue)), 20e18);
        _assertGhosts();
    }

    function _assertProgressRollback(uint256 expectedRemaining) private view {
        _assertProgressRollbackWithChild(expectedRemaining, 0);
    }

    function _assertProgressRollbackWithChild(uint256 expectedRemaining, uint256 expectedChildAssets) private view {
        (uint256 nativeRemaining, bool nativeTerminal) = venue.requests(address(terminal), ghostRequestId);
        assertEq(nativeRemaining, expectedRemaining);
        assertFalse(nativeTerminal);
        assertEq(terminal.activeRemainingClaim(), expectedRemaining);
        assertEq(terminal.progressIndex(), 0);
        assertEq(ledger.ticket(ghostTicketId).cumulativeTerminalReceipts, 0);
        assertEq(asset.balanceOf(address(terminal)), expectedChildAssets);
        _assertPendingLive();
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
        uint256 assetToChild = _findTransfer(logs, address(asset), address(venue), address(terminal));
        uint256 receiptRecorded = _findLog(logs, address(ledger), RECEIPT_RECORDED_TOPIC, 0);
        uint256 assetToController = _findTransfer(logs, address(asset), address(terminal), address(this));
        uint256 announced = _findLog(logs, address(terminal), EXIT_PROGRESSED_TOPIC, 0);
        assertLt(assetToChild, receiptRecorded);
        assertLt(receiptRecorded, assetToController);
        if (terminal_) {
            uint256 settled = _findLog(logs, address(ledger), TICKET_SETTLED_TOPIC, 0);
            assertLt(receiptRecorded, settled);
            assertLt(settled, assetToController);
        }
        assertLt(assetToController, announced);
    }

    function _findTransfer(Vm.Log[] memory logs, address emitter, address from, address to)
        private
        pure
        returns (uint256 index)
    {
        bytes32 fromTopic = bytes32(uint256(uint160(from)));
        bytes32 toTopic = bytes32(uint256(uint160(to)));
        for (uint256 i = 0; i < logs.length; ++i) {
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
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length != 0 && logs[i].topics[0] == topic0) {
                if (seen == occurrence) return i;
                ++seen;
            }
        }
        revert("expected log not found");
    }

    function _assertPostDepositTrace(Vm.DebugStep[] memory trace) private view {
        uint256 supplyWrite = type(uint256).max;
        uint256 terminalLog = type(uint256).max;
        for (uint256 i = 0; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal)) continue;
            if (step.opcode == OP_SSTORE && step.stack.length != 0) {
                assertNotEq(step.stack[0], REQUEST_EPOCH_SLOT, "deposit must not write removed mirror slot");
                if (supplyWrite == type(uint256).max && step.stack[0] == TOTAL_SUPPLY_SLOT) supplyWrite = i;
            }
            if (terminalLog == type(uint256).max && step.opcode == OP_LOG3) terminalLog = i;
        }
        assertNotEq(supplyWrite, type(uint256).max, "deposit supply SSTORE observed");
        assertNotEq(terminalLog, type(uint256).max, "deposit terminal LOG3 observed");
        assertLt(supplyWrite, terminalLog, "deposit supply commits before terminal log");
    }

    function _assertPostRequestTrace(Vm.DebugStep[] memory trace) private view {
        uint256 epochWrite = type(uint256).max;
        uint256 supplyWrite = type(uint256).max;
        uint256 transferLog = type(uint256).max;
        uint256 ticketWrite = type(uint256).max;
        uint256 keyWrite = type(uint256).max;
        uint256 requestWrite = type(uint256).max;
        uint256 remainingWrite = type(uint256).max;
        uint256 announcement = type(uint256).max;
        uint256[5] memory directCounts;
        for (uint256 i = 0; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal)) continue;
            if (step.opcode == OP_SSTORE && step.stack.length != 0) {
                uint256 slot = step.stack[0];
                if (slot >= REQUEST_EPOCH_SLOT && slot <= ACTIVE_REMAINING_SLOT) {
                    ++directCounts[slot - REQUEST_EPOCH_SLOT];
                }
                assertNotEq(slot, REMOVED_MIRROR_SHIFTED_PROGRESS_SLOT, "request must use shifted post-edit layout");
                if (epochWrite == type(uint256).max && slot == REQUEST_EPOCH_SLOT) epochWrite = i;
                if (supplyWrite == type(uint256).max && slot == TOTAL_SUPPLY_SLOT) supplyWrite = i;
                if (ticketWrite == type(uint256).max && slot == ACTIVE_TICKET_SLOT) ticketWrite = i;
                if (keyWrite == type(uint256).max && slot == ACTIVE_KEY_SLOT) keyWrite = i;
                if (requestWrite == type(uint256).max && slot == ACTIVE_REQUEST_SLOT) requestWrite = i;
                if (remainingWrite == type(uint256).max && slot == ACTIVE_REMAINING_SLOT) remainingWrite = i;
            }
            if (transferLog == type(uint256).max && step.opcode == OP_LOG3) transferLog = i;
            if (announcement == type(uint256).max && step.opcode == OP_LOG4) announcement = i;
        }

        for (uint256 i = 0; i < directCounts.length; ++i) {
            assertEq(directCounts[i], 1, "one shifted direct write");
        }
        assertNotEq(supplyWrite, type(uint256).max, "request supply SSTORE observed");
        assertNotEq(transferLog, type(uint256).max, "request terminal Transfer observed");
        assertNotEq(announcement, type(uint256).max, "request announcement observed");
        assertLt(epochWrite, supplyWrite, "epoch commits before burn supply");
        assertLt(supplyWrite, transferLog, "burn supply commits before Transfer");
        assertLt(transferLog, ticketWrite, "active ticket commits after burn Transfer");
        assertLt(ticketWrite, keyWrite, "ticket before key");
        assertLt(keyWrite, requestWrite, "key before request id");
        assertLt(requestWrite, remainingWrite, "request id before remaining claim");
        assertLt(remainingWrite, announcement, "active request facts commit before announcement");
    }
}
