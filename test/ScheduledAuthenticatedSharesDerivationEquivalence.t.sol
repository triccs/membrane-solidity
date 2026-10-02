// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IScheduledOneShot4626} from "../contracts/interfaces/IScheduledOneShot4626.sol";
import {IScheduledOneShotVenue} from "../contracts/interfaces/IScheduledOneShotVenue.sol";
import {AsyncExitLedger} from "../contracts/vaults/AsyncExitLedger.sol";
import {ScheduledOneShot4626} from "../contracts/vaults/ScheduledOneShot4626.sol";
import {ScheduledOneShot4626Factory} from "../contracts/vaults/ScheduledOneShot4626Factory.sol";

contract SASDAsset is ERC20 {
    bool public taxed;
    bool public routeTaxed;
    address public taxedFrom;
    address public taxedTo;

    constructor() ERC20("Scheduled derivation asset", "SDA") {}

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

    function _update(address from, address to, uint256 amount) internal override {
        bool shouldTax = taxed || (routeTaxed && from == taxedFrom && to == taxedTo);
        if (shouldTax && from != address(0) && to != address(0) && amount != 0) {
            super._update(from, to, amount - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, amount);
        }
    }
}

/// @dev Deliberately non-1:1: two terminal-asset units mint one venue share.
contract SASDTwoAssetsPerShareVenue is ERC20 {
    struct Snapshot {
        uint8 stage;
        uint256 authenticated;
        uint256 supply;
        uint256 controllerRights;
        uint256 physicalShares;
        uint256 pendingAssets;
    }

    IERC20 public immutable underlying;
    address public terminal;
    bool public callbacksEnabled;
    bool public zeroPayout;
    bool public burnActiveOnClaim;
    bool public mutateChildAssetOnRequest;
    bool public mutateControllerAssetOnRequest;
    bool public directControllerTopUpOnClaim;
    uint8 public requestFault; // 1=malformed, 2=mismatched return, 3=short retire, 4=zero unlock
    uint8 public claimFault; // 1=revert, 2=non-void, 3=partial
    uint8 public statusFault; // 1=revert, 2=short return
    uint256 public shortBy;
    mapping(address => uint256) public unlock;
    mapping(address => uint256) public pending;
    Snapshot[] private _snapshots;

    constructor(IERC20 underlying_) ERC20("Scheduled derivation venue share", "SDVS") {
        underlying = underlying_;
    }

    function configureTerminal(address terminal_) external {
        terminal = terminal_;
    }

    function setCallbacksEnabled(bool value) external {
        callbacksEnabled = value;
    }

    function setFaults(uint8 requestFault_, uint8 claimFault_, uint8 statusFault_) external {
        requestFault = requestFault_;
        claimFault = claimFault_;
        statusFault = statusFault_;
    }

    function setPayout(bool zeroPayout_, uint256 shortBy_) external {
        zeroPayout = zeroPayout_;
        shortBy = shortBy_;
    }

    function setBurnActiveOnClaim(bool value) external {
        burnActiveOnClaim = value;
    }

    function setMutateChildAssetOnRequest(bool value) external {
        mutateChildAssetOnRequest = value;
    }

    function setMutateControllerAssetOnRequest(bool value) external {
        mutateControllerAssetOnRequest = value;
    }

    function setDirectControllerTopUpOnClaim(bool value) external {
        directControllerTopUpOnClaim = value;
    }

    function donateShares(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function confiscateShares(address from, uint256 amount) external {
        _burn(from, amount);
    }

    function distort(address account, uint256 unlockAt, uint256 pendingAssets) external {
        unlock[account] = unlockAt;
        pending[account] = pendingAssets;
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

    function request(uint256 shares) external returns (uint256 pendingAssets) {
        _burn(msg.sender, requestFault == 3 ? shares - 1 : shares);
        pendingAssets = shares * 2;
        unlock[msg.sender] = requestFault == 4 ? 0 : block.timestamp + 1 days;
        pending[msg.sender] = pendingAssets;
        if (mutateChildAssetOnRequest) SASDAsset(address(underlying)).burnForTest(msg.sender, 1);
        if (mutateControllerAssetOnRequest) {
            address controller = IScheduledOneShot4626(msg.sender).controller();
            SASDAsset(address(underlying)).burnForTest(controller, 1);
        }
        _capture(2);
        if (requestFault == 1) {
            assembly ("memory-safe") {
                mstore(0, pendingAssets)
                return(31, 1)
            }
        }
        if (requestFault == 2) return pendingAssets + 1;
    }

    function claim(address receiver) external {
        if (claimFault == 1) revert("claim fault");
        require(block.timestamp >= unlock[msg.sender], "premature");
        uint256 amount = pending[msg.sender];
        if (claimFault == 3) {
            uint256 partialAmount = amount / 2;
            pending[msg.sender] = amount - partialAmount;
            underlying.transfer(receiver, partialAmount);
            _capture(3);
            return;
        }
        unlock[msg.sender] = 0;
        pending[msg.sender] = 0;
        if (burnActiveOnClaim) _burn(msg.sender, balanceOf(msg.sender));
        uint256 payout = zeroPayout ? 0 : amount - shortBy;
        if (payout != 0 && directControllerTopUpOnClaim) {
            address controller = IScheduledOneShot4626(msg.sender).controller();
            underlying.transfer(controller, 1);
            underlying.transfer(receiver, payout - 1);
        } else if (payout != 0) {
            underlying.transfer(receiver, payout);
        }
        _capture(3);
        if (claimFault == 2) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
    }

    function status(address account) external view returns (uint256 unlockAt, uint256 pendingAssets) {
        if (statusFault == 1) revert("status fault");
        if (statusFault == 2) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
        return (unlock[account], pending[account]);
    }

    function _capture(uint8 stage) private {
        if (!callbacksEnabled) return;
        IScheduledOneShot4626 child = IScheduledOneShot4626(terminal);
        address controller = child.controller();
        _snapshots.push(
            Snapshot({
                stage: stage,
                authenticated: child.authenticatedInnerShares(),
                supply: child.totalSupply(),
                controllerRights: child.balanceOf(controller),
                physicalShares: balanceOf(terminal),
                pendingAssets: pending[terminal]
            })
        );
    }
}

contract SASDRawDeployer {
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
            new ScheduledOneShot4626(
                familyId, familyVersion, controller, venue, asset, capabilities, finalityProfileHash
            )
        );
    }
}

