// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IStreamingClaimVenue} from "../contracts/interfaces/IStreamingClaimVenue.sol";
import {IStreamingClaim4626} from "../contracts/interfaces/IStreamingClaim4626.sol";
import {StreamingClaim4626} from "../contracts/vaults/StreamingClaim4626.sol";
import {StreamingClaim4626Factory} from "../contracts/vaults/StreamingClaim4626Factory.sol";

contract SCToken is ERC20 {
    bool public taxed;

    constructor() ERC20("Streaming Asset", "SCASSET") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function setTaxed(bool value) external {
        taxed = value;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (taxed && from != address(0) && to != address(0) && value != 0) {
            super._update(from, to, value - 1);
            super._update(from, address(0), 1);
        } else {
            super._update(from, to, value);
        }
    }
}

contract SCVenue is ERC4626, IStreamingClaimVenue {
    struct RequestState {
        uint256 remaining;
        bool forcedTerminal;
    }

    mapping(address account => mapping(uint256 requestId => RequestState)) public requests;
    uint256 public nextRequestId = 1;
    uint256 public claimStep;
    uint256 public requestCalls;
    uint256 public claimCalls;
    uint8 public statusFault;
    uint8 public claimFault;
    bool public requestMalformed;
    bool public immediateRequestReceipt;
    bool public zeroPayout;
    bool public noNativeProgress;
    bool public burnActiveSharesOnClaim;
    bool public increaseRemainingAfterClaim;
    bool public forceTerminalStatus;
    bool public forceTerminalAfterClaim;
    bool public forceNonTerminalStatus;
    bool public balanceFault;
    bool public attemptReentry;
    bool public reentryBlocked;
    uint8 public postStatusFault;
    uint256 public shortBy;

    constructor(IERC20 asset_) ERC20("Streaming Venue", "SCVENUE") ERC4626(asset_) {}

    function request(uint256 shares) external returns (uint256 requestId) {
        ++requestCalls;
        if (attemptReentry) _attemptReentry();
        requestId = nextRequestId++;
        _burn(msg.sender, shares);
        requests[msg.sender][requestId].remaining = shares;
        if (immediateRequestReceipt) IERC20(asset()).transfer(msg.sender, 1);
        if (requestMalformed) {
            assembly ("memory-safe") {
                mstore8(0, 1)
                return(0, 1)
            }
        }
    }

    function claim(uint256 requestId, address receiver) external {
        ++claimCalls;
        if (attemptReentry) _attemptReentry();
        if (claimFault == 1) revert("claim fault");
        if (claimFault == 2) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
        if (claimFault == 3) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        if (claimFault == 4) {
            assembly ("memory-safe") {
                return(0, 4096)
            }
        }
        RequestState storage state = requests[msg.sender][requestId];
        uint256 remaining = state.remaining;
        uint256 amount = claimStep == 0 || claimStep > remaining ? remaining : claimStep;
        if (!noNativeProgress) state.remaining = remaining - amount;
        if (increaseRemainingAfterClaim) state.remaining = remaining + 1;
        if (forceTerminalAfterClaim) state.forcedTerminal = true;
        if (burnActiveSharesOnClaim) _burn(msg.sender, balanceOf(msg.sender));
        uint256 payout = zeroPayout ? 0 : amount;
        if (shortBy >= payout) payout = 0;
        else payout -= shortBy;
        if (payout != 0) IERC20(asset()).transfer(receiver, payout);
        if (postStatusFault != 0) statusFault = postStatusFault;
    }

    function status(address account, uint256 requestId) external view returns (uint256 remainingClaim, bool terminal) {
        if (statusFault == 1) revert("status fault");
        if (statusFault == 2) {
            assembly ("memory-safe") {
                for {} 1 {} {}
            }
        }
        RequestState storage state = requests[account][requestId];
        remainingClaim = state.remaining;
        terminal = state.forcedTerminal || forceTerminalStatus || remainingClaim == 0;
        if (forceNonTerminalStatus) terminal = false;
        if (statusFault == 3) {
            assembly ("memory-safe") {
                mstore(0, remainingClaim)
                return(0, 32)
            }
        }
        if (statusFault == 4) {
            assembly ("memory-safe") {
                mstore(0, remainingClaim)
                mstore(32, 2)
                return(0, 64)
            }
        }
    }

    function setClaimStep(uint256 value) external {
        claimStep = value;
    }

    function setStatusFault(uint8 value) external {
        statusFault = value;
    }

    function setClaimFault(uint8 value) external {
        claimFault = value;
    }

    function setRequestMalformed(bool value) external {
        requestMalformed = value;
    }

    function setImmediateRequestReceipt(bool value) external {
        immediateRequestReceipt = value;
    }

    function setZeroPayout(bool value) external {
        zeroPayout = value;
    }

    function setNoNativeProgress(bool value) external {
        noNativeProgress = value;
    }

    function setBurnActiveSharesOnClaim(bool value) external {
        burnActiveSharesOnClaim = value;
    }

    function setIncreaseRemainingAfterClaim(bool value) external {
        increaseRemainingAfterClaim = value;
    }

    function setForceTerminalStatus(bool value) external {
        forceTerminalStatus = value;
    }

    function setForceTerminalAfterClaim(bool value) external {
        forceTerminalAfterClaim = value;
    }

    function setForceNonTerminalStatus(bool value) external {
        forceNonTerminalStatus = value;
    }

    function setPostStatusFault(uint8 value) external {
        postStatusFault = value;
    }

    function setBalanceFault(bool value) external {
        balanceFault = value;
    }

    function setAttemptReentry(bool value) external {
        attemptReentry = value;
    }

    function setShortBy(uint256 value) external {
        shortBy = value;
    }

    function setNextRequestId(uint256 value) external {
        nextRequestId = value;
    }

    function distort(address account, uint256 requestId, uint256 remaining, bool terminal) external {
        requests[account][requestId] = RequestState({remaining: remaining, forcedTerminal: terminal});
    }

    function donateShares(address account, uint256 shares) external {
        _mint(account, shares);
    }

    function confiscateShares(address account, uint256 shares) external {
        _burn(account, shares);
    }

    function balanceOf(address account) public view override(ERC20, IERC20) returns (uint256) {
        if (balanceFault) revert("balance fault");
        return super.balanceOf(account);
    }

    function _attemptReentry() private {
        (bool ok,) = msg.sender.call(abi.encodeCall(StreamingClaim4626.progressExit, ()));
        reentryBlocked = !ok;
    }
}

