// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {ICancellableStreaming4626} from "../contracts/interfaces/ICancellableStreaming4626.sol";
import {ICancellableStreamingVenue} from "../contracts/interfaces/ICancellableStreamingVenue.sol";
import {CancellableStreaming4626} from "../contracts/vaults/CancellableStreaming4626.sol";
import {
    CancellableStreaming4626Factory,
    CancellableStreaming4626InitCodeStore
} from "../contracts/vaults/CancellableStreaming4626Factory.sol";

contract CSToken is ERC20 {
    bool public taxed;
    address public reentryTarget;
    bool public reentryBlocked;

    constructor() ERC20("Cancellable Asset", "CANCEL") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setTaxed(bool value) external {
        taxed = value;
    }

    function setReentryTarget(address target) external {
        reentryTarget = target;
        reentryBlocked = false;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (taxed && from != address(0) && to != address(0) && value != 0) {
            super._update(from, to, value - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, value);
        }
        if (reentryTarget != address(0) && from != address(0) && to == reentryTarget) {
            address target = reentryTarget;
            reentryTarget = address(0);
            (bool ok,) = target.call(abi.encodeCall(CancellableStreaming4626.progressExit, ()));
            reentryBlocked = !ok;
        }
    }
}

contract CSVenue is ERC4626, ICancellableStreamingVenue {
    struct RequestState {
        uint256 remaining;
        State state;
    }

    mapping(address account => mapping(uint256 requestId => RequestState)) public requests;
    uint256 public nextRequestId = 1;
    uint256 public reservedUnderlying;
    uint256 public claimStep;
    uint256 public claimPayoutOverride;
    uint8 public requestFault;
    uint8 public claimFault;
    uint8 public cancelFault;
    uint8 public statusFault;
    uint8 public postClaimStatusFault;
    uint8 public postCancelStatusFault;
    uint8 public claimStateMutation;
    uint8 public cancelMutation;
    bool public claimMutatesShares;
    bool public zeroClaimPayout;
    bool public noClaimProgress;
    bool public attemptReentry;
    bool public reentryBlocked;
    bool public balanceFault;

    constructor(IERC20 asset_) ERC20("Cancellable Venue", "CSV") ERC4626(asset_) {}

    function request(uint256 shares) external returns (uint256 requestId) {
        if (attemptReentry) _attemptReentry();
        if (requestFault == 1) revert("request");
        if (requestFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        requestId = nextRequestId++;
        uint256 burnAmount = requestFault == 5 ? shares - 1 : shares;
        _burn(msg.sender, burnAmount);
        reservedUnderlying += shares;
        RequestState storage value = requests[msg.sender][requestId];
        value.remaining = requestFault == 6 ? shares - 1 : shares;
        value.state = requestFault == 7 ? State.SETTLED : State.ACTIVE;
        if (requestFault == 8) IERC20(asset()).transfer(msg.sender, 1);
        if (requestFault == 3) {
            assembly ("memory-safe") {
                mstore8(0, 1)
                return(0, 1)
            }
        }
        if (requestFault == 4) {
            assembly ("memory-safe") {
                return(0, 4096)
            }
        }
    }

    function claim(uint256 requestId, address receiver) external {
        if (attemptReentry) _attemptReentry();
        if (claimFault == 1) revert("claim");
        if (claimFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        RequestState storage value = requests[msg.sender][requestId];
        require(value.state == State.ACTIVE, "inactive");
        uint256 amount = claimStep == 0 || claimStep > value.remaining ? value.remaining : claimStep;
        if (!noClaimProgress) {
            value.remaining -= amount;
            reservedUnderlying -= amount;
            if (value.remaining == 0) value.state = State.SETTLED;
        }
        if (claimMutatesShares) _burn(msg.sender, balanceOf(msg.sender));
        if (claimStateMutation == 1) value.state = State.CANCELLED;
        if (claimStateMutation == 2) value.state = State.SETTLED;
        uint256 payout = zeroClaimPayout ? 0 : claimPayoutOverride == 0 ? amount : claimPayoutOverride;
        if (payout != 0) IERC20(asset()).transfer(receiver, payout);
        if (postClaimStatusFault != 0) statusFault = postClaimStatusFault;
        if (claimFault == 3) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
        if (claimFault == 4) {
            assembly ("memory-safe") {
                return(0, 4096)
            }
        }
    }

    function cancel(uint256 requestId) external {
        if (attemptReentry) _attemptReentry();
        if (cancelFault == 1) revert("cancel");
        if (cancelFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        RequestState storage value = requests[msg.sender][requestId];
        require(value.state == State.ACTIVE, "inactive");
        uint256 remaining = value.remaining;
        uint256 returned = remaining;
        if (cancelMutation == 1) returned = remaining - 1;
        if (cancelMutation == 2) returned = remaining + 1;
        if (cancelMutation == 3) returned = 0;
        if (cancelMutation == 8) _burn(msg.sender, balanceOf(msg.sender));
        if (returned != 0) _mint(msg.sender, returned);
        reservedUnderlying -= remaining;
        value.remaining = cancelMutation == 6 ? 1 : 0;
        if (cancelMutation == 4) value.state = State.ACTIVE;
        else if (cancelMutation == 5) value.state = State.SETTLED;
        else value.state = State.CANCELLED;
        if (cancelMutation == 7) IERC20(asset()).transfer(msg.sender, 1);
        if (postCancelStatusFault != 0) statusFault = postCancelStatusFault;
        if (cancelFault == 3) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
        if (cancelFault == 4) {
            assembly ("memory-safe") {
                return(0, 4096)
            }
        }
    }

    function status(address account, uint256 requestId)
        external
        view
        returns (uint256 remainingReceiptUnits, State state)
    {
        if (statusFault == 1) revert("status");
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
        if (statusFault == 5) {
            assembly ("memory-safe") {
                return(0, 4096)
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

    function configurePostStatusFaults(uint8 claim_, uint8 cancel_) external {
        postClaimStatusFault = claim_;
        postCancelStatusFault = cancel_;
    }

    function configureFaults(uint8 request_, uint8 claim_, uint8 cancel_, uint8 status_) external {
        requestFault = request_;
        claimFault = claim_;
        cancelFault = cancel_;
        statusFault = status_;
    }

    function setCancelMutation(uint8 value) external {
        cancelMutation = value;
    }

    function setClaimMutatesShares(bool value) external {
        claimMutatesShares = value;
    }

    function setClaimStateMutation(uint8 value) external {
        claimStateMutation = value;
    }

    function setNoClaimProgress(bool value) external {
        noClaimProgress = value;
    }

    function setAttemptReentry(bool value) external {
        attemptReentry = value;
    }

    function setBalanceFault(bool value) external {
        balanceFault = value;
    }

    function setNextRequestId(uint256 value) external {
        nextRequestId = value;
    }

    function distort(address account, uint256 requestId, uint256 remaining, State state) external {
        requests[account][requestId] = RequestState({remaining: remaining, state: state});
    }

    function donateShares(address account, uint256 shares) external {
        _mint(account, shares);
    }

    function confiscateShares(address account, uint256 shares) external {
        _burn(account, shares);
    }

    function balanceOf(address account) public view override(ERC20, IERC20) returns (uint256) {
        if (balanceFault) revert("balance");
        return super.balanceOf(account);
    }

    function totalAssets() public view override returns (uint256) {
        return IERC20(asset()).balanceOf(address(this)) - reservedUnderlying;
    }

    function _attemptReentry() private {
        (bool ok,) = msg.sender.call(abi.encodeCall(CancellableStreaming4626.progressExit, ()));
        reentryBlocked = !ok;
    }
}

contract CSRawDeployer {
    function deploy(
        bytes32 familyId,
        uint64 familyVersion,
        address controller,
        address venue,
        address terminalAsset,
        uint8 capabilities,
        bytes32 finalityProfileHash
    ) external returns (address) {
        return address(
            new CancellableStreaming4626(
                familyId, familyVersion, controller, venue, terminalAsset, capabilities, finalityProfileHash
            )
        );
    }
}

contract CancellableStreaming4626FamilyTest is Test {
    bytes32 internal constant FAMILY_ID = keccak256("cancellable-streaming-test");
    uint64 internal constant FAMILY_VERSION = 1;
    address internal constant ALICE = address(0xA11CE);
    address internal constant KEEPER = address(0xB0B);
    uint256 internal constant REQUEST_GAS_CEILING = 550_000;
    uint256 internal constant PROGRESS_GAS_CEILING = 350_000;
    uint256 internal constant CANCEL_GAS_CEILING = 350_000;

    CSToken internal asset;
    CSVenue internal venue;
    CancellableStreaming4626Factory internal factory;
    CancellableStreaming4626 internal terminal;
    IAsyncExitLedger internal ledger;

    function setUp() public {
        asset = new CSToken();
        venue = new CSVenue(asset);
        factory = _newFactory(FAMILY_ID, FAMILY_VERSION);
        terminal = CancellableStreaming4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        asset.mint(address(this), 2000e18);
        asset.approve(address(terminal), type(uint256).max);
        _deposit(100e18);
    }

    function test_ProvenancePredictionLookalikesAndVerifiedStores() public {
        CSVenue secondVenue = new CSVenue(asset);
        address predicted = factory.predictTerminal(address(this), address(secondVenue), address(asset));
        address child = factory.createTerminal(address(this), address(secondVenue), address(asset));
        bytes32 configHash = factory.configurationHash(address(this), address(secondVenue), address(asset));
        assertEq(child, predicted);
        assertEq(factory.terminalFor(configHash), child);
        assertEq(factory.terminalRuntimeCodehash(child), child.codehash);
        assertTrue(factory.isFactoryTerminal(child));
        assertEq(factory.childCreationCodeLength(), type(CancellableStreaming4626).creationCode.length);
        assertEq(factory.childCreationCodeHash(), keccak256(type(CancellableStreaming4626).creationCode));
        assertEq(uint8(factory.initCodeStore().code[0]), 0);
        assertEq(uint8(factory.initCodeStoreTail().code[0]), 0);

        CancellableStreaming4626Factory foreign = _newFactory(FAMILY_ID, FAMILY_VERSION);
        address foreignChild = foreign.createTerminal(address(this), address(venue), address(asset));
        CSRawDeployer raw = new CSRawDeployer();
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
        vm.expectRevert(
            abi.encodeWithSelector(CancellableStreaming4626Factory.TerminalAlreadyExists.selector, configHash, child)
        );
        factory.createTerminal(address(this), address(secondVenue), address(asset));

        CSVenue thirdVenue = new CSVenue(asset);
        vm.etch(factory.initCodeStore(), hex"00");
        vm.expectPartialRevert(CancellableStreaming4626Factory.InvalidInitCodeStore.selector);
        factory.predictTerminal(address(this), address(thirdVenue), address(asset));
    }

    function test_ExactAbiStateEnumProfileAndCapabilities() public view {
        assertEq(ICancellableStreamingVenue.request.selector, bytes4(keccak256("request(uint256)")));
        assertEq(ICancellableStreamingVenue.claim.selector, bytes4(keccak256("claim(uint256,address)")));
        assertEq(ICancellableStreamingVenue.cancel.selector, bytes4(keccak256("cancel(uint256)")));
        assertEq(ICancellableStreamingVenue.status.selector, bytes4(keccak256("status(address,uint256)")));
        assertEq(uint8(ICancellableStreamingVenue.State.NONE), 0);
        assertEq(uint8(ICancellableStreamingVenue.State.ACTIVE), 1);
        assertEq(uint8(ICancellableStreamingVenue.State.SETTLED), 2);
        assertEq(uint8(ICancellableStreamingVenue.State.CANCELLED), 3);
        assertEq(terminal.capabilities(), 0x05);
        assertEq(terminal.intermediateAsset(), address(0));
        assertEq(terminal.bridgeAsset(), address(0));
        assertEq(ledger.vault(), address(terminal));
        assertTrue(terminal.conforms(terminal.binding()));
    }

    function test_ControllerOnlyDepositRequestCancelAndThirdPartyCannotCancelNativeRequest() public {
        vm.startPrank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(CancellableStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.deposit(1, ALICE);
        vm.expectRevert(abi.encodeWithSelector(CancellableStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.requestExit(1, 1);
        vm.expectRevert(abi.encodeWithSelector(CancellableStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.cancelExit();
        vm.stopPrank();

        terminal.requestExit(20e18, 20e18);
        vm.prank(ALICE);
        vm.expectRevert(bytes("inactive"));
        venue.cancel(1);
        (uint256 remaining, ICancellableStreamingVenue.State state) = venue.requests(address(terminal), 1);
        assertEq(remaining, 20e18);
        assertEq(uint8(state), uint8(ICancellableStreamingVenue.State.ACTIVE));
    }

    function test_RequestReplayOneLiveAndPermanentIds() public {
        (uint256 firstTicket,, uint256 firstRequest) = terminal.requestExit(20e18, 20e18);
        vm.expectRevert(abi.encodeWithSelector(CancellableStreaming4626.ActiveRequest.selector, firstTicket));
        terminal.requestExit(1, 1);
        terminal.cancelExit();
        assertTrue(terminal.nativeRequestUsed(firstRequest));
        _deposit(20e18);
        venue.setNextRequestId(firstRequest);
        vm.expectRevert(
            abi.encodeWithSelector(CancellableStreaming4626.NativeRequestAlreadyUsed.selector, firstRequest)
        );
        terminal.requestExit(10e18, 10e18);
        venue.setNextRequestId(2);
        (uint256 secondTicket,, uint256 secondRequest) = terminal.requestExit(10e18, 10e18);
        assertEq(secondTicket, firstTicket + 1);
        assertEq(secondRequest, 2);
    }

    function test_PartialClaimsThenExactRemainingShareReturn() public {
        uint256 controllerAssets = asset.balanceOf(address(this));
        terminal.requestExit(60e18, 55e18);
        venue.configureClaim(20e18, 0);
        vm.prank(KEEPER);
        terminal.progressExit();
        terminal.progressExit();
        assertEq(asset.balanceOf(address(this)), controllerAssets + 40e18);
        assertEq(terminal.activeRemainingReceiptUnits(), 20e18);
        (uint256 ticket,, uint256 returned) = terminal.cancelExit();
        assertEq(returned, 20e18);
        assertEq(terminal.totalSupply(), 60e18);
        assertEq(terminal.authenticatedInnerShares(), 60e18);
        assertEq(venue.balanceOf(address(terminal)), 60e18);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticket);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.CANCELLED));
        assertEq(facts.cumulativeTerminalReceipts, 40e18);
        assertEq(facts.returnedReceiptUnits, 20e18);
        assertEq(facts.restoredPrincipalBasis, Math.mulDiv(55e18, 20e18, 60e18));
    }

    function test_ZeroPartialAndFullPriorReceiptsClassifyOnlyFulfilledBasis() public {
        terminal.requestExit(3e18, 2e18);
        terminal.cancelExit();
        IAsyncExitLedger.Ticket memory zero = ledger.ticket(1);
        assertEq(zero.restoredPrincipalBasis, 2e18);
        assertEq(zero.realizedYield, 0);
        assertEq(zero.realizedLoss, 0);

        _deposit(3e18);
        terminal.requestExit(3e18, 10);
        venue.configureClaim(1e18, 1);
        terminal.progressExit();
        terminal.cancelExit();
        IAsyncExitLedger.Ticket memory partialFacts = ledger.ticket(2);
        assertEq(partialFacts.restoredPrincipalBasis, 6);
        assertEq(partialFacts.realizedLoss, 3);

        _deposit(3e18);
        terminal.requestExit(3e18, 2e18);
        venue.configureClaim(1e18, 2e18);
        terminal.progressExit();
        terminal.cancelExit();
        IAsyncExitLedger.Ticket memory full = ledger.ticket(3);
        assertEq(full.restoredPrincipalBasis, Math.mulDiv(2e18, 2e18, 3e18));
        assertEq(full.realizedYield, 2e18 - (2e18 - full.restoredPrincipalBasis));
        assertEq(full.realizedLoss, 0);
    }

    function test_FloorResidueAndFullReturnRestoreExactBasis() public {
        terminal.requestExit(3e18, 10);
        venue.configureClaim(1e18, 1);
        terminal.progressExit();
        terminal.cancelExit();
        IAsyncExitLedger.Conservation memory values = ledger.conservation(1);
        assertEq(values.restoredBasis, 6);
        assertEq(values.fulfilledBasis, 4);
        assertEq(values.terminalReceipts, 1);
        assertEq(values.realizedLoss, 3);
        assertEq(values.restoredBasis + values.fulfilledBasis, values.reservedPrincipalBasis);
    }

    function test_ObjectiveSettlePathAndPermanentSettledId() public {
        terminal.requestExit(30e18, 25e18);
        venue.configureClaim(10e18, 0);
        terminal.progressExit();
        terminal.progressExit();
        (uint256 ticket,, uint256 receipt, bool done) = terminal.progressExit();
        assertEq(receipt, 10e18);
        assertTrue(done);
        assertEq(terminal.activeTicketId(), 0);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticket);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(facts.realizedYield, 5e18);
        assertTrue(terminal.nativeRequestUsed(1));
    }

    function test_ActiveNavReserveIsolationBeforeAfterCancelAndLiveDeposit() public {
        assertEq(asset.balanceOf(address(venue)), 100e18);
        assertEq(venue.reservedUnderlying(), 0);
        assertEq(terminal.totalAssets(), 100e18);
        terminal.requestExit(40e18, 40e18);
        assertEq(asset.balanceOf(address(venue)), 100e18);
        assertEq(venue.reservedUnderlying(), 40e18);
        assertEq(venue.totalAssets(), 60e18);
        assertEq(terminal.authenticatedInnerShares(), 60e18);
        assertEq(terminal.totalAssets(), 60e18);

        venue.configureClaim(10e18, 0);
        terminal.progressExit();
        assertEq(asset.balanceOf(address(venue)), 90e18);
        assertEq(venue.reservedUnderlying(), 30e18);
        assertEq(venue.totalAssets(), 60e18);
        assertEq(terminal.totalAssets(), 60e18);

        uint256 minted = terminal.deposit(20e18, address(this));
        assertEq(minted, 20e18);
        assertEq(asset.balanceOf(address(venue)), 110e18);
        assertEq(venue.reservedUnderlying(), 30e18);
        assertEq(venue.totalAssets(), 80e18);
        assertEq(terminal.authenticatedInnerShares(), 80e18);
        assertEq(terminal.totalAssets(), 80e18);

        terminal.cancelExit();
        assertEq(asset.balanceOf(address(venue)), 110e18);
        assertEq(venue.reservedUnderlying(), 0);
        assertEq(venue.totalAssets(), 110e18);
        assertEq(venue.balanceOf(address(terminal)), 110e18);
        assertEq(terminal.authenticatedInnerShares(), 110e18);
        assertEq(terminal.totalSupply(), 110e18);
        assertEq(terminal.totalAssets(), 110e18);
    }

    function test_DonationsAreInert() public {
        asset.mint(address(terminal), 7e18);
        venue.donateShares(address(terminal), 9e18);
        assertEq(terminal.authenticatedInnerShares(), 100e18);
        assertEq(terminal.totalAssets(), venue.previewRedeem(100e18));
        terminal.requestExit(20e18, 20e18);
        terminal.cancelExit();
        assertEq(asset.balanceOf(address(terminal)), 7e18);
        assertEq(venue.balanceOf(address(terminal)), 109e18);
        assertEq(terminal.authenticatedInnerShares(), 100e18);
    }

    function test_CancelRejectsPartialOverAndZeroShareReturn() public {
        for (uint8 mutation = 1; mutation <= 3; ++mutation) {
            _freshRequest(20e18, 20e18);
            venue.setCancelMutation(mutation);
            vm.expectPartialRevert(CancellableStreaming4626.InvalidInnerShareDelta.selector);
            terminal.cancelExit();
            _assertLive(20e18);
            venue.setCancelMutation(0);
            terminal.cancelExit();
        }
    }

    function test_CancelRejectsTerminalMovementWrongStateAndNonzeroRemaining() public {
        for (uint8 mutation = 4; mutation <= 7; ++mutation) {
            _freshRequest(20e18, 20e18);
            venue.setCancelMutation(mutation);
            if (mutation == 7) vm.expectPartialRevert(CancellableStreaming4626.InvalidTerminalAssetDelta.selector);
            else vm.expectPartialRevert(CancellableStreaming4626.InvalidNativeCancellationState.selector);
            terminal.cancelExit();
            _assertLive(20e18);
            venue.setCancelMutation(0);
            terminal.cancelExit();
        }
    }

    function test_ClaimAndCancelRejectUnrelatedActiveShareMutation() public {
        terminal.requestExit(40e18, 40e18);
        venue.configureClaim(10e18, 0);
        venue.setClaimMutatesShares(true);
        vm.expectPartialRevert(CancellableStreaming4626.InvalidInnerShareDelta.selector);
        terminal.progressExit();
        _assertLive(40e18);
        venue.setClaimMutatesShares(false);
        venue.setCancelMutation(8);
        vm.expectPartialRevert(CancellableStreaming4626.InvalidInnerShareDelta.selector);
        terminal.cancelExit();
        _assertLive(40e18);
    }

    function test_PreexistingActiveShareLossDoesNotBlockProgressOrCancelRecovery() public {
        terminal.requestExit(40e18, 40e18);
        venue.confiscateShares(address(terminal), 30e18);
        venue.configureClaim(10e18, 0);
        terminal.progressExit();
        terminal.cancelExit();
        assertEq(venue.balanceOf(address(terminal)), 60e18);
        assertEq(terminal.authenticatedInnerShares(), 90e18);
        assertEq(terminal.totalSupply(), 90e18);
        assertEq(uint8(ledger.ticket(1).state), uint8(IAsyncExitLedger.State.CANCELLED));
    }

    function test_RequestRequiresExactRetirementActiveStateAndOriginalRemainingUnits() public {
        for (uint8 fault = 5; fault <= 7; ++fault) {
            venue.configureFaults(fault, 0, 0, 0);
            if (fault == 5) vm.expectPartialRevert(CancellableStreaming4626.InvalidInnerShareDelta.selector);
            else vm.expectPartialRevert(CancellableStreaming4626.NativeRequestNotOpened.selector);
            terminal.requestExit(20e18, 20e18);
            assertEq(terminal.activeTicketId(), 0);
            assertEq(terminal.totalSupply(), 100e18);
        }
    }

    function test_RequestMalformedOversizedGasStatusAndTokenMovementFullyRollback() public {
        for (uint8 fault = 1; fault <= 4; ++fault) {
            venue.configureFaults(fault, 0, 0, 0);
            if (fault == 1 || fault == 2) vm.expectPartialRevert(CancellableStreaming4626.ExternalCallFailed.selector);
            else vm.expectPartialRevert(CancellableStreaming4626.MalformedReturn.selector);
            if (fault == 2) terminal.requestExit{gas: 500_000}(20e18, 20e18);
            else terminal.requestExit(20e18, 20e18);
            _assertRequestRolledBack();
        }
        venue.configureFaults(8, 0, 0, 0);
        vm.expectPartialRevert(CancellableStreaming4626.InvalidTerminalAssetDelta.selector);
        terminal.requestExit(20e18, 20e18);
        _assertRequestRolledBack();

        venue.configureFaults(0, 0, 0, 1);
        vm.expectPartialRevert(CancellableStreaming4626.ExternalCallFailed.selector);
        terminal.requestExit(20e18, 20e18);
        _assertRequestRolledBack();
        venue.configureFaults(0, 0, 0, 3);
        vm.expectPartialRevert(CancellableStreaming4626.MalformedReturn.selector);
        terminal.requestExit(20e18, 20e18);
        _assertRequestRolledBack();
        venue.configureFaults(0, 0, 0, 4);
        vm.expectPartialRevert(CancellableStreaming4626.MalformedState.selector);
        terminal.requestExit(20e18, 20e18);
        _assertRequestRolledBack();
        venue.configureFaults(0, 0, 0, 5);
        vm.expectPartialRevert(CancellableStreaming4626.MalformedReturn.selector);
        terminal.requestExit(20e18, 20e18);
        _assertRequestRolledBack();
    }

    function test_ProgressRequiresStoredActivePrestateStrictDecreaseAndValidPoststate() public {
        terminal.requestExit(20e18, 20e18);
        venue.distort(address(terminal), 1, 19e18, ICancellableStreamingVenue.State.ACTIVE);
        vm.expectPartialRevert(CancellableStreaming4626.NativeRequestChanged.selector);
        terminal.progressExit();
        venue.distort(address(terminal), 1, 20e18, ICancellableStreamingVenue.State.SETTLED);
        vm.expectPartialRevert(CancellableStreaming4626.NativeRequestChanged.selector);
        terminal.progressExit();
        venue.distort(address(terminal), 1, 20e18, ICancellableStreamingVenue.State.ACTIVE);
        venue.setNoClaimProgress(true);
        vm.expectRevert(CancellableStreaming4626.NoObjectiveProgress.selector);
        terminal.progressExit();
        venue.setNoClaimProgress(false);
        venue.configureClaim(10e18, 0);
        terminal.progressExit();
        venue.distort(address(terminal), 1, 0, ICancellableStreamingVenue.State.CANCELLED);
        vm.expectPartialRevert(CancellableStreaming4626.NativeRequestChanged.selector);
        terminal.progressExit();
    }

    function test_ZeroReceiptCanAdvancePartiallyAndSettleAsTerminalLoss() public {
        uint256 controllerBefore = asset.balanceOf(address(this));
        terminal.requestExit(20e18, 20e18);
        venue.configureClaim(10e18, 0);
        venue.setZeroClaimPayout(true);

        (uint256 ticket,, uint256 receipt, bool done) = terminal.progressExit();
        assertEq(receipt, 0);
        assertFalse(done);
        assertEq(terminal.activeRemainingReceiptUnits(), 10e18);
        assertEq(asset.balanceOf(address(this)), controllerBefore);
        assertEq(ledger.ticket(ticket).cumulativeTerminalReceipts, 0);
        assertEq(uint8(ledger.ticket(ticket).state), uint8(IAsyncExitLedger.State.PENDING));

        (,, receipt, done) = terminal.progressExit();
        assertEq(receipt, 0);
        assertTrue(done);
        assertEq(asset.balanceOf(address(this)), controllerBefore);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticket);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(facts.cumulativeTerminalReceipts, 0);
        assertEq(facts.realizedLoss, 20e18);
        assertEq(venue.reservedUnderlying(), 0);
    }

    function test_PostClaimStatusFaultsAndInvalidStateFullyRollbackMutatedAction() public {
        terminal.requestExit(20e18, 20e18);
        venue.configureClaim(10e18, 0);
        uint256 venueAssetsBefore = asset.balanceOf(address(venue));
        uint256 controllerBefore = asset.balanceOf(address(this));
        uint256 childBefore = asset.balanceOf(address(terminal));

        uint8[4] memory faults = [uint8(3), uint8(2), uint8(4), uint8(5)];
        for (uint256 i; i < faults.length; ++i) {
            venue.configurePostStatusFaults(faults[i], 0);
            if (faults[i] == 2) vm.expectPartialRevert(CancellableStreaming4626.ExternalCallFailed.selector);
            else if (faults[i] == 4) vm.expectPartialRevert(CancellableStreaming4626.MalformedState.selector);
            else vm.expectPartialRevert(CancellableStreaming4626.MalformedReturn.selector);
            if (faults[i] == 2) terminal.progressExit{gas: 500_000}();
            else terminal.progressExit();
            _assertActionRolledBack(20e18, 20e18, venueAssetsBefore, controllerBefore, childBefore);
        }
        venue.configurePostStatusFaults(0, 0);
        venue.setClaimStateMutation(1);
        vm.expectPartialRevert(CancellableStreaming4626.InvalidNativeProgressState.selector);
        terminal.progressExit();
        _assertActionRolledBack(20e18, 20e18, venueAssetsBefore, controllerBefore, childBefore);
    }

    function test_PostCancelStatusFaultsFullyRollbackShareAndReserveRestoration() public {
        terminal.requestExit(20e18, 20e18);
        uint256 venueAssetsBefore = asset.balanceOf(address(venue));
        uint256 controllerBefore = asset.balanceOf(address(this));
        uint256 childBefore = asset.balanceOf(address(terminal));

        uint8[4] memory faults = [uint8(3), uint8(2), uint8(4), uint8(5)];
        for (uint256 i; i < faults.length; ++i) {
            venue.configurePostStatusFaults(0, faults[i]);
            if (faults[i] == 2) vm.expectPartialRevert(CancellableStreaming4626.ExternalCallFailed.selector);
            else if (faults[i] == 4) vm.expectPartialRevert(CancellableStreaming4626.MalformedState.selector);
            else vm.expectPartialRevert(CancellableStreaming4626.MalformedReturn.selector);
            if (faults[i] == 2) terminal.cancelExit{gas: 500_000}();
            else terminal.cancelExit();
            _assertActionRolledBack(20e18, 20e18, venueAssetsBefore, controllerBefore, childBefore);
        }
    }

    function test_TaxedReentrantMalformedOversizedGasAndStatusFailuresRollBack() public {
        terminal.requestExit(20e18, 20e18);
        venue.configureClaim(10e18, 0);
        venue.setAttemptReentry(true);
        venue.configureFaults(0, 1, 0, 0);
        vm.expectPartialRevert(CancellableStreaming4626.ExternalCallFailed.selector);
        terminal.progressExit();
        venue.configureFaults(0, 3, 0, 0);
        vm.expectPartialRevert(CancellableStreaming4626.MalformedReturn.selector);
        terminal.progressExit();
        venue.configureFaults(0, 4, 0, 0);
        vm.expectPartialRevert(CancellableStreaming4626.MalformedReturn.selector);
        terminal.progressExit();
        venue.configureFaults(0, 2, 0, 0);
        vm.expectPartialRevert(CancellableStreaming4626.ExternalCallFailed.selector);
        terminal.progressExit{gas: 500_000}();
        venue.configureFaults(0, 0, 0, 3);
        vm.expectPartialRevert(CancellableStreaming4626.MalformedReturn.selector);
        terminal.progressExit();
        venue.configureFaults(0, 0, 0, 4);
        vm.expectPartialRevert(CancellableStreaming4626.MalformedState.selector);
        terminal.progressExit();
        venue.configureFaults(0, 0, 0, 5);
        vm.expectPartialRevert(CancellableStreaming4626.MalformedReturn.selector);
        terminal.progressExit();
        venue.configureFaults(0, 0, 0, 0);
        asset.setTaxed(true);
        vm.expectPartialRevert(CancellableStreaming4626.InvalidTerminalAssetDelta.selector);
        terminal.progressExit();
        asset.setTaxed(false);
        asset.setReentryTarget(address(terminal));
        terminal.progressExit();
        assertTrue(asset.reentryBlocked());
        assertTrue(venue.reentryBlocked());
    }

    function test_CancelMalformedOversizedGasAndRuntimeFailuresFullyRollback() public {
        terminal.requestExit(20e18, 20e18);
        for (uint8 fault = 1; fault <= 4; ++fault) {
            venue.configureFaults(0, 0, fault, 0);
            if (fault == 1 || fault == 2) vm.expectPartialRevert(CancellableStreaming4626.ExternalCallFailed.selector);
            else vm.expectPartialRevert(CancellableStreaming4626.MalformedReturn.selector);
            if (fault == 2) terminal.cancelExit{gas: 500_000}();
            else terminal.cancelExit();
            _assertLive(20e18);
        }
        venue.configureFaults(0, 0, 0, 0);
        bytes32 expected = terminal.venueRuntimeCodehash();
        vm.etch(address(venue), hex"00");
        vm.expectRevert(
            abi.encodeWithSelector(
                CancellableStreaming4626.VenueRuntimeChanged.selector, expected, address(venue).codehash
            )
        );
        terminal.cancelExit();
        assertEq(terminal.activeTicketId(), 1);
    }

    function testFuzz_CancellationConservation(uint96 totalSeed, uint96 requestSeed, uint96 claimSeed, uint96 basisSeed)
        public
    {
        uint256 total = bound(uint256(totalSeed), 2, 1e24);
        CancellableStreaming4626 fresh = _freshTerminal();
        asset.mint(address(this), total);
        asset.approve(address(fresh), total);
        fresh.deposit(total, address(this));
        uint256 requested = bound(uint256(requestSeed), 2, total);
        uint256 claimed = bound(uint256(claimSeed), 1, requested - 1);
        uint256 basis = bound(uint256(basisSeed), 0, 1e24);
        fresh.requestExit(requested, basis);
        venue.configureClaim(claimed, 0);
        fresh.progressExit();
        fresh.cancelExit();

        IAsyncExitLedger freshLedger = IAsyncExitLedger(fresh.asyncExitLedger());
        IAsyncExitLedger.Conservation memory values = freshLedger.conservation(1);
        uint256 returned = requested - claimed;
        uint256 restored = Math.mulDiv(basis, returned, requested);
        uint256 fulfilled = basis - restored;
        assertEq(values.restoredBasis, restored);
        assertEq(values.fulfilledBasis, fulfilled);
        assertEq(values.terminalReceipts, claimed);
        assertEq(values.realizedYield, claimed > fulfilled ? claimed - fulfilled : 0);
        assertEq(values.realizedLoss, fulfilled > claimed ? fulfilled - claimed : 0);
        assertEq(values.restoredBasis + values.fulfilledBasis, basis);
        assertEq(fresh.totalSupply(), total - claimed);
        assertEq(fresh.authenticatedInnerShares(), total - claimed);
    }

    function test_GasAndSizeCeilings() public {
        assertLt(address(terminal).code.length, 24_576);
        assertLt(address(factory).code.length, 24_576);
        assertLt(type(CancellableStreaming4626).creationCode.length + 7 * 32, 49_152);
        assertLt(type(CancellableStreaming4626Factory).creationCode.length, 49_152);

        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(ledger));
        uint256 beforeGas = gasleft();
        terminal.requestExit(20e18, 20e18);
        uint256 used = beforeGas - gasleft();
        emit log_named_uint("Cancellable streaming cold request gas", used);
        assertLt(used, REQUEST_GAS_CEILING);

        venue.configureClaim(10e18, 0);
        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(ledger));
        beforeGas = gasleft();
        terminal.progressExit();
        used = beforeGas - gasleft();
        emit log_named_uint("Cancellable streaming cold progress gas", used);
        assertLt(used, PROGRESS_GAS_CEILING);

        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(ledger));
        beforeGas = gasleft();
        terminal.cancelExit();
        used = beforeGas - gasleft();
        emit log_named_uint("Cancellable streaming cold cancel gas", used);
        assertLt(used, CANCEL_GAS_CEILING);
    }

    function _deposit(uint256 amount) private {
        terminal.deposit(amount, address(this));
    }

    function _freshRequest(uint256 shares, uint256 basis) private {
        if (terminal.activeTicketId() == 0) terminal.requestExit(shares, basis);
    }

    function _assertLive(uint256 expectedRemaining) private view {
        assertTrue(terminal.activeTicketId() != 0);
        assertEq(terminal.activeRemainingReceiptUnits(), expectedRemaining);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(terminal.activeTicketId());
        assertTrue(
            facts.state == IAsyncExitLedger.State.PENDING || facts.state == IAsyncExitLedger.State.PARTIALLY_CLAIMED
        );
    }

    function _assertRequestRolledBack() private view {
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.totalSupply(), 100e18);
        assertEq(terminal.authenticatedInnerShares(), 100e18);
        assertEq(venue.balanceOf(address(terminal)), 100e18);
        assertEq(asset.balanceOf(address(terminal)), 0);
        assertEq(venue.nextRequestId(), 1);
        assertEq(ledger.ticketCount(), 0);
    }

    function _assertActionRolledBack(
        uint256 expectedRemaining,
        uint256 expectedReserve,
        uint256 venueAssetsBefore,
        uint256 controllerBefore,
        uint256 childBefore
    ) private view {
        _assertLive(expectedRemaining);
        (uint256 nativeRemaining, ICancellableStreamingVenue.State nativeState) =
            venue.requests(address(terminal), terminal.activeRequestId());
        assertEq(nativeRemaining, expectedRemaining);
        assertEq(uint8(nativeState), uint8(ICancellableStreamingVenue.State.ACTIVE));
        assertEq(venue.reservedUnderlying(), expectedReserve);
        assertEq(asset.balanceOf(address(venue)), venueAssetsBefore);
        assertEq(asset.balanceOf(address(this)), controllerBefore);
        assertEq(asset.balanceOf(address(terminal)), childBefore);
        assertEq(venue.balanceOf(address(terminal)), terminal.authenticatedInnerShares());
        assertEq(venue.statusFault(), 0);
        assertEq(ledger.ticket(terminal.activeTicketId()).cumulativeTerminalReceipts, 0);
    }

    function _freshTerminal() private returns (CancellableStreaming4626 fresh) {
        CSVenue nextVenue = new CSVenue(asset);
        venue = nextVenue;
        CancellableStreaming4626Factory nextFactory =
            _newFactory(keccak256(abi.encode(FAMILY_ID, address(nextVenue))), 1);
        fresh = CancellableStreaming4626(nextFactory.createTerminal(address(this), address(nextVenue), address(asset)));
    }

    function _newFactory(bytes32 familyId, uint64 version) private returns (CancellableStreaming4626Factory created) {
        bytes memory template = type(CancellableStreaming4626).creationCode;
        uint256 split = template.length / 2;
        CancellableStreaming4626InitCodeStore head =
            new CancellableStreaming4626InitCodeStore(_slice(template, 0, split));
        CancellableStreaming4626InitCodeStore tail =
            new CancellableStreaming4626InitCodeStore(_slice(template, split, template.length));
        created = new CancellableStreaming4626Factory(familyId, version, address(head), address(tail));
    }

    function _slice(bytes memory input, uint256 start, uint256 end) private pure returns (bytes memory output) {
        output = new bytes(end - start);
        for (uint256 i; i < output.length; ++i) {
            output[i] = input[start + i];
        }
    }
}
