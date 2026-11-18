// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IScheduledOneShot4626} from "../contracts/interfaces/IScheduledOneShot4626.sol";
import {IScheduledOneShotVenue} from "../contracts/interfaces/IScheduledOneShotVenue.sol";
import {ScheduledOneShot4626} from "../contracts/vaults/ScheduledOneShot4626.sol";
import {ScheduledOneShot4626Factory} from "../contracts/vaults/ScheduledOneShot4626Factory.sol";

contract SOSToken is ERC20 {
    bool public taxed;

    constructor() ERC20("Scheduled asset", "SOSA") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burnForTest(address from, uint256 amount) external {
        _burn(from, amount);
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

contract SOSVenue is ERC20 {
    IERC20 public immutable underlying;
    uint256 public constant DELAY = 1 days;
    mapping(address account => uint256 unlockAt) public unlock;
    mapping(address account => uint256 pending) public pending;

    uint8 public statusFault; // 1=revert, 2=gas grief, 3=short return
    uint8 public claimFault; // 1=revert, 2=non-void return, 3=partial
    bool public requestMalformed;
    bool public requestMismatch;
    bool public attemptReentry;
    bool public reentryBlocked;
    bool public zeroPayout;
    bool public burnChildAssetOnRequest;
    bool public burnActiveSharesOnClaim;
    uint256 public shortBy;
    uint256 public requestCalls;

    constructor(IERC20 underlying_) ERC20("Scheduled venue share", "SOSV") {
        underlying = underlying_;
    }

    function asset() external view returns (address) {
        return address(underlying);
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function convertToShares(uint256 assets) external pure returns (uint256) {
        return assets;
    }

    function previewDeposit(uint256 assets) external pure returns (uint256) {
        return assets;
    }

    function previewRedeem(uint256 shares) external pure returns (uint256) {
        return shares;
    }

    function balanceOfExternal(address account) external view returns (uint256) {
        return balanceOf(account);
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        underlying.transferFrom(msg.sender, address(this), assets);
        _mint(receiver, assets);
        if (attemptReentry) {
            (bool ok,) = msg.sender.call(abi.encodeCall(ScheduledOneShot4626.finalizeExit, ()));
            reentryBlocked = !ok;
        }
        return assets;
    }

    function request(uint256 shares) external returns (uint256 pendingAssets) {
        requestCalls++;
        _burn(msg.sender, shares);
        unlock[msg.sender] = block.timestamp + DELAY;
        pending[msg.sender] = shares;
        if (burnChildAssetOnRequest) SOSToken(address(underlying)).burnForTest(msg.sender, 1);
        if (attemptReentry) {
            (bool ok,) = msg.sender.call(abi.encodeCall(ScheduledOneShot4626.requestExit, (1, 1)));
            reentryBlocked = !ok;
        }
        if (requestMalformed) {
            assembly ("memory-safe") {
                mstore(0, shares)
                return(31, 1)
            }
        }
        return requestMismatch ? shares + 1 : shares;
    }

    function claim(address receiver) external {
        if (claimFault == 1) revert("claim fault");
        if (block.timestamp < unlock[msg.sender]) revert("premature");
        uint256 amount = pending[msg.sender];
        if (claimFault == 3) {
            uint256 partialAmount = amount / 2;
            pending[msg.sender] = amount - partialAmount;
            underlying.transfer(receiver, partialAmount);
            return;
        }
        unlock[msg.sender] = 0;
        pending[msg.sender] = 0;
        if (burnActiveSharesOnClaim) _burn(msg.sender, balanceOf(msg.sender));
        if (!zeroPayout && amount != 0) underlying.transfer(receiver, amount - shortBy);
        if (attemptReentry) {
            (bool ok,) = msg.sender.call(abi.encodeCall(ScheduledOneShot4626.finalizeExit, ()));
            reentryBlocked = !ok;
        }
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
                for {} 1 {} {}
            }
        }
        if (statusFault == 3) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
        return (unlock[account], pending[account]);
    }

    function setStatusFault(uint8 value) external {
        statusFault = value;
    }

    function setClaimFault(uint8 value) external {
        claimFault = value;
    }

    function setRequestFaults(bool malformed, bool mismatch) external {
        requestMalformed = malformed;
        requestMismatch = mismatch;
    }

    function setAttemptReentry(bool value) external {
        attemptReentry = value;
    }

    function setZeroPayout(bool value) external {
        zeroPayout = value;
    }

    function setShortBy(uint256 value) external {
        shortBy = value;
    }

    function setBurnChildAssetOnRequest(bool value) external {
        burnChildAssetOnRequest = value;
    }

    function setBurnActiveSharesOnClaim(bool value) external {
        burnActiveSharesOnClaim = value;
    }

    function distort(address account, uint256 unlockAt, uint256 pendingAssets) external {
        unlock[account] = unlockAt;
        pending[account] = pendingAssets;
    }

    function donateShares(address account, uint256 shares) external {
        _mint(account, shares);
    }

    function confiscateShares(address account, uint256 shares) external {
        _burn(account, shares);
    }
}

contract SOSRawDeployer {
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
            new ScheduledOneShot4626(
                familyId, familyVersion, controller, venue, terminalAsset, capabilities, finalityProfileHash
            )
        );
    }
}