contract SCRawDeployer {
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
            new StreamingClaim4626(
                familyId, familyVersion, controller, venue, terminalAsset, capabilities, finalityProfileHash
            )
        );
    }
}

contract StreamingClaim4626FamilyTest is Test {
    bytes32 internal constant FAMILY_ID = keccak256("streaming-claim-test");
    uint64 internal constant FAMILY_VERSION = 1;
    address internal constant ALICE = address(0xA11CE);
    address internal constant KEEPER = address(0xB0B);
    uint256 internal constant REQUEST_GAS_CEILING = 500_000;
    uint256 internal constant PROGRESS_GAS_CEILING = 350_000;

    SCToken internal asset;
    SCVenue internal venue;
    StreamingClaim4626Factory internal factory;
    StreamingClaim4626 internal terminal;
    IAsyncExitLedger internal ledger;

    function setUp() public {
        asset = new SCToken();
        venue = new SCVenue(asset);
        factory = new StreamingClaim4626Factory(FAMILY_ID, FAMILY_VERSION);
        terminal = StreamingClaim4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        asset.mint(address(this), 1000e18);
        asset.approve(address(terminal), type(uint256).max);
    }

    function test_Create2ProvenanceLedgerAndLookalikes() public {
        SCVenue secondVenue = new SCVenue(asset);
        address predicted = factory.predictTerminal(address(this), address(secondVenue), address(asset));
        address child = factory.createTerminal(address(this), address(secondVenue), address(asset));
        bytes32 hash = factory.configurationHash(address(this), address(secondVenue), address(asset));
        assertEq(child, predicted);
        assertEq(factory.terminalFor(hash), child);
        assertEq(factory.terminalRuntimeCodehash(child), child.codehash);
        assertTrue(factory.isFactoryTerminal(child));
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626Factory.TerminalAlreadyExists.selector, hash, child));
        factory.createTerminal(address(this), address(secondVenue), address(asset));

        IStreamingClaim4626.Binding memory facts = StreamingClaim4626(child).binding();
        assertEq(IAsyncExitLedger(facts.asyncExitLedger).vault(), child);
        assertEq(facts.venueRuntimeCodehash, address(secondVenue).codehash);
        assertTrue(StreamingClaim4626(child).conforms(facts));

        StreamingClaim4626Factory foreign = new StreamingClaim4626Factory(FAMILY_ID, FAMILY_VERSION);
        address foreignChild = foreign.createTerminal(address(this), address(venue), address(asset));
        SCRawDeployer raw = new SCRawDeployer();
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

    function test_ExactAbiAndCapabilitiesArePinned() public view {
        assertEq(IStreamingClaimVenue.request.selector, bytes4(keccak256("request(uint256)")));
        assertEq(IStreamingClaimVenue.claim.selector, bytes4(keccak256("claim(uint256,address)")));
        assertEq(IStreamingClaimVenue.status.selector, bytes4(keccak256("status(address,uint256)")));
        assertEq(terminal.capabilities(), 0x01);
        assertEq(terminal.intermediateAsset(), address(0));
        assertEq(terminal.bridgeAsset(), address(0));
    }

    function test_ControllerOnlyAndWrapperRightsNontransferable() public {
        asset.mint(ALICE, 10e18);
        vm.startPrank(ALICE);
        asset.approve(address(terminal), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.UnauthorizedController.selector, ALICE));
        terminal.deposit(1e18, ALICE);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.UnauthorizedController.selector, ALICE));
        terminal.requestExit(1e18, 1e18);
        vm.stopPrank();

        _deposit(10e18);
        vm.expectRevert(StreamingClaim4626.SharesNotTransferable.selector);
        terminal.transfer(ALICE, 1);
        vm.expectRevert(StreamingClaim4626.SharesNotTransferable.selector);
        terminal.approve(ALICE, 1);
    }

    function test_MaxDepositFailsClosedWithoutRevertingOnUnreadableOrDeficientBacking() public {
        _deposit(10e18);
        assertGt(terminal.maxDeposit(address(this)), 0);
        venue.setBalanceFault(true);
        assertEq(terminal.maxDeposit(address(this)), 0);
        venue.setBalanceFault(false);
        venue.confiscateShares(address(terminal), 1);
        assertEq(terminal.maxDeposit(address(this)), 0);
    }

    function test_RequestRetiresExactSharesAndOpensDurableTicket() public {
        _deposit(100e18);
        (uint256 ticketId, bytes32 key, uint256 requestId) = terminal.requestExit(40e18, 35e18);
        assertEq(venue.balanceOf(address(terminal)), 60e18);
        assertEq(terminal.totalSupply(), 60e18);
        assertEq(terminal.authenticatedInnerShares(), 60e18);
        assertEq(terminal.activeTicketId(), ticketId);
        assertEq(terminal.activeRequestId(), requestId);
        assertEq(terminal.activeRemainingClaim(), 40e18);
        assertEq(terminal.activeExternalKey(), key);
        assertTrue(terminal.nativeRequestUsed(requestId));
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.retiredReceiptUnits, 40e18);
        assertEq(facts.reservedPrincipalBasis, 35e18);
        assertEq(facts.staleAt, 0);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PENDING));
    }

    function test_PartialProgressIsPermissionlessAndClassifiesOnlyAtTerminal() public {
        _deposit(100e18);
        terminal.requestExit(60e18, 55e18);
        venue.setClaimStep(20e18);
        uint256 controllerBefore = asset.balanceOf(address(this));

        vm.prank(KEEPER);
        (uint256 ticketId, uint256 requestId, uint256 receipt, bool isTerminal) = terminal.progressExit();
        assertEq(ticketId, 1);
        assertEq(requestId, 1);
        assertEq(receipt, 20e18);
        assertFalse(isTerminal);
        assertEq(asset.balanceOf(address(this)) - controllerBefore, 20e18);
        assertEq(terminal.activeRemainingClaim(), 40e18);
        assertEq(terminal.progressIndex(), 1);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PARTIALLY_CLAIMED));
        assertEq(facts.realizedYield, 0);
        assertEq(facts.realizedLoss, 0);

        terminal.progressExit();
        (,,, isTerminal) = terminal.progressExit();
        assertTrue(isTerminal);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.progressIndex(), 3);
        facts = ledger.ticket(1);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(facts.cumulativeTerminalReceipts, 60e18);
        assertEq(facts.realizedYield, 5e18);
        assertEq(facts.realizedLoss, 0);
    }

    function test_RemainingDecreaseWithZeroReceiptIsProgressAndFinalLoss() public {
        _deposit(40e18);
        terminal.requestExit(40e18, 40e18);
        venue.setClaimStep(20e18);
        venue.setZeroPayout(true);
        (,, uint256 receipt, bool isTerminal) = terminal.progressExit();
        assertEq(receipt, 0);
        assertFalse(isTerminal);
        assertEq(terminal.activeRemainingClaim(), 20e18);
        (,, receipt, isTerminal) = terminal.progressExit();
        assertEq(receipt, 0);
        assertTrue(isTerminal);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(facts.realizedLoss, 40e18);
    }

    function test_TokenReceiptWithoutNativeProgressRevertsAtomically() public {
        _deposit(30e18);
        terminal.requestExit(30e18, 30e18);
        venue.setClaimStep(10e18);
        venue.setNoNativeProgress(true);
        uint256 venueAssetsBefore = asset.balanceOf(address(venue));
        vm.expectRevert(StreamingClaim4626.NoObjectiveProgress.selector);
        terminal.progressExit();
        assertEq(asset.balanceOf(address(venue)), venueAssetsBefore);
        assertEq(terminal.progressIndex(), 0);
        assertEq(terminal.activeRemainingClaim(), 30e18);
        assertEq(ledger.ticket(1).cumulativeTerminalReceipts, 0);
    }

    function test_StatusMutationMalformedBoolAndTerminalMismatchCannotAdvance() public {
        _deposit(30e18);
        terminal.requestExit(30e18, 30e18);
        venue.distort(address(terminal), 1, 29e18, false);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.NativeRequestChanged.selector, 30e18, 29e18, false));
        terminal.progressExit();
        venue.distort(address(terminal), 1, 30e18, false);
        venue.setStatusFault(4);
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.MalformedBool.selector, IStreamingClaimVenue.status.selector, 2)
        );
        terminal.progressExit();
        venue.setStatusFault(0);
        venue.setClaimStep(10e18);
        venue.distort(address(terminal), 1, 30e18, true);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.NativeRequestChanged.selector, 30e18, 30e18, true));
        terminal.progressExit();
    }

    function test_PostClaimStateAndFinalityGuardsRollbackEverySurface() public {
        _deposit(30e18);
        terminal.requestExit(30e18, 30e18);
        venue.setClaimStep(10e18);
        uint256 venueAssetsBefore = asset.balanceOf(address(venue));
        uint256 controllerAssetsBefore = asset.balanceOf(address(this));
        uint256 childAssetsBefore = asset.balanceOf(address(terminal));

        venue.setIncreaseRemainingAfterClaim(true);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.NativeRemainingIncreased.selector, 30e18, 30e18 + 1));
        terminal.progressExit();
        venue.setIncreaseRemainingAfterClaim(false);
        _assertProgressRollback(30e18, venueAssetsBefore, controllerAssetsBefore, childAssetsBefore);

        venue.setForceTerminalAfterClaim(true);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.InvalidNativeTerminalState.selector, 20e18, true));
        terminal.progressExit();
        venue.setForceTerminalAfterClaim(false);
        _assertProgressRollback(30e18, venueAssetsBefore, controllerAssetsBefore, childAssetsBefore);

        venue.setClaimStep(30e18);
        venue.setForceNonTerminalStatus(true);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.InvalidNativeTerminalState.selector, 0, false));
        terminal.progressExit();
        venue.setForceNonTerminalStatus(false);
        venue.setClaimStep(10e18);
        _assertProgressRollback(30e18, venueAssetsBefore, controllerAssetsBefore, childAssetsBefore);

        venue.setPostStatusFault(3);
        vm.expectRevert(
            abi.encodeWithSelector(
                StreamingClaim4626.MalformedReturn.selector, IStreamingClaimVenue.status.selector, 32
            )
        );
        terminal.progressExit();
        venue.setPostStatusFault(0);
        _assertProgressRollback(30e18, venueAssetsBefore, controllerAssetsBefore, childAssetsBefore);

        venue.setPostStatusFault(2);
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.ExternalCallFailed.selector, IStreamingClaimVenue.status.selector)
        );
        terminal.progressExit();
        venue.setPostStatusFault(0);
        _assertProgressRollback(30e18, venueAssetsBefore, controllerAssetsBefore, childAssetsBefore);

        venue.setClaimFault(3);
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.ExternalCallFailed.selector, IStreamingClaimVenue.claim.selector)
        );
        terminal.progressExit();
        venue.setClaimFault(4);
        vm.expectRevert(
            abi.encodeWithSelector(
                StreamingClaim4626.MalformedReturn.selector, IStreamingClaimVenue.claim.selector, 4096
            )
        );
        terminal.progressExit();
        venue.setClaimFault(0);
        _assertProgressRollback(30e18, venueAssetsBefore, controllerAssetsBefore, childAssetsBefore);
    }

    function test_ClaimCannotConsumeActiveSharesButPreexistingLossDoesNotBlockPendingRecovery() public {
        _deposit(100e18);
        terminal.requestExit(40e18, 40e18);
        venue.setClaimStep(40e18);
        venue.setBurnActiveSharesOnClaim(true);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.InvalidInnerShareDelta.selector, 60e18, 0));
        terminal.progressExit();
        assertEq(venue.balanceOf(address(terminal)), 60e18);

        venue.setBurnActiveSharesOnClaim(false);
        venue.confiscateShares(address(terminal), 60e18);
        terminal.progressExit();
        assertEq(uint8(ledger.ticket(1).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(terminal.authenticatedInnerShares(), 60e18);
        assertEq(venue.balanceOf(address(terminal)), 0);
    }

    function test_RequestRejectsImmediateReceiptMalformedReturnAndReusedNativeId() public {
        _deposit(40e18);
        venue.setImmediateRequestReceipt(true);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.InvalidTerminalAssetDelta.selector, 0, 1));
        terminal.requestExit(10e18, 10e18);
        assertEq(venue.balanceOf(address(terminal)), 40e18);
        venue.setImmediateRequestReceipt(false);
        venue.setRequestMalformed(true);
        vm.expectRevert(
            abi.encodeWithSelector(
                StreamingClaim4626.MalformedReturn.selector, IStreamingClaimVenue.request.selector, 1
            )
        );
        terminal.requestExit(10e18, 10e18);
        venue.setRequestMalformed(false);
        terminal.requestExit(10e18, 10e18);
        venue.setClaimStep(10e18);
        terminal.progressExit();
        _deposit(10e18);
        venue.setNextRequestId(1);
        vm.expectRevert(abi.encodeWithSelector(StreamingClaim4626.NativeRequestAlreadyUsed.selector, 1));
        terminal.requestExit(10e18, 10e18);
        assertEq(terminal.totalSupply(), 40e18);
    }

    function test_DonationsTaxedTransfersAndRuntimeMutationAreInertOrRejected() public {
        _deposit(50e18);
        asset.mint(address(terminal), 7e18);
        venue.donateShares(address(terminal), 9e18);
        assertEq(terminal.authenticatedInnerShares(), 50e18);
        assertEq(terminal.totalAssets(), venue.previewRedeem(50e18));
        terminal.requestExit(20e18, 20e18);
        venue.setClaimStep(20e18);
        uint256 venueAssetsBefore = asset.balanceOf(address(venue));
        uint256 controllerAssetsBefore = asset.balanceOf(address(this));
        uint256 childAssetsBefore = asset.balanceOf(address(terminal));
        asset.setTaxed(true);
        vm.expectPartialRevert(StreamingClaim4626.InvalidTerminalAssetDelta.selector);
        terminal.progressExit();
        _assertProgressRollback(20e18, venueAssetsBefore, controllerAssetsBefore, childAssetsBefore);
        asset.setTaxed(false);
        terminal.progressExit();
        assertEq(asset.balanceOf(address(terminal)), 7e18);

        bytes32 expected = terminal.venueRuntimeCodehash();
        vm.etch(address(venue), hex"00");
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.VenueRuntimeChanged.selector, expected, address(venue).codehash)
        );
        terminal.requestExit(1, 1);
    }

    function test_FailedMalformedGasGriefedAndReentrantCallsRollBack() public {
        venue.setAttemptReentry(true);
        _deposit(30e18);
        terminal.requestExit(30e18, 30e18);
        assertTrue(venue.reentryBlocked());
        venue.setClaimStep(10e18);

        venue.setClaimFault(1);
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.ExternalCallFailed.selector, IStreamingClaimVenue.claim.selector)
        );
        terminal.progressExit();
        venue.setClaimFault(2);
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.MalformedReturn.selector, IStreamingClaimVenue.claim.selector, 32)
        );
        terminal.progressExit();
        venue.setClaimFault(0);
        venue.setStatusFault(3);
        vm.expectRevert(
            abi.encodeWithSelector(
                StreamingClaim4626.MalformedReturn.selector, IStreamingClaimVenue.status.selector, 32
            )
        );
        terminal.progressExit();
        venue.setStatusFault(2);
        vm.expectRevert(
            abi.encodeWithSelector(StreamingClaim4626.ExternalCallFailed.selector, IStreamingClaimVenue.status.selector)
        );
        terminal.progressExit{gas: 500_000}();
        venue.setStatusFault(0);
        terminal.progressExit();
        assertTrue(venue.reentryBlocked());
    }

    function test_Gas_ColdRequestAndProgress() public {
        _deposit(100e18);
        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(ledger));
        uint256 beforeGas = gasleft();
        terminal.requestExit(100e18, 100e18);
        uint256 requestGas = beforeGas - gasleft();
        emit log_named_uint("Streaming claim cold request gas", requestGas);
        assertLt(requestGas, REQUEST_GAS_CEILING);

        venue.setClaimStep(50e18);
        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(ledger));
        beforeGas = gasleft();
        terminal.progressExit();
        uint256 progressGas = beforeGas - gasleft();
        emit log_named_uint("Streaming claim cold partial progress gas", progressGas);
        assertLt(progressGas, PROGRESS_GAS_CEILING);
    }

    function _deposit(uint256 amount) private {
        terminal.deposit(amount, address(this));
    }

    function _assertProgressRollback(
        uint256 expectedRemaining,
        uint256 venueAssetsBefore,
        uint256 controllerAssetsBefore,
        uint256 childAssetsBefore
    ) private view {
        (uint256 nativeRemaining,) = venue.requests(address(terminal), 1);
        assertEq(nativeRemaining, expectedRemaining);
        assertEq(asset.balanceOf(address(venue)), venueAssetsBefore);
        assertEq(asset.balanceOf(address(this)), controllerAssetsBefore);
        assertEq(asset.balanceOf(address(terminal)), childAssetsBefore);
        assertEq(terminal.activeTicketId(), 1);
        assertEq(terminal.activeRequestId(), 1);
        assertEq(terminal.activeRemainingClaim(), expectedRemaining);
        assertEq(terminal.progressIndex(), 0);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PENDING));
        assertEq(facts.cumulativeTerminalReceipts, 0);
        assertEq(facts.realizedYield, 0);
        assertEq(facts.realizedLoss, 0);
    }
}
