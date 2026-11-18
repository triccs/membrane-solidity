// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {IPushStreamingVenue} from "../contracts/interfaces/IPushStreamingVenue.sol";
import {PushStreaming4626} from "../contracts/vaults/PushStreaming4626.sol";
import {
    PushStreaming4626Factory,
    PushStreaming4626InitCodeStore
} from "../contracts/vaults/PushStreaming4626Factory.sol";

contract PSToken is ERC20 {
    bool public taxed;
    address public reentryFrom;
    address public reentryTo;
    address public reentryTarget;
    bool public reentryBlocked;
    bytes4 public reentrySelector;
    bool private _inCallback;

    constructor() ERC20("Push Asset", "PUSH") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        _burn(from, amount);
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
            (bool ok, bytes memory reason) = reentryTarget.call(abi.encodeCall(PushStreaming4626.checkpointExit, ()));
            _inCallback = false;
            reentryBlocked = !ok;
            if (reason.length >= 4) {
                bytes4 selector;
                assembly ("memory-safe") { selector := mload(add(reason, 0x20)) }
                reentrySelector = selector;
            }
        }
    }
}

contract PSVenue is ERC4626, IPushStreamingVenue {
    struct Request {
        uint256 remaining;
        uint256 paid;
        bool terminal;
        uint256 reserved;
    }
    mapping(address => mapping(uint256 => Request)) public requests;
    uint256 public nextId = 1;
    uint256 public totalReserved;
    uint256 public immediatePhysical;
    uint256 public immediateCounter;
    uint256 public immediateRemaining;
    bool public immediateRemainingConfigured;
    bool public immediateTerminal;
    uint8 public requestFault;
    uint8 public statusFault;
    bool public mutateSharesOnRequest;
    bool public mutateControllerOnRequest;

    constructor(IERC20 asset_) ERC20("Push Venue", "PSV") ERC4626(asset_) {}

    function totalAssets() public view override returns (uint256) {
        uint256 physical = IERC20(asset()).balanceOf(address(this));
        return physical > totalReserved ? physical - totalReserved : 0;
    }

    function request(uint256 shares) external returns (uint256 requestId) {
        if (requestFault == 1) revert("request fault");
        if (requestFault == 2) {
            assembly ("memory-safe") {
                mstore8(0, 1)
                return(0, 1)
            }
        }
        if (requestFault == 3) assembly ("memory-safe") { for {} 1 {} {} }
        requestId = requestFault == 4 ? 0 : nextId++;
        uint256 reserved = previewRedeem(shares);
        _burn(msg.sender, mutateSharesOnRequest && shares != 0 ? shares - 1 : shares);
        Request storage r = requests[msg.sender][requestId];
        r.paid = immediateCounter;
        r.reserved = reserved;
        totalReserved += reserved;
        if (immediateTerminal) {
            r.terminal = true;
            totalReserved -= reserved;
            r.reserved = 0;
        } else {
            r.remaining = immediateRemainingConfigured ? immediateRemaining : shares;
            uint256 progressed = shares > r.remaining ? shares - r.remaining : 0;
            uint256 released = Math.mulDiv(reserved, progressed, shares);
            r.reserved -= released;
            totalReserved -= released;
        }
        if (immediatePhysical != 0) IERC20(asset()).transfer(msg.sender, immediatePhysical);
        if (mutateControllerOnRequest) IERC20(asset()).transfer(msg.sender, 1);
    }

    function status(address account, uint256 requestId)
        external
        view
        returns (uint256 remainingUnits, uint256 cumulativePaid, bool terminal)
    {
        if (statusFault == 1) revert("status fault");
        if (statusFault == 2) assembly ("memory-safe") { for {} 1 {} {} }
        Request memory r = requests[account][requestId];
        if (statusFault == 3) {
            assembly ("memory-safe") {
                mstore(0, 1)
                return(0, 32)
            }
        }
        if (statusFault == 4) {
            assembly ("memory-safe") {
                mstore(0, mload(r))
                mstore(32, mload(add(r, 32)))
                mstore(64, 2)
                return(0, 96)
            }
        }
        return (r.remaining, r.paid, r.terminal);
    }

    function push(address account, uint256 id, uint256 physical, uint256 counter, uint256 remaining, bool terminal)
        external
    {
        Request storage r = requests[account][id];
        uint256 oldRemaining = r.remaining;
        r.paid += counter;
        r.remaining = remaining;
        uint256 released = terminal
            ? r.reserved
            : Math.mulDiv(r.reserved, oldRemaining > remaining ? oldRemaining - remaining : 0, oldRemaining);
        r.reserved -= released;
        totalReserved -= released;
        if (terminal) {
            r.terminal = true;
            totalReserved -= r.reserved;
            r.reserved = 0;
        }
        if (physical != 0) IERC20(asset()).transfer(account, physical);
    }

    function distort(address account, uint256 id, uint256 remaining, uint256 paid, bool terminal) external {
        Request storage r = requests[account][id];
        r.remaining = remaining;
        r.paid = paid;
        r.terminal = terminal;
    }

    function setImmediate(uint256 physical, uint256 counter, bool terminal) external {
        immediatePhysical = physical;
        immediateCounter = counter;
        immediateTerminal = terminal;
    }

    function setImmediateRemaining(uint256 remaining) external {
        immediateRemaining = remaining;
        immediateRemainingConfigured = true;
    }

    function setNextId(uint256 value) external {
        nextId = value;
    }

    function setRequestFault(uint8 value) external {
        requestFault = value;
    }

    function setStatusFault(uint8 value) external {
        statusFault = value;
    }

    function setRequestMutations(bool shares, bool controllerAssets) external {
        mutateSharesOnRequest = shares;
        mutateControllerOnRequest = controllerAssets;
    }

    function rawTransfer(address to, uint256 amount) external {
        IERC20(asset()).transfer(to, amount);
    }

    function confiscateShares(address account, uint256 amount) external {
        _burn(account, amount);
    }

    function donateShares(address account, uint256 amount) external {
        _mint(account, amount);
    }

    function reservedFor(address account, uint256 requestId) external view returns (uint256) {
        return requests[account][requestId].reserved;
    }
}