contract ScheduledOneShot4626FamilyTest is Test {
    bytes32 internal constant FAMILY_ID = keccak256("scheduled-one-shot-test");
    uint64 internal constant FAMILY_VERSION = 1;
    address internal constant ALICE = address(0xA11CE);
    address internal constant KEEPER = address(0xB0B);
    uint256 internal constant REQUEST_GAS_CEILING = 500_000;
    uint256 internal constant FINALIZE_GAS_CEILING = 350_000;

    SOSToken internal asset;
    SOSVenue internal venue;
    ScheduledOneShot4626Factory internal factory;
    ScheduledOneShot4626 internal terminal;
    IAsyncExitLedger internal ledger;

    function setUp() public {
        asset = new SOSToken();
        venue = new SOSVenue(asset);
        factory = new ScheduledOneShot4626Factory(FAMILY_ID, FAMILY_VERSION);
        terminal = ScheduledOneShot4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        asset.mint(address(this), 1000e18);
        asset.approve(address(terminal), type(uint256).max);
    }

    function test_Create2ProvenanceLedgerAndLookalikes() public {
        SOSVenue secondVenue = new SOSVenue(asset);
        address predicted = factory.predictTerminal(address(this), address(secondVenue), address(asset));
        address child = factory.createTerminal(address(this), address(secondVenue), address(asset));
        bytes32 hash = factory.configurationHash(address(this), address(secondVenue), address(asset));
        assertEq(child, predicted);
        assertEq(factory.terminalFor(hash), child);
        assertEq(factory.terminalRuntimeCodehash(child), child.codehash);
        assertTrue(factory.isFactoryTerminal(child));
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626Factory.TerminalAlreadyExists.selector, hash, child));
        factory.createTerminal(address(this), address(secondVenue), address(asset));

        IScheduledOneShot4626.Binding memory facts = ScheduledOneShot4626(child).binding();
        assertEq(facts.controller, address(this));
        assertEq(IAsyncExitLedger(facts.asyncExitLedger).vault(), child);
        assertEq(facts.venueRuntimeCodehash, address(secondVenue).codehash);
        assertTrue(ScheduledOneShot4626(child).conforms(facts));

        ScheduledOneShot4626Factory foreign = new ScheduledOneShot4626Factory(FAMILY_ID, FAMILY_VERSION);
        address foreignChild = foreign.createTerminal(address(this), address(venue), address(asset));
        SOSRawDeployer raw = new SOSRawDeployer();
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
        assertEq(IScheduledOneShotVenue.request.selector, bytes4(keccak256("request(uint256)")));
        assertEq(IScheduledOneShotVenue.claim.selector, bytes4(keccak256("claim(address)")));
        assertEq(IScheduledOneShotVenue.status.selector, bytes4(keccak256("status(address)")));
        assertEq(terminal.capabilities(), 0x03);
        assertEq(terminal.intermediateAsset(), address(0));
        assertEq(terminal.bridgeAsset(), address(0));
    }

    function test_ControllerOnlyDepositAndRequest() public {
        asset.mint(ALICE, 10e18);
        vm.startPrank(ALICE);
        asset.approve(address(terminal), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.UnauthorizedController.selector, ALICE));
        terminal.deposit(1e18, ALICE);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.UnauthorizedController.selector, ALICE));
        terminal.requestExit(1e18, 1e18);
        vm.stopPrank();
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.InvalidReceiver.selector, ALICE));
        terminal.deposit(1e18, ALICE);
    }

    function test_WrapperRightsCannotTransferOrApprove() public {
        _deposit(10e18);
        vm.expectRevert(ScheduledOneShot4626.SharesNotTransferable.selector);
        terminal.transfer(ALICE, 1);
        vm.expectRevert(ScheduledOneShot4626.SharesNotTransferable.selector);
        terminal.approve(ALICE, 1);
        vm.expectRevert(ScheduledOneShot4626.SharesNotTransferable.selector);
        terminal.transferFrom(address(this), ALICE, 1);
    }

    function test_DepositAndRequestRetireExactSharesAndOpenDurableTicket() public {
        _deposit(100e18);
        assertEq(terminal.totalSupply(), 100e18);
        assertEq(terminal.authenticatedInnerShares(), 100e18);
        assertEq(venue.balanceOf(address(terminal)), 100e18);
        assertEq(asset.allowance(address(terminal), address(venue)), 0);

        (uint256 ticketId, bytes32 key) = terminal.requestExit(40e18, 35e18);
        assertEq(venue.balanceOf(address(terminal)), 60e18);
        assertEq(terminal.totalSupply(), 60e18);
        assertEq(terminal.authenticatedInnerShares(), 60e18);
        assertEq(terminal.activeTicketId(), ticketId);
        assertEq(terminal.activeExternalKey(), key);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(ticketId);
        assertEq(facts.retiredReceiptUnits, 40e18);
        assertEq(facts.reservedPrincipalBasis, 35e18);
        assertEq(facts.staleAt, 0, "local timing must not erase claim rights");
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.PENDING));
    }

    function test_OneActiveRequestBlocksNativeClockReset() public {
        _deposit(100e18);
        terminal.requestExit(40e18, 40e18);
        uint256 unlockBefore = venue.unlock(address(terminal));
        vm.warp(block.timestamp + 2 hours);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.ActiveRequest.selector, 1));
        terminal.requestExit(10e18, 10e18);
        assertEq(venue.unlock(address(terminal)), unlockBefore);
        assertEq(venue.requestCalls(), 1);
    }

    function test_ThirdPartyRequestCannotPoisonChildNativeSlot() public {
        _deposit(100e18);
        terminal.requestExit(40e18, 40e18);
        uint256 childUnlock = venue.unlock(address(terminal));

        asset.mint(ALICE, 1e18);
        vm.startPrank(ALICE);
        asset.approve(address(venue), 1e18);
        venue.deposit(1e18, ALICE);
        venue.request(1e18);
        vm.stopPrank();

        assertEq(venue.unlock(address(terminal)), childUnlock);
        assertEq(venue.pending(address(terminal)), 40e18);
        assertEq(venue.pending(ALICE), 1e18);
    }

    function test_RepeatedSettledRequestsUseUniqueEpochKeys() public {
        _deposit(100e18);
        (uint256 firstTicket, bytes32 firstKey) = terminal.requestExit(20e18, 20e18);
        _mature();
        terminal.finalizeExit();
        _deposit(20e18);
        (uint256 secondTicket, bytes32 secondKey) = terminal.requestExit(20e18, 20e18);
        assertEq(firstTicket, 1);
        assertEq(secondTicket, 2);
        assertNotEq(firstKey, secondKey);
        assertTrue(ledger.externalKeyUsed(address(venue), firstKey));
        assertTrue(ledger.externalKeyUsed(address(venue), secondKey));
    }

    function test_PrematureFinalizeDoesNotCallVenueOrAlterTicket() public {
        _deposit(40e18);
        terminal.requestExit(40e18, 40e18);
        uint256 unlockAt = venue.unlock(address(terminal));
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.RequestNotMature.selector, unlockAt, block.timestamp)
        );
        terminal.finalizeExit();
        assertEq(terminal.activeTicketId(), 1);
        assertEq(uint8(ledger.ticket(1).state), uint8(IAsyncExitLedger.State.PENDING));
    }

    function test_FailedMalformedAndGasGriefedFinalizeLeaveRightsLive() public {
        _deposit(90e18);
        terminal.requestExit(90e18, 90e18);
        _mature();

        venue.setClaimFault(1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.ExternalCallFailed.selector, IScheduledOneShotVenue.claim.selector
            )
        );
        terminal.finalizeExit();
        _assertLive(90e18);

        venue.setClaimFault(0);
        venue.setStatusFault(3);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.MalformedReturn.selector, IScheduledOneShotVenue.status.selector, 32
            )
        );
        terminal.finalizeExit();
        venue.setStatusFault(2);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.ExternalCallFailed.selector, IScheduledOneShotVenue.status.selector
            )
        );
        terminal.finalizeExit{gas: 500_000}();
        venue.setStatusFault(0);
        _assertLive(90e18);

        venue.setClaimFault(2);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.MalformedReturn.selector, IScheduledOneShotVenue.claim.selector, 32
            )
        );
        terminal.finalizeExit();
        _assertLive(90e18);
    }

    function test_PartialFinalizeRollsBackTransferAndNativeProgress() public {
        _deposit(80e18);
        terminal.requestExit(80e18, 80e18);
        _mature();
        venue.setClaimFault(3);
        uint256 venueAssetsBefore = asset.balanceOf(address(venue));
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.NativeRequestNotTerminal.selector, block.timestamp, 40e18)
        );
        terminal.finalizeExit();
        assertEq(asset.balanceOf(address(venue)), venueAssetsBefore);
        _assertLive(80e18);
    }

    function test_FinalizeCannotConsumeRemainingActiveInnerShares() public {
        _deposit(100e18);
        terminal.requestExit(40e18, 40e18);
        _mature();
        venue.setBurnActiveSharesOnClaim(true);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.InvalidInnerShareDelta.selector, 60e18, 0));
        terminal.finalizeExit();
        assertEq(venue.balanceOf(address(terminal)), 60e18);
        _assertLive(40e18);
    }

    function test_PreexistingActiveShareLossCannotBlockPendingRecovery() public {
        _deposit(100e18);
        terminal.requestExit(40e18, 40e18);
        venue.confiscateShares(address(terminal), 60e18);
        _mature();
        (, uint256 receipt) = terminal.finalizeExit();
        assertEq(receipt, 40e18);
        assertEq(uint8(ledger.ticket(1).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.authenticatedInnerShares(), 60e18, "separate active-share loss remains visible");
        assertEq(venue.balanceOf(address(terminal)), 0);
    }

    function test_PermissionlessFinalizeUsesChildCustodyAndPaysOnlyController() public {
        _deposit(75e18);
        terminal.requestExit(75e18, 70e18);
        _mature();
        uint256 controllerBefore = asset.balanceOf(address(this));
        vm.prank(KEEPER);
        (uint256 ticketId, uint256 receipt) = terminal.finalizeExit();
        assertEq(ticketId, 1);
        assertEq(receipt, 75e18);
        assertEq(asset.balanceOf(address(this)) - controllerBefore, 75e18);
        assertEq(asset.balanceOf(KEEPER), 0);
        assertEq(asset.balanceOf(address(terminal)), 0);
        assertEq(terminal.activeTicketId(), 0);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(facts.realizedYield, 5e18);
        assertEq(facts.realizedLoss, 0);
    }

    function test_ObjectivelyTerminalZeroOrShortReceiptSettlesAndClassifiesLoss() public {
        _deposit(60e18);
        terminal.requestExit(60e18, 60e18);
        _mature();
        venue.setZeroPayout(true);
        (, uint256 receipt) = terminal.finalizeExit();
        assertEq(receipt, 0);
        IAsyncExitLedger.Ticket memory facts = ledger.ticket(1);
        assertEq(uint8(facts.state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(facts.realizedLoss, 60e18);

        _deposit(60e18);
        terminal.requestExit(60e18, 60e18);
        _mature();
        venue.setZeroPayout(false);
        venue.setShortBy(7e18);
        (, receipt) = terminal.finalizeExit();
        assertEq(receipt, 53e18);
        facts = ledger.ticket(2);
        assertEq(facts.realizedLoss, 7e18);
    }

    function test_StatusMutationCannotForgeDifferentRequestAndReplayFails() public {
        _deposit(50e18);
        terminal.requestExit(50e18, 50e18);
        _mature();
        venue.distort(address(terminal), block.timestamp, 49e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.NativeRequestChanged.selector, block.timestamp, block.timestamp, 50e18, 49e18
            )
        );
        terminal.finalizeExit();
        venue.distort(address(terminal), block.timestamp, 50e18);
        terminal.finalizeExit();
        vm.expectRevert(ScheduledOneShot4626.NoActiveRequest.selector);
        terminal.finalizeExit();
    }

    function test_DonationsAreInertAndTaxedMovementRollsBack() public {
        _deposit(100e18);
        asset.mint(address(terminal), 7e18);
        venue.donateShares(address(terminal), 9e18);
        assertEq(terminal.totalAssets(), 100e18);
        terminal.requestExit(40e18, 40e18);
        assertEq(venue.balanceOf(address(terminal)), 69e18);
        _mature();
        asset.setTaxed(true);
        vm.expectPartialRevert(ScheduledOneShot4626.InvalidTerminalAssetDelta.selector);
        terminal.finalizeExit();
        _assertLive(40e18);
        asset.setTaxed(false);
        terminal.finalizeExit();
        assertEq(asset.balanceOf(address(terminal)), 7e18, "raw donation must remain outside receipt");

        asset.setTaxed(true);
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.InvalidTerminalAssetDelta.selector, 10e18, 10e18 - 1)
        );
        terminal.deposit(10e18, address(this));
    }

    function test_ReentrancyIsBlockedAcrossDepositRequestAndFinalize() public {
        venue.setAttemptReentry(true);
        _deposit(30e18);
        assertTrue(venue.reentryBlocked());
        terminal.requestExit(30e18, 30e18);
        assertTrue(venue.reentryBlocked());
        _mature();
        terminal.finalizeExit();
        assertTrue(venue.reentryBlocked());
    }

    function test_RequestMalformedOrMismatchedReturnRollsBackNativeRequest() public {
        _deposit(40e18);
        venue.setRequestFaults(true, false);
        vm.expectRevert(
            abi.encodeWithSelector(
                ScheduledOneShot4626.MalformedReturn.selector, IScheduledOneShotVenue.request.selector, 1
            )
        );
        terminal.requestExit(40e18, 40e18);
        assertEq(venue.pending(address(terminal)), 0);
        venue.setRequestFaults(false, true);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.NativeRequestMismatch.selector, 40e18 + 1, 40e18));
        terminal.requestExit(40e18, 40e18);
        assertEq(venue.pending(address(terminal)), 0);
    }

    function test_RequestUnchangedBalanceCheckRejectsDecrease() public {
        _deposit(10e18);
        asset.mint(address(terminal), 1);
        venue.setBurnChildAssetOnRequest(true);
        vm.expectRevert(abi.encodeWithSelector(ScheduledOneShot4626.InvalidTerminalAssetDelta.selector, 0, 1));
        terminal.requestExit(10e18, 10e18);
        assertEq(asset.balanceOf(address(terminal)), 1);
        assertEq(terminal.totalSupply(), 10e18);
        assertEq(venue.pending(address(terminal)), 0);
    }

    function test_RuntimeIdentityChangeClosesExecution() public {
        _deposit(10e18);
        bytes32 expected = terminal.venueRuntimeCodehash();
        vm.etch(address(venue), hex"00");
        vm.expectRevert(
            abi.encodeWithSelector(ScheduledOneShot4626.VenueRuntimeChanged.selector, expected, address(venue).codehash)
        );
        terminal.requestExit(10e18, 10e18);
    }

    function test_Gas_ColdRequestAndFinalize() public {
        _deposit(100e18);
        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(ledger));
        uint256 beforeGas = gasleft();
        terminal.requestExit(100e18, 100e18);
        uint256 requestGas = beforeGas - gasleft();
        emit log_named_uint("Scheduled one-shot cold request gas", requestGas);
        assertLt(requestGas, REQUEST_GAS_CEILING);

        _mature();
        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(ledger));
        beforeGas = gasleft();
        terminal.finalizeExit();
        uint256 finalizeGas = beforeGas - gasleft();
        emit log_named_uint("Scheduled one-shot cold finalize gas", finalizeGas);
        assertLt(finalizeGas, FINALIZE_GAS_CEILING);
    }

    function _deposit(uint256 amount) private {
        terminal.deposit(amount, address(this));
    }

    function _mature() private {
        vm.warp(venue.unlock(address(terminal)));
    }

    function _assertLive(uint256 pendingAmount) private view {
        assertEq(terminal.activeTicketId(), 1);
        assertEq(venue.pending(address(terminal)), pendingAmount);
        assertEq(uint8(ledger.ticket(1).state), uint8(IAsyncExitLedger.State.PENDING));
    }
}