/// @dev Different runtime that still answers maxDeposit, so the codehash gate is independently observable.
contract SASDAlternateRuntimeVenue {
    function maxDeposit(address) external pure returns (uint256) {
        return 17e18;
    }
}

/// @notice Post-edit proof that authenticated active rights derive exactly from ERC-20 supply.
/// @dev The active-rights ghost begins at zero and changes only from measured venue-share deltas around
///      successful deposit/request calls. Pending rights are tracked separately from the request delta and
///      ledger beneficiary. Neither ghost is initialized or updated from totalSupply or the derived getter.
contract ScheduledAuthenticatedSharesDerivationEquivalenceTest is Test {
    bytes32 private constant FAMILY_ID = keccak256("scheduled-authenticated-shares-derivation-proof");
    uint64 private constant FAMILY_VERSION = 1;
    address private constant ALICE = address(0xA11CE);
    address private constant KEEPER = address(0xB0B);

    bytes32 private constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    bytes32 private constant DEPOSIT_TOPIC = keccak256("Deposit(address,address,uint256,uint256)");
    bytes32 private constant EXIT_REQUESTED_TOPIC =
        keccak256("ExitRequested(uint256,bytes32,uint256,uint256,uint256,uint256,uint256)");
    bytes32 private constant EXIT_FINALIZED_TOPIC = keccak256("ExitFinalized(uint256,bytes32,address,uint256)");
    bytes32 private constant TICKET_OPENED_TOPIC = keccak256(
        "TicketOpened(uint256,address,bytes32,uint8,address,address,address,address,uint256,uint256,uint256,uint256,uint64)"
    );
    bytes32 private constant RECEIPT_RECORDED_TOPIC = keccak256("TerminalReceiptRecorded(uint256,uint256,uint256)");
    bytes32 private constant TICKET_SETTLED_TOPIC = keccak256("TicketSettled(uint256,uint256,uint256)");
    uint256 private constant TOTAL_SUPPLY_SLOT = 2;
    uint256 private constant REQUEST_EPOCH_SLOT = 5;
    uint256 private constant ACTIVE_TICKET_SLOT = 6;
    uint256 private constant ACTIVE_KEY_SLOT = 7;
    uint256 private constant ACTIVE_UNLOCK_SLOT = 8;
    uint256 private constant ACTIVE_PENDING_SLOT = 9;
    uint256 private constant REMOVED_MIRROR_SHIFTED_PENDING_SLOT = 10;
    uint8 private constant OP_SSTORE = 0x55;
    uint8 private constant OP_LOG3 = 0xa3;
    uint8 private constant OP_LOG4 = 0xa4;

    SASDAsset private asset;
    SASDTwoAssetsPerShareVenue private venue;
    ScheduledOneShot4626Factory private factory;
    ScheduledOneShot4626 private terminal;
    IAsyncExitLedger private ledger;

    uint256 private ghostActive;
    uint256 private ghostPendingShares;
    uint256 private ghostPendingAssets;
    uint256 private ghostPendingBasis;
    uint256 private ghostTicketId;

    function setUp() public {
        asset = new SASDAsset();
        venue = new SASDTwoAssetsPerShareVenue(asset);
        factory = new ScheduledOneShot4626Factory(FAMILY_ID, FAMILY_VERSION);
        terminal = ScheduledOneShot4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        venue.configureTerminal(address(terminal));
        asset.mint(address(this), 1000e18);
        asset.approve(address(terminal), type(uint256).max);
        _assertGhosts();
    }

    function test_RawGetterAbiAndNonOneToOneOperationDeltas() public {
        bytes4 selector = bytes4(keccak256("authenticatedInnerShares()"));
        assertEq(selector, IScheduledOneShot4626.authenticatedInnerShares.selector);
        _assertRawAuthenticated(selector, 0);

        _deposit(20e18);
        assertEq(ghostActive, 10e18, "two assets create one independently measured share");
        _assertRawAuthenticated(selector, 10e18);

        _request(10e18, 19e18);
        assertEq(ghostActive, 0);
        assertEq(ghostPendingShares, 10e18, "pending beneficiary right remains separate");
        assertEq(ghostPendingAssets, 20e18);
        _assertRawAuthenticated(selector, 0);
        _assertGhosts();

        vm.warp(venue.unlock(address(terminal)));
        _finalize();
        _assertRawAuthenticated(selector, 0);

        _deposit(8e18);
        _assertRawAuthenticated(selector, 4e18);
        _request(4e18, 7e18);
        _assertRawAuthenticated(selector, 0);
        vm.warp(venue.unlock(address(terminal)));
        _finalize();
        _assertRawAuthenticated(selector, 0);
    }

    function test_ControllerOnlyRightsDonationsAndNontransferability() public {
        _deposit(40e18);
        asset.mint(address(terminal), 7e18);
        venue.donateShares(address(terminal), 9e18);
        _assertGhosts();
        assertEq(venue.balanceOf(address(terminal)), 29e18, "physical donation is outside active rights");
        _deposit(4e18);
        assertEq(ghostActive, 22e18, "later deposit counts only its two-share operation delta");
        assertEq(venue.balanceOf(address(terminal)), 31e18, "donated surplus remains physically separate");

        asset.mint(ALICE, 4e18);
        vm.startPrank(ALICE);
        asset.approve(address(terminal), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.UnauthorizedController.selector, ALICE));
        terminal.deposit(4e18, ALICE);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.UnauthorizedController.selector, ALICE));
        terminal.requestExit(1e18, 1e18);
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.InvalidReceiver.selector, ALICE));
        terminal.deposit(4e18, ALICE);
        vm.expectRevert(ScheduledOneShot4626.SharesNotTransferable.selector);
        terminal.transfer(ALICE, 1);
        vm.expectRevert(ScheduledOneShot4626.SharesNotTransferable.selector);
        terminal.approve(ALICE, 1);
        _request(10e18, 20e18);
        assertEq(ghostActive, 12e18, "donated physical shares never enter active rights");
        assertEq(venue.balanceOf(address(terminal)), 21e18);
        _assertGhosts();
    }

    function test_CallbackSnapshotsAndExactCrossContractEventOrder() public {
        venue.setCallbacksEnabled(true);

        vm.recordLogs();
        _deposit(20e18);
        Vm.Log[] memory depositLogs = vm.getRecordedLogs();
        _assertDepositOrder(depositLogs);
        SASDTwoAssetsPerShareVenue.Snapshot memory snap = venue.snapshotAt(0);
        assertEq(snap.stage, 1);
        assertEq(snap.authenticated, 0, "derived authenticated value remains old during venue callback");
        assertEq(snap.supply, 0, "supply remains old during venue callback");
        assertEq(snap.physicalShares, 10e18, "venue delta is already measurable");

        venue.resetSnapshots();
        vm.recordLogs();
        _request(10e18, 19e18);
        Vm.Log[] memory requestLogs = vm.getRecordedLogs();
        _assertRequestOrder(requestLogs);
        snap = venue.snapshotAt(0);
        assertEq(snap.stage, 2);
        assertEq(snap.authenticated, 10e18, "derived authenticated value remains old during request callback");
        assertEq(snap.supply, 10e18, "supply remains old during request callback");
        assertEq(snap.physicalShares, 0);
        assertEq(snap.pendingAssets, 20e18);

        venue.resetSnapshots();
        vm.warp(venue.unlock(address(terminal)));
        vm.recordLogs();
        _finalize();
        Vm.Log[] memory finalLogs = vm.getRecordedLogs();
        _assertFinalizeOrder(finalLogs, true);
        snap = venue.snapshotAt(0);
        assertEq(snap.stage, 3);
        assertEq(snap.authenticated, 0, "finalization never changes derived active rights");
        assertEq(snap.supply, 0, "finalization never changes active supply");
        assertEq(snap.pendingAssets, 0, "venue is terminal before ledger settlement");
    }

    function test_TraceDerivedSupplyAndShiftedRequestCommitOrder() public {
        if (!vm.envOr("SCHEDULED_AUTH_ORDER_TRACE", false)) return;

        vm.startDebugTraceRecording();
        _deposit(20e18);
        Vm.DebugStep[] memory depositTrace = vm.stopAndReturnDebugTraceRecording();
        _assertPostDepositTrace(depositTrace);

        vm.startDebugTraceRecording();
        _request(10e18, 20e18);
        Vm.DebugStep[] memory requestTrace = vm.stopAndReturnDebugTraceRecording();
        _assertPostRequestTrace(requestTrace);
    }

    function test_RuntimeMutationClosesViewsAndEveryActionBoundary() public {
        bytes memory runtime = address(venue).code;
        bytes32 expectedCodehash = terminal.venueRuntimeCodehash();

        SASDAlternateRuntimeVenue alternate = new SASDAlternateRuntimeVenue();
        bytes memory alternateRuntime = address(alternate).code;

        vm.etch(address(venue), alternateRuntime);
        bytes32 mutatedCodehash = address(venue).codehash;
        assertNotEq(mutatedCodehash, expectedCodehash);
        assertEq(terminal.maxDeposit(address(this)), 0);
        vm.expectRevert(ScheduledOneShot4626.AuthenticatedValueUnavailable.selector);
        terminal.totalAssets();
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.VenueRuntimeChanged.selector, expectedCodehash, mutatedCodehash)
        );
        terminal.deposit(20e18, address(this));

        vm.etch(address(venue), runtime);
        _deposit(20e18);
        vm.etch(address(venue), alternateRuntime);
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.VenueRuntimeChanged.selector, expectedCodehash, mutatedCodehash)
        );
        terminal.requestExit(10e18, 20e18);

        vm.etch(address(venue), runtime);
        _request(10e18, 20e18);
        vm.warp(venue.unlock(address(terminal)));
        vm.etch(address(venue), alternateRuntime);
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.VenueRuntimeChanged.selector, expectedCodehash, mutatedCodehash)
        );
        terminal.finalizeExit();

        vm.etch(address(venue), runtime);
        _assertPendingLive();
        _finalize();
    }

    function test_RequestAndFinalizeFaultsRollbackActiveAndPendingGhosts() public {
        _deposit(20e18);
        asset.mint(address(terminal), 3e18);

        venue.setFaults(1, 0, 0);
        vm.expectRevert();
        terminal.requestExit(10e18, 20e18);
        _assertNoPendingRollback();
        venue.setFaults(2, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.NativeRequestMismatch.selector, 20e18 + 1, 20e18));
        terminal.requestExit(10e18, 20e18);
        _assertNoPendingRollback();
        venue.setFaults(3, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.InvalidInnerShareDelta.selector, 10e18, 10e18 - 1));
        terminal.requestExit(10e18, 20e18);
        _assertNoPendingRollback();
        venue.setFaults(4, 0, 0);
        vm.expectRevert(ScheduledOneShot4626.NativeRequestNotOpened.selector);
        terminal.requestExit(10e18, 20e18);
        _assertNoPendingRollback();
        venue.setFaults(0, 0, 0);
        venue.setMutateChildAssetOnRequest(true);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.InvalidTerminalAssetDelta.selector, 0, 1));
        terminal.requestExit(10e18, 20e18);
        _assertNoPendingRollback();
        venue.setMutateChildAssetOnRequest(false);
        venue.setMutateControllerAssetOnRequest(true);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.InvalidTerminalAssetDelta.selector, 0, 1));
        terminal.requestExit(10e18, 20e18);
        _assertNoPendingRollback();
        venue.setMutateControllerAssetOnRequest(false);

        _request(10e18, 20e18);
        vm.warp(venue.unlock(address(terminal)));
        venue.setFaults(0, 1, 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.ExternalCallFailed.selector, IScheduledOneShotVenue.claim.selector
            )
        );
        terminal.finalizeExit();
        _assertPendingLive();
        venue.setFaults(0, 2, 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.MalformedReturn.selector, IScheduledOneShotVenue.claim.selector, 32
            )
        );
        terminal.finalizeExit();
        _assertPendingLive();
        venue.setFaults(0, 3, 0);
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.NativeRequestNotTerminal.selector, block.timestamp, 10e18)
        );
        terminal.finalizeExit();
        _assertPendingLive();
        venue.setFaults(0, 0, 2);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.MalformedReturn.selector, IScheduledOneShotVenue.status.selector, 32
            )
        );
        terminal.finalizeExit();
        _assertPendingLive();
        venue.setFaults(0, 0, 0);
        asset.setTaxed(true);
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.InvalidTerminalAssetDelta.selector, 20e18 - 1, 20e18 - 2)
        );
        terminal.finalizeExit();
        asset.setTaxed(false);
        _assertPendingLive();
    }

    function test_InnerExactSendRejectsAggregateOffsetTax() public {
        _deposit(20e18);
        _request(10e18, 20e18);
        vm.warp(venue.unlock(address(terminal)));
        venue.setDirectControllerTopUpOnClaim(true);
        asset.setTaxRoute(address(terminal), address(this), true);

        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.InvalidTerminalAssetDelta.selector, 20e18 - 1, 20e18 - 2)
        );
        terminal.finalizeExit();
        _assertPendingLive();

        asset.setTaxRoute(address(terminal), address(this), false);
        venue.setDirectControllerTopUpOnClaim(false);
        _finalize();
    }

    function test_PhysicalActiveLossCannotEraseOrBlockPendingRecovery() public {
        _deposit(40e18);
        _request(10e18, 20e18);
        venue.confiscateShares(address(terminal), 10e18);
        assertEq(ghostActive, 10e18);
        assertEq(venue.balanceOf(address(terminal)), 0, "active physical backing is lost");
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.InsufficientAuthenticatedBacking.selector, 0, 10e18)
        );
        terminal.totalAssets();

        vm.warp(venue.unlock(address(terminal)));
        vm.recordLogs();
        _finalizeAs(KEEPER);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 finalized = _findLog(logs, address(terminal), EXIT_FINALIZED_TOPIC, 0);
        assertEq(address(uint160(uint256(logs[finalized].topics[3]))), KEEPER, "event attributes the keeper caller");
        assertEq(asset.balanceOf(KEEPER), 0, "permissionless finalizer cannot redirect receipt");
        assertEq(ghostActive, 10e18, "separate active rights survive pending recovery");
        _assertGhosts();
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.InsufficientAuthenticatedBacking.selector, 0, 10e18)
        );
        terminal.requestExit(1e18, 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.InsufficientAuthenticatedBacking.selector, 0, 10e18)
        );
        terminal.deposit(2e18, address(this));
    }

    function test_ZeroAndShortTerminalReceiptsRetirePendingAndClassifyBasisLoss() public {
        _deposit(40e18);
        _request(10e18, 20e18);
        vm.warp(venue.unlock(address(terminal)));
        venue.setPayout(true, 0);
        vm.recordLogs();
        uint256 receipt = _finalize();
        _assertFinalizeOrder(vm.getRecordedLogs(), false);
        assertEq(receipt, 0);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(facts.realizedLoss, 20e18);

        venue.setPayout(false, 3e18);
        _request(10e18, 20e18);
        vm.warp(venue.unlock(address(terminal)));
        receipt = _finalize();
        assertEq(receipt, 17e18);
        facts = ledger.ticket(2);
        assertEq(facts.realizedLoss, 3e18);
        assertEq(ghostPendingShares, 0);
        _assertGhosts();
    }

    function test_StatusFinalityAndActiveShareMutationRollBackExactly() public {
        _deposit(40e18);
        _request(10e18, 20e18);
        vm.warp(venue.unlock(address(terminal)));

        venue.distort(address(terminal), block.timestamp, 19e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.NativeRequestChanged.selector, block.timestamp, block.timestamp, 20e18, 19e18
            )
        );
        terminal.finalizeExit();
        venue.distort(address(terminal), block.timestamp, 20e18);
        venue.setBurnActiveOnClaim(true);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.InvalidInnerShareDelta.selector, 10e18, 0));
        terminal.finalizeExit();
        venue.setBurnActiveOnClaim(false);
        _assertPendingLive();
        _finalize();
        vm.expectRevert(ScheduledOneShot4626.NoActiveRequest.selector);
        terminal.finalizeExit();
    }

    function test_UniqueRequestProvenanceFactoryFactsAndCancellationAbsence() public {
        _deposit(40e18);
        (uint256 firstTicket, bytes32 firstKey) = _request(10e18, 20e18);
        vm.warp(venue.unlock(address(terminal)));
        _finalize();
        (uint256 secondTicket, bytes32 secondKey) = _request(10e18, 20e18);
        assertEq(firstTicket, 1);
        assertEq(secondTicket, 2);
        assertNotEq(firstKey, secondKey);
        assertTrue(ledger.externalKeyUsed(address(venue), firstKey));
        assertTrue(ledger.externalKeyUsed(address(venue), secondKey));

        IAsyncExitLedger.Ticket memory facts = ledger.ticket(secondTicket);
        assertEq(facts.beneficiary, address(this));
        assertEq(facts.retiredReceiptUnits, 10e18);
        assertEq(facts.capabilities & 0x04, 0, "scheduled family deliberately has no cancellation capability");
        vm.expectRevert(abi.encodeWithSelector(bytes4(keccak256("NotVault(address)")), address(this)));
        ledger.cancel(secondTicket, 10e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                AsyncExitLedger.CapabilityNotEnabled.selector, secondTicket, IAsyncExitLedger.Capability.CANCELLABLE
            )
        );
        vm.prank(address(terminal));
        ledger.cancel(secondTicket, 10e18);

        SASDTwoAssetsPerShareVenue secondVenue = new SASDTwoAssetsPerShareVenue(asset);
        address predicted = factory.predictTerminal(address(this), address(secondVenue), address(asset));
        address child = factory.createTerminal(address(this), address(secondVenue), address(asset));
        assertEq(child, predicted, "direct CREATE2 prediction is canonical");
        assertTrue(factory.isFactoryTerminal(child));
        assertEq(factory.terminalRuntimeCodehash(child), child.codehash);

        ScheduledOneShot4626Factory foreign = new ScheduledOneShot4626Factory(FAMILY_ID, FAMILY_VERSION);
        address foreignChild = foreign.createTerminal(address(this), address(venue), address(asset));
        SASDRawDeployer raw = new SASDRawDeployer();
        address lookalike = raw.deploy(
            FAMILY_ID,
            FAMILY_VERSION,
            address(this),
            address(venue),
            address(asset),
            factory.capabilities(),
            factory.finalityProfileHash()
        );
        assertFalse(factory.isFactoryTerminal(foreignChild));
        assertFalse(factory.isFactoryTerminal(lookalike));
    }

    function _deposit(uint256 assets) private returns (uint256 shares) {
        uint256 beforeShares = venue.balanceOf(address(terminal));
        shares = terminal.deposit(assets, address(this));
        uint256 afterShares = venue.balanceOf(address(terminal));
        uint256 measured = afterShares - beforeShares;
        assertEq(shares, measured, "return agrees with independent venue delta");
        ghostActive += measured;
        _assertGhosts();
    }

    function _request(uint256 shares, uint256 basis) private returns (uint256 ticketId, bytes32 key) {
        uint256 beforeShares = venue.balanceOf(address(terminal));
        (ticketId, key) = terminal.requestExit(shares, basis);
        uint256 afterShares = venue.balanceOf(address(terminal));
        uint256 measured = beforeShares - afterShares;
        assertEq(measured, shares, "request retires the independently measured venue delta");
        ghostActive -= measured;
        ghostPendingShares = measured;
        ghostPendingAssets = venue.pending(address(terminal));
        ghostPendingBasis = basis;
        ghostTicketId = ticketId;
        _assertGhosts();
    }

    function _finalize() private returns (uint256 receipt) {
        return _finalizeAs(address(this));
    }

    function _finalizeAs(address caller) private returns (uint256 receipt) {
        uint256 controllerBefore = asset.balanceOf(address(this));
        vm.prank(caller);
        (uint256 ticketId, uint256 returned) = terminal.finalizeExit();
        receipt = asset.balanceOf(address(this)) - controllerBefore;
        assertEq(returned, receipt, "return agrees with independently measured controller receipt");
        assertEq(ticketId, ghostTicketId);
        ghostPendingShares = 0;
        ghostPendingAssets = 0;
        ghostPendingBasis = 0;
        ghostTicketId = 0;
        _assertGhosts();
    }

    function _assertGhosts() private view {
        assertEq(terminal.authenticatedInnerShares(), ghostActive, "derived getter equals independent active ghost");
        assertEq(terminal.totalSupply(), ghostActive, "supply equals independent active ghost");
        assertEq(terminal.balanceOf(address(this)), ghostActive, "controller owns every active right");
        if (ghostTicketId == 0) {
            assertEq(terminal.activeTicketId(), 0);
            assertEq(ghostPendingShares, 0);
            assertEq(ghostPendingBasis, 0);
        } else {
            assertEq(terminal.activeTicketId(), ghostTicketId);
            IAsyncExitLedger.Ticket memory facts = ledger.ticket(ghostTicketId);
            assertEq(facts.beneficiary, address(this));
            assertEq(facts.retiredReceiptUnits, ghostPendingShares);
            assertEq(facts.reservedPrincipalBasis, ghostPendingBasis);
            assertEq(venue.pending(address(terminal)), ghostPendingAssets);
        }
    }

    function _assertRawAuthenticated(bytes4 selector, uint256 expected) private view {
        (bool ok, bytes memory data) = address(terminal).staticcall(abi.encodeWithSelector(selector));
        assertTrue(ok);
        assertEq(data.length, 32);
        assertEq(abi.decode(data, (uint256)), expected);
    }

    function _assertNoPendingRollback() private view {
        assertEq(venue.pending(address(terminal)), 0);
        assertEq(venue.unlock(address(terminal)), 0);
        assertEq(venue.balanceOf(address(terminal)), 10e18);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.activeExternalKey(), bytes32(0));
        assertEq(terminal.requestEpoch(), 0);
        assertEq(ledger.ticketCount(), 0);
        assertEq(asset.balanceOf(address(this)), 980e18);
        assertEq(asset.balanceOf(address(terminal)), 3e18);
        assertEq(asset.balanceOf(address(venue)), 20e18);
        _assertGhosts();
    }

    function _assertPendingLive() private view {
        assertEq(terminal.activeTicketId(), ghostTicketId);
        assertEq(ledger.ticketCount(), ghostTicketId);
        assertEq(venue.pending(address(terminal)), ghostPendingAssets);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ghostTicketId);
        assertEq(terminal.activeExternalKey(), facts.externalKey);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PENDING));
        _assertGhosts();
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

    function _assertFinalizeOrder(Vm.Log[] memory logs, bool hasReceipt) private view {
        uint256 settled = _findLog(logs, address(ledger), TICKET_SETTLED_TOPIC, 0);
        uint256 announced = _findLog(logs, address(terminal), EXIT_FINALIZED_TOPIC, 0);
        if (hasReceipt) {
            uint256 assetToChild = _findTransfer(logs, address(asset), address(venue), address(terminal));
            uint256 assetToController = _findTransfer(logs, address(asset), address(terminal), address(this));
            uint256 receiptRecorded = _findLog(logs, address(ledger), RECEIPT_RECORDED_TOPIC, 0);
            assertLt(assetToChild, assetToController);
            assertLt(assetToController, receiptRecorded);
            assertLt(assetToChild, receiptRecorded);
            assertLt(receiptRecorded, settled);
        }
        assertLt(settled, announced);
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
        uint256 firstTerminalLog = type(uint256).max;
        for (uint256 i = 0; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal)) continue;
            if (step.opcode == OP_SSTORE && step.stack.length != 0) {
                assertNotEq(step.stack[0], REQUEST_EPOCH_SLOT, "deposit must not write removed mirror slot");
                if (supplyWrite == type(uint256).max && step.stack[0] == TOTAL_SUPPLY_SLOT) supplyWrite = i;
            }
            if (firstTerminalLog == type(uint256).max && step.opcode == OP_LOG3) firstTerminalLog = i;
        }
        assertNotEq(supplyWrite, type(uint256).max, "deposit supply SSTORE observed");
        assertNotEq(firstTerminalLog, type(uint256).max, "deposit terminal LOG3 observed");
        assertLt(supplyWrite, firstTerminalLog, "deposit supply commits before terminal log");
    }

    function _assertPostRequestTrace(Vm.DebugStep[] memory trace) private view {
        uint256 epochWrite = type(uint256).max;
        uint256 supplyWrite = type(uint256).max;
        uint256 transferLog = type(uint256).max;
        uint256 ticketWrite = type(uint256).max;
        uint256 keyWrite = type(uint256).max;
        uint256 unlockWrite = type(uint256).max;
        uint256 pendingWrite = type(uint256).max;
        uint256 announcementLog = type(uint256).max;
        uint256[5] memory directCounts;

        for (uint256 i = 0; i < trace.length; ++i) {
            Vm.DebugStep memory step = trace[i];
            if (step.contractAddr != address(terminal)) continue;
            if (step.opcode == OP_SSTORE && step.stack.length != 0) {
                uint256 slot = step.stack[0];
                if (slot >= REQUEST_EPOCH_SLOT && slot <= ACTIVE_PENDING_SLOT) {
                    ++directCounts[slot - REQUEST_EPOCH_SLOT];
                }
                assertNotEq(slot, REMOVED_MIRROR_SHIFTED_PENDING_SLOT, "request must use shifted post-edit layout");
                if (epochWrite == type(uint256).max && slot == REQUEST_EPOCH_SLOT) epochWrite = i;
                if (supplyWrite == type(uint256).max && slot == TOTAL_SUPPLY_SLOT) supplyWrite = i;
                if (ticketWrite == type(uint256).max && slot == ACTIVE_TICKET_SLOT) ticketWrite = i;
                if (keyWrite == type(uint256).max && slot == ACTIVE_KEY_SLOT) keyWrite = i;
                if (unlockWrite == type(uint256).max && slot == ACTIVE_UNLOCK_SLOT) unlockWrite = i;
                if (pendingWrite == type(uint256).max && slot == ACTIVE_PENDING_SLOT) pendingWrite = i;
            }
            if (transferLog == type(uint256).max && step.opcode == OP_LOG3) transferLog = i;
            if (announcementLog == type(uint256).max && step.opcode == OP_LOG4) announcementLog = i;
        }

        for (uint256 i = 0; i < directCounts.length; ++i) {
            assertEq(directCounts[i], 1, "one shifted direct write");
        }
        assertNotEq(supplyWrite, type(uint256).max, "request supply SSTORE observed");
        assertNotEq(transferLog, type(uint256).max, "request terminal Transfer observed");
        assertNotEq(announcementLog, type(uint256).max, "request announcement observed");
        assertLt(epochWrite, supplyWrite, "epoch commits before burn supply");
        assertLt(supplyWrite, transferLog, "burn supply commits before Transfer");
        assertLt(transferLog, ticketWrite, "active ticket commits after burn Transfer");
        assertLt(ticketWrite, keyWrite, "ticket before key");
        assertLt(keyWrite, unlockWrite, "key before unlock");
        assertLt(unlockWrite, pendingWrite, "unlock before pending assets");
        assertLt(pendingWrite, announcementLog, "active request facts commit before announcement");
    }
}