contract PushStreaming4626FamilyTest is Test {
    bytes32 internal constant FAMILY_ID = keccak256("PUSH_STREAMING_V1");
    uint64 internal constant FAMILY_VERSION = 1;
    address internal constant ALICE = address(0xA11CE);
    uint256 internal constant REQUEST_GAS_CEILING = 750_000;
    uint256 internal constant CHECKPOINT_GAS_CEILING = 260_000;

    PSToken internal asset;
    PSVenue internal venue;
    PushStreaming4626Factory internal factory;
    PushStreaming4626 internal terminal;
    IAsyncExitLedger internal ledger;

    function setUp() public {
        asset = new PSToken();
        venue = new PSVenue(asset);
        factory = _newFactory();
        terminal = PushStreaming4626(factory.createTerminal(address(this), address(venue), address(asset)));
        ledger = IAsyncExitLedger(terminal.asyncExitLedger());
        asset.mint(address(this), 1000e18);
        asset.approve(address(terminal), type(uint256).max);
        terminal.deposit(100e18, address(this));
    }

    function test_ProvenancePredictionBindingAndPermanentFactoryMapping() public {
        bytes32 configHash = factory.configurationHash(address(this), address(venue), address(asset));
        assertEq(factory.predictTerminal(address(this), address(venue), address(asset)), address(terminal));
        assertEq(factory.terminalFor(configHash), address(terminal));
        assertTrue(factory.isFactoryTerminal(address(terminal)));
        assertTrue(terminal.conforms(terminal.binding()));
        vm.expectPartialRevert(PushStreaming4626Factory.TerminalAlreadyExists.selector);
        factory.createTerminal(address(this), address(venue), address(asset));
    }

    function test_ExactAbiCapabilitiesOwnerlessAndStores() public view {
        assertEq(IPushStreamingVenue.request.selector, bytes4(keccak256("request(uint256)")));
        assertEq(IPushStreamingVenue.status.selector, bytes4(keccak256("status(address,uint256)")));
        assertEq(terminal.capabilities(), 0x11);
        assertEq(terminal.intermediateAsset(), address(0));
        assertEq(terminal.bridgeAsset(), address(0));
        assertEq(ledger.vault(), address(terminal));
        assertGt(factory.initCodeStore().code.length, 1);
        assertGt(factory.initCodeStoreTail().code.length, 1);
    }

    function test_FactoryRejectsWrongTemplateAndMutatedSentinel() public {
        bytes memory template = type(PushStreaming4626).creationCode;
        uint256 split = template.length / 2;
        PushStreaming4626InitCodeStore head = new PushStreaming4626InitCodeStore(_slice(template, 0, split));
        PushStreaming4626InitCodeStore tail =
            new PushStreaming4626InitCodeStore(_slice(template, split, template.length));
        bytes memory wrong = _slice(template, split, template.length);
        wrong[0] = bytes1(uint8(wrong[0]) ^ 1);
        PushStreaming4626InitCodeStore wrongTail = new PushStreaming4626InitCodeStore(wrong);
        vm.expectPartialRevert(PushStreaming4626Factory.InvalidTemplate.selector);
        new PushStreaming4626Factory(FAMILY_ID, FAMILY_VERSION, address(head), address(wrongTail));

        vm.etch(address(tail), hex"01");
        vm.expectPartialRevert(PushStreaming4626Factory.InvalidInitCodeStore.selector);
        new PushStreaming4626Factory(FAMILY_ID, FAMILY_VERSION, address(head), address(tail));
    }

    function test_ControllerOnlyDepositAndRequestPermissionlessCheckpoint() public {
        vm.startPrank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(PushStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.deposit(1, ALICE);
        vm.expectRevert(abi.encodeWithSelector(PushStreaming4626.UnauthorizedController.selector, ALICE));
        terminal.requestExit(1, 1);
        vm.stopPrank();
        (, uint256 id,,) = terminal.requestExit(20e18, 20e18);
        venue.push(address(terminal), id, 20e18, 20e18, 0, true);
        vm.prank(ALICE);
        terminal.checkpointExit();
    }

    function test_RequestOneLiveExactRetirementAndPermanentIds() public {
        (uint256 firstTicket, uint256 firstId,,) = terminal.requestExit(20e18, 20e18);
        assertEq(terminal.totalSupply(), 80e18);
        assertEq(terminal.authenticatedInnerShares(), 80e18);
        assertTrue(terminal.nativeRequestUsed(firstId));
        vm.expectRevert(abi.encodeWithSelector(PushStreaming4626.ActiveRequest.selector, firstTicket));
        terminal.requestExit(1, 1);
        venue.push(address(terminal), firstId, 20e18, 20e18, 0, true);
        terminal.checkpointExit();
        terminal.deposit(20e18, address(this));
        venue.setNextId(firstId);
        vm.expectRevert(abi.encodeWithSelector(PushStreaming4626.NativeRequestAlreadyUsed.selector, firstId));
        terminal.requestExit(20e18, 20e18);
    }

    function test_ImmediatePartialAndTerminalPush() public {
        venue.setImmediate(10e18, 10e18, false);
        venue.setImmediateRemaining(30e18);
        uint256 beforeBalance = asset.balanceOf(address(this));
        (uint256 ticket, uint256 id, uint256 receipt, bool done) = terminal.requestExit(40e18, 40e18);
        assertFalse(done);
        assertEq(receipt, 10e18);
        assertEq(terminal.activeRemainingUnits(), 30e18);
        assertEq(asset.balanceOf(address(this)), beforeBalance + 10e18);
        assertEq(ledger.ticket(ticket).cumulativeTerminalReceipts, 10e18);
        venue.push(address(terminal), id, 30e18, 30e18, 0, true);
        terminal.checkpointExit();

        venue.setImmediate(15e18, 15e18, true);
        (uint256 second,, uint256 secondReceipt, bool secondDone) = terminal.requestExit(20e18, 20e18);
        assertTrue(secondDone);
        assertEq(secondReceipt, 15e18);
        assertEq(uint8(ledger.ticket(second).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(ledger.ticket(second).realizedLoss, 5e18);
    }

    function test_MultiPushPartialUnclassifiedUntilObjectiveTerminal() public {
        uint256 activeBefore = terminal.totalAssets();
        (uint256 ticket, uint256 id,,) = terminal.requestExit(60e18, 55e18);
        assertEq(terminal.totalAssets(), activeBefore - 60e18);
        venue.push(address(terminal), id, 20e18, 20e18, 40e18, false);
        terminal.checkpointExit();
        IAsyncExitLedger.Ticket memory partialFacts = ledger.ticket(ticket);
        assertEq(uint8(partialFacts.state), uint8(IAsyncExitLedger.State.PARTIALLY_CLAIMED));
        assertEq(partialFacts.realizedLoss, 0);
        assertEq(partialFacts.realizedYield, 0);
        venue.push(address(terminal), id, 35e18, 35e18, 0, true);
        terminal.checkpointExit();
        assertEq(uint8(ledger.ticket(ticket).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(ledger.ticket(ticket).realizedLoss, 0);
    }

    function test_ZeroPaymentRemainingReductionIsObjectiveProgress() public {
        (uint256 ticket, uint256 id,,) = terminal.requestExit(20e18, 20e18);
        venue.push(address(terminal), id, 0, 0, 10e18, false);
        terminal.checkpointExit();
        assertEq(terminal.receiptIndex(), 0);
        assertEq(terminal.activeRemainingUnits(), 10e18);
        venue.push(address(terminal), id, 0, 0, 0, true);
        terminal.checkpointExit();
        assertEq(ledger.ticket(ticket).realizedLoss, 20e18);
    }

    function test_CumulativePaidSoleAuthorityAndAmbientExcessInert() public {
        terminal.requestExit(20e18, 20e18);
        uint256 id = terminal.activeNativeRequestId();
        venue.rawTransfer(address(terminal), 7e18);
        venue.push(address(terminal), id, 10e18, 5e18, 15e18, false);
        uint256 beforeBalance = asset.balanceOf(address(this));
        terminal.checkpointExit();
        assertEq(asset.balanceOf(address(this)), beforeBalance + 5e18);
        assertEq(asset.balanceOf(address(terminal)), 12e18);
        assertEq(terminal.inertTerminalBalance(), 12e18);
        venue.push(address(terminal), id, 0, 5e18, 10e18, false);
        vm.expectPartialRevert(PushStreaming4626.InsufficientPhysicalReceipt.selector);
        terminal.checkpointExit();
    }

    function test_DonationWithoutCounterIncrementNeverBecomesReceipt() public {
        (, uint256 id,,) = terminal.requestExit(20e18, 20e18);
        uint256 controllerBefore = asset.balanceOf(address(this));
        asset.mint(address(terminal), 7e18);
        vm.expectRevert(PushStreaming4626.NoObjectiveProgress.selector);
        terminal.checkpointExit();

        venue.push(address(terminal), id, 0, 0, 10e18, false);
        terminal.checkpointExit();
        assertEq(asset.balanceOf(address(this)), controllerBefore);
        assertEq(asset.balanceOf(address(terminal)), 7e18);
        assertEq(terminal.inertTerminalBalance(), 7e18);
        assertEq(terminal.activeCumulativePaid(), 0);
    }

    function test_InvalidVenueCounterFailsClosedUntilPhysicalSolvencyButDoesNotAuthenticateSender() public {
        (, uint256 id,,) = terminal.requestExit(20e18, 20e18);
        // This hostile fixture violates the activation prerequisite by advancing its counter without paying.
        // A later arbitrary balance can satisfy custody solvency, but the wrapper still cannot identify its sender;
        // the direct immutable venue counter remains the sole attribution authority.
        venue.push(address(terminal), id, 0, 10e18, 10e18, false);
        vm.expectPartialRevert(PushStreaming4626.InsufficientPhysicalReceipt.selector);
        terminal.checkpointExit();
        assertEq(terminal.activeCumulativePaid(), 0);
        asset.mint(address(terminal), 10e18);
        uint256 beforeBalance = asset.balanceOf(address(this));
        terminal.checkpointExit();
        assertEq(asset.balanceOf(address(this)), beforeBalance + 10e18);
        assertEq(terminal.activeCumulativePaid(), 10e18);
    }

    function test_NonParPendingBasisExclusionAndLiveDepositAcrossYieldAndLoss() public {
        asset.mint(address(venue), 100e18);
        uint256 navAfterYield = terminal.totalAssets();
        assertGt(navAfterYield, 100e18);

        uint256 expectedReserve = venue.previewRedeem(40e18);
        (, uint256 id,,) = terminal.requestExit(40e18, expectedReserve);
        assertEq(venue.reservedFor(address(terminal), id), expectedReserve);
        assertEq(venue.totalReserved(), expectedReserve);
        assertEq(terminal.totalAssets(), venue.previewRedeem(terminal.authenticatedInnerShares()));
        uint256 navBeforeLoss = terminal.totalAssets();

        asset.burn(address(venue), 15e18);
        uint256 navAfterLoss = terminal.totalAssets();
        assertLt(navAfterLoss, navBeforeLoss);

        uint256 expectedMint = venue.previewDeposit(20e18);
        uint256 minted = terminal.deposit(20e18, address(this));
        assertEq(minted, expectedMint);
        assertEq(terminal.authenticatedInnerShares(), 60e18 + expectedMint);

        uint256 activeVenueAssetsBefore = venue.totalAssets();
        uint256 reserveBefore = venue.reservedFor(address(terminal), id);
        uint256 proportionalUnderlying = Math.mulDiv(reserveBefore, 20e18, 40e18);
        venue.push(address(terminal), id, proportionalUnderlying, proportionalUnderlying, 20e18, false);
        assertEq(venue.reservedFor(address(terminal), id), reserveBefore - proportionalUnderlying);
        assertEq(venue.totalAssets(), activeVenueAssetsBefore);
        terminal.checkpointExit();
        assertEq(terminal.totalAssets(), venue.previewRedeem(terminal.authenticatedInnerShares()));
    }

    function test_LiveDepositUsesOnlyActiveNavAndPendingOrDonationsStayOutside() public {
        assertEq(terminal.totalAssets(), 100e18);
        (, uint256 id,,) = terminal.requestExit(40e18, 40e18);
        assertEq(terminal.totalAssets(), 60e18);
        venue.push(address(terminal), id, 10e18, 10e18, 30e18, false);
        assertEq(terminal.totalAssets(), 60e18);
        uint256 minted = terminal.deposit(20e18, address(this));
        assertEq(minted, 20e18);
        assertEq(terminal.totalAssets(), 80e18);
        assertEq(venue.balanceOf(address(terminal)), 80e18);
        terminal.checkpointExit();
        assertEq(terminal.totalAssets(), 80e18);

        asset.mint(address(venue), 9e18);
        venue.donateShares(address(terminal), 9e18);
        assertEq(terminal.authenticatedInnerShares(), 80e18);
        assertEq(venue.balanceOf(address(terminal)), 89e18);
        assertEq(terminal.totalAssets(), venue.previewRedeem(80e18));
    }

    function test_StatusMonotonicityTerminalEquivalenceAndNoProgress() public {
        (, uint256 id,,) = terminal.requestExit(20e18, 20e18);
        venue.distort(address(terminal), id, 21e18, 0, false);
        vm.expectPartialRevert(PushStreaming4626.NativeRemainingIncreased.selector);
        terminal.checkpointExit();
        venue.distort(address(terminal), id, 20e18, 1, true);
        vm.expectPartialRevert(PushStreaming4626.InvalidNativeTerminalState.selector);
        terminal.checkpointExit();
        venue.distort(address(terminal), id, 0, 1, false);
        vm.expectPartialRevert(PushStreaming4626.InvalidNativeTerminalState.selector);
        terminal.checkpointExit();
        venue.distort(address(terminal), id, 20e18, 0, false);
        vm.expectRevert(PushStreaming4626.NoObjectiveProgress.selector);
        terminal.checkpointExit();
        venue.distort(address(terminal), id, 19e18, 0, false);
        terminal.checkpointExit();
        asset.mint(address(terminal), 10);
        venue.distort(address(terminal), id, 18e18, 10, false);
        terminal.checkpointExit();
        venue.distort(address(terminal), id, 17e18, 9, false);
        vm.expectPartialRevert(PushStreaming4626.NativeCumulativeDecreased.selector);
        terminal.checkpointExit();
        venue.distort(address(terminal), id, 17e18, type(uint256).max, false);
        vm.expectPartialRevert(PushStreaming4626.InsufficientPhysicalReceipt.selector);
        terminal.checkpointExit();
        venue.distort(address(terminal), id, 16e18, 10, false);
        terminal.checkpointExit();
        venue.distort(address(terminal), id, 15e18, 10, false);
        terminal.checkpointExit();
    }

    function test_RequestMalformedGasZeroIdAndMutationsFullyRollback() public {
        for (uint8 fault = 1; fault <= 4; ++fault) {
            venue.setRequestFault(fault);
            if (fault == 2) vm.expectPartialRevert(PushStreaming4626.MalformedReturn.selector);
            else if (fault == 4) vm.expectPartialRevert(PushStreaming4626.InvalidNativeRequestId.selector);
            else vm.expectPartialRevert(PushStreaming4626.ExternalCallFailed.selector);
            if (fault == 3) terminal.requestExit{gas: 500_000}(20e18, 20e18);
            else terminal.requestExit(20e18, 20e18);
            assertEq(terminal.activeTicketId(), 0);
            assertEq(terminal.totalSupply(), 100e18);
        }
        venue.setRequestFault(0);
        venue.setRequestMutations(true, false);
        vm.expectPartialRevert(PushStreaming4626.InvalidInnerShareDelta.selector);
        terminal.requestExit(20e18, 20e18);
        venue.setRequestMutations(false, false);
        venue.setStatusFault(3);
        vm.expectPartialRevert(PushStreaming4626.MalformedReturn.selector);
        terminal.requestExit(20e18, 20e18);
        assertEq(terminal.activeTicketId(), 0);
        assertEq(terminal.totalSupply(), 100e18);
    }

    function test_RequestRejectsNonterminalZeroAndRemainingAboveRetiredShares() public {
        venue.setImmediateRemaining(0);
        vm.expectPartialRevert(PushStreaming4626.InvalidNativeTerminalState.selector);
        terminal.requestExit(20e18, 20e18);
        assertEq(terminal.totalSupply(), 100e18);

        venue.setImmediateRemaining(21e18);
        vm.expectPartialRevert(PushStreaming4626.NativeRequestNotOpened.selector);
        terminal.requestExit(20e18, 20e18);
        assertEq(terminal.totalSupply(), 100e18);
    }

    function test_StatusMalformedBoolGasAndRuntimeMutationFailClosed() public {
        (, uint256 id,,) = terminal.requestExit(20e18, 20e18);
        venue.push(address(terminal), id, 1, 1, 19e18, false);
        venue.setStatusFault(3);
        vm.expectPartialRevert(PushStreaming4626.MalformedReturn.selector);
        terminal.checkpointExit();
        venue.setStatusFault(4);
        vm.expectPartialRevert(PushStreaming4626.MalformedBool.selector);
        terminal.checkpointExit();
        venue.setStatusFault(2);
        vm.expectPartialRevert(PushStreaming4626.ExternalCallFailed.selector);
        terminal.checkpointExit{gas: 500_000}();
        venue.setStatusFault(0);
        vm.etch(address(venue), hex"00");
        vm.expectPartialRevert(PushStreaming4626.VenueRuntimeChanged.selector);
        terminal.checkpointExit();
    }

    function test_TaxedDeliveryRollbackAndReentrantCallbackBlocked() public {
        (uint256 ticket, uint256 id,,) = terminal.requestExit(20e18, 20e18);
        venue.push(address(terminal), id, 10e18, 10e18, 10e18, false);
        uint256 childBefore = asset.balanceOf(address(terminal));
        asset.setTaxed(true);
        vm.expectPartialRevert(PushStreaming4626.InvalidTerminalAssetDelta.selector);
        terminal.checkpointExit();
        assertEq(ledger.ticket(ticket).cumulativeTerminalReceipts, 0);
        assertEq(asset.balanceOf(address(terminal)), childBefore);
        asset.setTaxed(false);
        asset.configureReentry(address(terminal), address(this), address(terminal));
        terminal.checkpointExit();
        assertTrue(asset.reentryBlocked());
        assertEq(asset.reentrySelector(), bytes4(keccak256("ReentrancyGuardReentrantCall()")));
    }

    function test_PreexistingActiveShareLossDoesNotBlockPendingRecovery() public {
        (uint256 ticket, uint256 id,,) = terminal.requestExit(60e18, 60e18);
        venue.confiscateShares(address(terminal), 10e18);
        venue.push(address(terminal), id, 60e18, 60e18, 0, true);
        terminal.checkpointExit();
        assertEq(uint8(ledger.ticket(ticket).state), uint8(IAsyncExitLedger.State.SETTLED));
        assertEq(venue.balanceOf(address(terminal)), 30e18);
        assertEq(terminal.authenticatedInnerShares(), 40e18);
    }

    function test_GasAndBytecodeCeilings() public {
        _cool();
        uint256 beforeGas = gasleft();
        (, uint256 id,,) = terminal.requestExit(20e18, 20e18);
        uint256 requestGas = beforeGas - gasleft();
        emit log_named_uint("push request gas", requestGas);
        assertLt(requestGas, REQUEST_GAS_CEILING);
        venue.push(address(terminal), id, 20e18, 20e18, 0, true);
        _cool();
        beforeGas = gasleft();
        terminal.checkpointExit();
        uint256 checkpointGas = beforeGas - gasleft();
        emit log_named_uint("push checkpoint gas", checkpointGas);
        assertLt(checkpointGas, CHECKPOINT_GAS_CEILING);
        assertLt(address(terminal).code.length, 24_576);
        assertLt(address(factory).code.length, 24_576);
        assertLt(type(PushStreaming4626).creationCode.length, 49_152);
        assertLt(type(PushStreaming4626Factory).creationCode.length, 49_152);
        assertLt(factory.initCodeStore().code.length, 24_576);
        assertLt(factory.initCodeStoreTail().code.length, 24_576);
    }

    function testFuzz_NativeUnitTerminalConserves(uint128 rawShares, uint128 rawBasis, uint128 rawReceipt) public {
        uint256 shares = bound(uint256(rawShares), 1, 10 ** 24);
        uint256 basis = bound(uint256(rawBasis), 0, 2 * 10 ** 24);
        uint256 receipt = bound(uint256(rawReceipt), 0, 2 * 10 ** 24);
        asset.mint(address(this), shares);
        terminal.deposit(shares, address(this));
        (uint256 ticket, uint256 id,,) = terminal.requestExit(shares, basis);
        asset.mint(address(venue), receipt);
        venue.push(address(terminal), id, receipt, receipt, 0, true);
        terminal.checkpointExit();
        IAsyncExitLedger.Conservation memory c = ledger.conservation(ticket);
        assertEq(c.terminalReceipts + c.realizedLoss, c.reservedPrincipalBasis + c.realizedYield);
    }

    function _newFactory() private returns (PushStreaming4626Factory built) {
        bytes memory template = type(PushStreaming4626).creationCode;
        uint256 split = template.length / 2;
        PushStreaming4626InitCodeStore head = new PushStreaming4626InitCodeStore(_slice(template, 0, split));
        PushStreaming4626InitCodeStore tail =
            new PushStreaming4626InitCodeStore(_slice(template, split, template.length));
        built = new PushStreaming4626Factory(FAMILY_ID, FAMILY_VERSION, address(head), address(tail));
    }

    function _cool() private {
        vm.cool(address(terminal));
        vm.cool(address(venue));
        vm.cool(address(asset));
        vm.cool(address(ledger));
    }

    function _slice(bytes memory input, uint256 start, uint256 end) private pure returns (bytes memory output) {
        output = new bytes(end - start);
        for (uint256 i; i < output.length; ++i) {
            output[i] = input[start + i];
        }
    }
}
