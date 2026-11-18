// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {IAsyncAdapterDescriptor} from "../contracts/interfaces/IAsyncAdapterDescriptor.sol";
import {IAsyncExitLedger} from "../contracts/interfaces/IAsyncExitLedger.sol";
import {AsyncAdapterDescriptor} from "../contracts/vaults/AsyncAdapterDescriptor.sol";

contract DescriptorCodeStub {}

contract DescriptorReplacementCodeStub {
    function marker() external pure returns (uint256) {
        return 1;
    }
}

contract AsyncAdapterDescriptorTest is Test {
    uint8 internal constant REQUEST_CLAIM = 0x01;
    uint8 internal constant COOLDOWN = 0x02;
    uint8 internal constant CANCELLABLE = 0x04;
    uint8 internal constant AUCTION_REKICK = 0x08;
    uint8 internal constant PUSH = 0x10;
    uint8 internal constant CAPS = REQUEST_CLAIM | COOLDOWN | CANCELLABLE | AUCTION_REKICK | PUSH;

    address internal template;
    address internal venue;
    address internal terminal;
    address internal intermediate;
    address internal bridge;
    AsyncAdapterDescriptor internal descriptor;

    function setUp() public {
        template = address(new DescriptorCodeStub());
        venue = address(new DescriptorCodeStub());
        terminal = address(new DescriptorCodeStub());
        intermediate = address(new DescriptorCodeStub());
        bridge = address(new DescriptorCodeStub());
        descriptor = new AsyncAdapterDescriptor(template, venue, terminal, intermediate, bridge, CAPS);
    }

    function test_BindsExactTemplateCodeAndTicketFacts() public view {
        assertEq(descriptor.adapterTemplate(), template);
        assertEq(descriptor.adapterTemplateCodehash(), template.codehash);
        assertEq(descriptor.venue(), venue);
        assertEq(descriptor.terminalAsset(), terminal);
        assertEq(descriptor.intermediateAsset(), intermediate);
        assertEq(descriptor.bridgeAsset(), bridge);
        assertEq(descriptor.capabilities(), CAPS);

        IAsyncAdapterDescriptor.Binding memory value = descriptor.binding();
        assertEq(value.adapterTemplate, template);
        assertEq(value.adapterTemplateCodehash, template.codehash);
        assertEq(value.venue, venue);
        assertEq(value.terminalAsset, terminal);
        assertEq(value.intermediateAsset, intermediate);
        assertEq(value.bridgeAsset, bridge);
        assertEq(value.capabilities, CAPS);
        assertTrue(descriptor.conforms(template, _ticket()));
    }

    function test_OptionalAssetsMayBeAbsent() public {
        AsyncAdapterDescriptor minimal =
            new AsyncAdapterDescriptor(template, venue, terminal, address(0), address(0), REQUEST_CLAIM);
        IAsyncExitLedger.Ticket memory facts = _ticket();
        facts.capabilities = REQUEST_CLAIM;
        facts.intermediateAsset = address(0);
        facts.bridgeAsset = address(0);
        assertTrue(minimal.conforms(template, facts));
    }

    function test_RejectsZeroAndCodeLessRequiredAddresses() public {
        vm.expectRevert(AsyncAdapterDescriptor.ZeroAddress.selector);
        new AsyncAdapterDescriptor(address(0), venue, terminal, address(0), address(0), REQUEST_CLAIM);

        address noCode = address(0xBEEF);
        vm.expectRevert(abi.encodeWithSelector(AsyncAdapterDescriptor.AddressHasNoCode.selector, noCode));
        new AsyncAdapterDescriptor(noCode, venue, terminal, address(0), address(0), REQUEST_CLAIM);

        vm.expectRevert(AsyncAdapterDescriptor.ZeroAddress.selector);
        new AsyncAdapterDescriptor(template, address(0), terminal, address(0), address(0), REQUEST_CLAIM);

        vm.expectRevert(AsyncAdapterDescriptor.ZeroAddress.selector);
        new AsyncAdapterDescriptor(template, venue, address(0), address(0), address(0), REQUEST_CLAIM);

        vm.expectRevert(abi.encodeWithSelector(AsyncAdapterDescriptor.AddressHasNoCode.selector, noCode));
        new AsyncAdapterDescriptor(template, noCode, terminal, address(0), address(0), REQUEST_CLAIM);

        vm.expectRevert(abi.encodeWithSelector(AsyncAdapterDescriptor.AddressHasNoCode.selector, noCode));
        new AsyncAdapterDescriptor(template, venue, noCode, address(0), address(0), REQUEST_CLAIM);
    }

    function test_RejectsCodeLessOptionalAssetsWhenPresent() public {
        address noCode = address(0xBEEF);
        vm.expectRevert(abi.encodeWithSelector(AsyncAdapterDescriptor.AddressHasNoCode.selector, noCode));
        new AsyncAdapterDescriptor(template, venue, terminal, noCode, address(0), REQUEST_CLAIM);

        vm.expectRevert(abi.encodeWithSelector(AsyncAdapterDescriptor.AddressHasNoCode.selector, noCode));
        new AsyncAdapterDescriptor(template, venue, terminal, address(0), noCode, REQUEST_CLAIM);
    }

    function test_RejectsUnknownOrEmptyCapabilities() public {
        vm.expectRevert(abi.encodeWithSelector(AsyncAdapterDescriptor.InvalidCapabilities.selector, uint8(0)));
        new AsyncAdapterDescriptor(template, venue, terminal, address(0), address(0), 0);

        vm.expectRevert(abi.encodeWithSelector(AsyncAdapterDescriptor.InvalidCapabilities.selector, uint8(0x20)));
        new AsyncAdapterDescriptor(template, venue, terminal, address(0), address(0), 0x20);
    }

    function test_RejectsEqualTerminalIntermediateButDoesNotInventCapabilityDependencies() public {
        vm.expectRevert(abi.encodeWithSelector(AsyncAdapterDescriptor.InvalidIntermediateAsset.selector, terminal));
        new AsyncAdapterDescriptor(template, venue, terminal, terminal, address(0), REQUEST_CLAIM);

        AsyncAdapterDescriptor cooldownIntermediate =
            new AsyncAdapterDescriptor(template, venue, terminal, intermediate, address(0), COOLDOWN);
        assertEq(cooldownIntermediate.capabilities(), COOLDOWN);
        assertEq(cooldownIntermediate.intermediateAsset(), intermediate);

        AsyncAdapterDescriptor claimBasedAuction =
            new AsyncAdapterDescriptor(template, venue, terminal, address(0), address(0), AUCTION_REKICK);
        assertEq(claimBasedAuction.capabilities(), AUCTION_REKICK);
    }

    function test_ConformanceFailsForEveryTicketIdentityMismatch() public {
        IAsyncExitLedger.Ticket memory facts = _ticket();
        assertFalse(descriptor.conforms(address(new DescriptorCodeStub()), facts));

        facts.capabilities ^= REQUEST_CLAIM;
        assertFalse(descriptor.conforms(template, facts));
        facts = _ticket();
        facts.venue = address(1);
        assertFalse(descriptor.conforms(template, facts));
        facts = _ticket();
        facts.terminalAsset = address(1);
        assertFalse(descriptor.conforms(template, facts));
        facts = _ticket();
        facts.intermediateAsset = address(1);
        assertFalse(descriptor.conforms(template, facts));
        facts = _ticket();
        facts.bridgeAsset = address(1);
        assertFalse(descriptor.conforms(template, facts));
    }

    function test_ConformanceFailsIfBoundTemplateCodeChanges() public {
        IAsyncExitLedger.Ticket memory facts = _ticket();
        bytes32 boundHash = descriptor.adapterTemplateCodehash();
        vm.etch(template, type(DescriptorReplacementCodeStub).runtimeCode);
        assertNotEq(template.codehash, boundHash);
        assertFalse(descriptor.conforms(template, facts));
    }

    function test_ConformanceFailsIfAnyRequiredBoundCodeDisappears() public {
        IAsyncExitLedger.Ticket memory facts = _ticket();
        vm.etch(venue, bytes(""));
        assertFalse(descriptor.conforms(template, facts));

        setUp();
        facts = _ticket();
        vm.etch(terminal, bytes(""));
        assertFalse(descriptor.conforms(template, facts));

        setUp();
        facts = _ticket();
        vm.etch(intermediate, bytes(""));
        assertFalse(descriptor.conforms(template, facts));

        setUp();
        facts = _ticket();
        vm.etch(bridge, bytes(""));
        assertFalse(descriptor.conforms(template, facts));
    }

    function test_ConformanceIgnoresMutableNonIdentityTicketFacts() public view {
        IAsyncExitLedger.Ticket memory facts = _ticket();
        facts.state = IAsyncExitLedger.State.SETTLED;
        facts.beneficiary = address(0xCAFE);
        facts.externalKey = bytes32(uint256(99));
        facts.cumulativeTerminalReceipts = type(uint256).max;
        facts.realizedYield = 123;
        facts.openedAt = type(uint64).max;
        assertTrue(descriptor.conforms(template, facts));
    }

    function _ticket() internal view returns (IAsyncExitLedger.Ticket memory facts) {
        facts.capabilities = CAPS;
        facts.state = IAsyncExitLedger.State.PENDING;
        facts.venue = venue;
        facts.terminalAsset = terminal;
        facts.intermediateAsset = intermediate;
        facts.bridgeAsset = bridge;
        facts.beneficiary = address(this);
        facts.externalKey = keccak256("ticket");
    }
}
